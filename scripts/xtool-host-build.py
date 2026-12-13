#!/usr/bin/env python3
"""Produce XTool artifacts on an authorized host; no remote shell or signing credentials."""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import zipfile

ARCHIVE_PATH = 'target/aarch64-apple-ios/release/librustudio_ios.a'
# Keep these caps in sync with MobileWorkspaceImport.swift.
MAX_RUSTUDIO_LIBRARY = 384 * 1024 * 1024
MAX_WORKSPACE_FILE = 64 * 1024 * 1024
MAX_WORKSPACE_TOTAL = 512 * 1024 * 1024
MAX_WORKSPACE_ZIP = 200 * 1024 * 1024
MAX_WORKSPACE_ENTRIES = 8192
PROFILES = {
    'swift-6.3.2-ios-26.5': ('6.3.2', '26.5', 'swift-sdk-v7-validated-swift-shims'),
    'swift-6.4.3-ios-27.2': ('6.4.3', '27.2', 'swift-sdk-v8-swift643-ios272'),
}


def digest(path):
    with path.open('rb') as file:
        result = hashlib.sha256()
        for page in iter(lambda: file.read(1024 * 1024), b''):
            result.update(page)
        return result.hexdigest()


def git(project, *args):
    return subprocess.check_output(['git', '-C', str(project), *args], text=True).strip()


def checkout_state(project):
    revision = git(project, 'rev-parse', 'HEAD')
    if not re.fullmatch('[a-f0-9]{40}', revision):
        raise ValueError('expected an exact Git commit')
    return revision, bool(git(project, 'status', '--porcelain'))


def run(command, *, cwd, log, env=None):
    # No shell and no tokens or certificate passwords in argv or artifacts.
    with log.open('a', encoding='utf-8') as file, subprocess.Popen(
        command, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, encoding='utf-8', errors='replace',
    ) as task:
        for line in task.stdout:
            sys.stdout.write(line)
            file.write(line)
        if task.wait():
            raise ValueError(f'{command[0]} failed (exit {task.returncode}). See {log.name}.')


def within(root, path, *, directory=False):
    path = (root / path).resolve()
    if not path.is_relative_to(root) or not (path.is_dir() if directory else path.is_file()):
        raise ValueError(f'missing or outside the selected checkout: {path.name}')
    return path


def write_json(path, value):
    # Readers never observe an incomplete receipt.
    temp = path.with_suffix(path.suffix + '.tmp')
    temp.write_text(json.dumps(value, indent=2) + '\n', encoding='utf-8')
    temp.replace(path)


def produce_receipt(output, *, checkout, mode, assets, signing=None, profile=None):
    revision, dirty = checkout
    files = []
    for kind, path in assets:
        if path.parent != output or not re.fullmatch('[A-Za-z0-9][A-Za-z0-9._-]{0,127}', path.name) or path.is_symlink():
            raise ValueError('artifact must be a named regular file in the output folder')
        size = path.stat().st_size
        if size <= 0:
            raise ValueError(f'{path.name} is empty')
        files.append({'kind': kind, 'name': path.name, 'byteCount': size, 'sha256': digest(path)})
    metadata = {'schemaVersion': 1, 'sourceRevision': revision,
                'sourceDirty': dirty, 'workflow': mode, 'files': files}
    if signing:
        metadata['signing'] = signing
    if profile:
        metadata['compilerProfile'] = profile
    write_json(output / 'xtool-artifacts.json', metadata)


def check_macho(file, size, *, kind):
    """Validate thin Mach-O ARM64 iOS device inputs before shipping an artifact."""
    header = file.read(32)
    if len(header) != 32:
        raise ValueError('short Mach-O header')
    magic, cpu, subtype, kind_actual, count, command_bytes, _, _ = struct.unpack('<8I', header)
    if (magic, cpu, kind_actual) != (0xfeedfacf, 0x0100000c, kind) or subtype & 0xffffff > 1:
        raise ValueError('expected ordinary arm64 iOS device Mach-O, not simulator, ELF or arm64e')
    if not 0 <= command_bytes <= min(size - 32, 16 * 1024**2) or count > command_bytes // 8:
        raise ValueError('invalid Mach-O load commands')
    commands = file.read(command_bytes)
    if len(commands) != command_bytes:
        raise ValueError('truncated Mach-O load commands')
    offset, minimum = 0, None
    for _ in range(count):
        if len(commands) - offset < 8:
            raise ValueError('truncated Mach-O load command')
        command, length = struct.unpack_from('<II', commands, offset)
        if length < 8 or length % 8 or offset + length > len(commands):
            raise ValueError('invalid Mach-O load command size')
        if command == 0x32:
            if length < 24 or struct.unpack_from('<I', commands, offset + 8)[0] != 2:
                raise ValueError('Mach-O is not an iOS device slice')
            minimum = max(minimum or 0, struct.unpack_from('<I', commands, offset + 12)[0])
        elif command == 0x25:  # LC_VERSION_MIN_IPHONEOS
            if length != 16:
                raise ValueError('invalid legacy iOS version command')
            minimum = max(minimum or 0, struct.unpack_from('<I', commands, offset + 8)[0])
        elif command in (0x24, 0x2f, 0x30):
            raise ValueError('Mach-O is not an iOS device slice')
        offset += length
    if offset != len(commands) or minimum is None:
        raise ValueError('missing iOS device platform metadata')
    return minimum


def check_archive(path, deployment):
    maximum = 0
    members = 0
    index = {b'/', b'//', b'/SYM64/', b'__.SYMDEF', b'__.SYMDEF SORTED',
             b'__.SYMDEF_64', b'__.SYMDEF_64 SORTED'}
    with path.open('rb') as file:
        if file.read(8) != b'!<arch>\n':
            raise ValueError('expected a regular static archive, not a thin/universal archive or .rlib')
        end = path.stat().st_size
        while file.tell() < end:
            header = file.read(60)
            if len(header) != 60 or header[58:] != b'\x60\x0a':
                raise ValueError('bad static archive member header')
            name, size = header[:16].strip(), int(header[48:58].strip())
            if size < 0 or file.tell() + size > end:
                raise ValueError('bad static archive member size')
            next_member = file.tell() + size
            if name.startswith(b'#1/'):
                name_size = int(name[3:])
                if not 1 <= name_size <= min(size, 4096):
                    raise ValueError('invalid BSD static archive member name')
                name = file.read(name_size).split(b'\0', 1)[0].strip()
            if name not in index:
                try:
                    maximum = max(maximum, check_macho(file, next_member - file.tell(), kind=1))
                except ValueError as exc:
                    raise ValueError(f'{name.decode(errors="replace")}: {exc}') from exc
                members += 1
            file.seek(next_member)
            if size % 2 and file.read(1) != b'\n':
                raise ValueError('bad static archive alignment')
    pieces = [int(x) for x in deployment.split('.')]
    if not 2 <= len(pieces) <= 3 or not 16 <= pieces[0] <= 65535 or any(not 0 <= n <= 255 for n in pieces[1:]):
        raise ValueError('invalid iOS deployment target')
    target = (pieces + [0])[0] << 16 | pieces[1] << 8 | (pieces + [0])[2]
    if not members or maximum > target:
        raise ValueError('archive is empty or requires a newer iOS version than the project')
    return f'{maximum >> 16}.{maximum >> 8 & 255}.{maximum & 255}'


def check_ipa(path):
    with zipfile.ZipFile(path) as archive:
        choices = [name for name in archive.namelist() if
                   re.fullmatch(r'Payload/[^/]+\.app/Info\.plist', name)]
        if len(choices) != 1:
            raise ValueError('IPA must have exactly one device app in Payload/')
        info = archive.getinfo(choices[0])
        if info.file_size > 1_048_576:
            raise ValueError('app Info.plist is unexpectedly large')
        executable = plistlib.loads(archive.read(info)).get('CFBundleExecutable')
        if not isinstance(executable, str) or not re.fullmatch(r'[A-Za-z0-9_+ .-]{1,128}', executable) or executable in ('.', '..'):
            raise ValueError('invalid CFBundleExecutable in IPA')
        prefix = choices[0].removesuffix('Info.plist')
        entry = archive.getinfo(prefix + executable)
        with archive.open(entry) as file:
            check_macho(file, entry.file_size, kind=2)
        return prefix


def build_app(args, project, output, state):
    if sys.platform != 'darwin' and not args.from_ipa:
        raise ValueError('Use the Mac host workflow for Xcode/Flutter/RN or package an existing device IPA with --from-ipa.')
    log = output / 'build.log'
    if args.from_ipa:
        source = args.from_ipa.resolve(strict=True)
        check_ipa(source)
        ipa = output / 'HostBuild.ipa'
        shutil.copyfile(source, ipa)
        if args.log:
            shutil.copyfile(args.log, log)
        else:
            log.write_text('Imported an existing iOS device IPA; no new host build was run.\n')
    else:
        if not args.app_name or not re.fullmatch(r'[A-Za-z0-9_+ -]{1,100}', args.app_name):
            raise ValueError('set --app-name to the exact built .app name, without .app')
        build_root = within(project, Path(args.app_directory), directory=True)
        if args.mode in ('xcode', 'react-native'):
            if not args.container or not args.scheme:
                raise ValueError('--container and --scheme are required for Xcode and React Native')
            container = within(project, Path(args.container), directory=True)
            if container.suffix not in ('.xcodeproj', '.xcworkspace'):
                raise ValueError('select an Xcode project or workspace inside the checkout')
            derived = (args.derived_data or project / '.build/xtool-host-derived').resolve()
            run(['xcodebuild', '-workspace' if container.suffix == '.xcworkspace' else '-project',
                 str(container), '-scheme', args.scheme, '-configuration', args.configuration,
                 '-destination', 'generic/platform=iOS', '-sdk', 'iphoneos',
                 '-derivedDataPath', str(derived), 'CODE_SIGNING_ALLOWED=NO',
                 'CODE_SIGNING_REQUIRED=NO', 'CODE_SIGN_IDENTITY=', 'build'],
                cwd=build_root, log=log)
            app = derived / 'Build/Products' / f'{args.configuration}-iphoneos' / f'{args.app_name}.app'
        else:
            run(['flutter', 'build', 'ios', '--no-codesign', '--' + args.configuration.lower()],
                cwd=build_root, log=log)
            app = build_root / 'build/ios/iphoneos' / f'{args.app_name}.app'
        if not app.is_dir():
            raise ValueError(f'Host did not produce {app.name}; confirm the scheme and --app-name.')
        ipa = output / 'HostBuild.ipa'
        with tempfile.TemporaryDirectory(prefix='xtool-ipa-', dir=output) as folder:
            payload = Path(folder) / 'Payload'
            payload.mkdir()
            shutil.copytree(app, payload / app.name, symlinks=True)
            subprocess.run(['zip', '-qry', str(ipa), 'Payload'], cwd=folder, check=True)
        check_ipa(ipa)
    produce_receipt(output, checkout=state, mode=args.mode, signing='requires external signing; not verified',
                    assets=[('ipa', ipa), ('buildLog', log)])


def rustudio_kit(args, project, output, state):
    if sys.platform != 'darwin':
        raise ValueError('A Mac with Xcode and the Rust aarch64-apple-ios target is required.')
    revision, dirty = state
    if dirty:
        raise ValueError('Use a clean, committed Rustudio checkout so the library matches the sources.')
    manifest = json.loads(within(project, Path('xtool-mobile.json')).read_text())
    if manifest.get('name') != 'Rustudio' or {'language': 'rust', 'path': ARCHIVE_PATH} not in manifest.get('nativeArtifacts', []):
        raise ValueError('Checkout must include the Rustudio XTool import manifest for this archive path.')
    deployment = manifest['deploymentTarget']
    log = output / 'build.log'
    cargo_target = project / 'target'
    env = {**os.environ, 'CARGO_TARGET_DIR': str(cargo_target), 'IPHONEOS_DEPLOYMENT_TARGET': deployment}
    run(['cargo', 'build', '-p', 'rustudio-ios', '--release', '--locked', '--target', 'aarch64-apple-ios'],
        cwd=project, log=log, env=env)
    if checkout_state(project) != state:
        raise ValueError('Rustudio source changed while the archive was compiling.')
    library = within(project, Path(ARCHIVE_PATH))
    library_size = library.stat().st_size
    if library_size > MAX_RUSTUDIO_LIBRARY:
        raise ValueError('Rustudio library exceeds the 384 MiB XTool workspace limit. Build and transfer a device IPA instead.')
    minimum = check_archive(library, deployment)
    kit = output / 'Rustudio-XTool.zip'
    files = ['xtool-mobile.json', 'Cargo.lock', 'LICENSE', 'api-dump.json',
             'tools/ios/Sources/IosBridge.swift', 'tools/ios/Sources/main.m']
    plugins = project / 'plugins'
    if plugins.is_dir():
        files += [str(path.relative_to(project)) for path in sorted(plugins.rglob('*')) if path.is_file() and not path.is_symlink()]
    receipt = {'schemaVersion': 1, 'sourceRevision': revision, 'swiftBridge': 'tools/ios/Sources',
               'target': 'aarch64-apple-ios', 'minimumIOS': minimum,
               'path': ARCHIVE_PATH, 'sha256': digest(library), 'byteCount': library_size}
    receipt_data = (json.dumps(receipt, indent=2) + '\n').encode('utf-8')
    total = library_size + len(receipt_data)
    input_files = []
    directory_names = set()
    for name in [*files, ARCHIVE_PATH, 'rustudio-library.json']:
        directory_names.update(PurePosixPath(name).parents)
    if len(files) + 2 + len(directory_names) > MAX_WORKSPACE_ENTRIES:
        raise ValueError('The Rustudio kit exceeds the mobile workspace entry limit.')
    for name in files:
        path = within(project, Path(name))
        size = path.stat().st_size
        if size > MAX_WORKSPACE_FILE:
            raise ValueError(f'Rustudio kit file exceeds the 64 MiB workspace file limit: {name}')
        total += size
        input_files.append((name, path))
    if total > MAX_WORKSPACE_TOTAL:
        raise ValueError('The Rustudio kit exceeds the 512 MiB expanded workspace limit. Build a device IPA instead.')
    with zipfile.ZipFile(kit, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=3, allowZip64=False) as archive:
        for name, path in input_files:
            archive.write(path, 'Rustudio-XTool/' + name)
        # Small entries keep their normal compression. An oversized static
        # archive is stored so the iPad can copy it in bounded chunks.
        library_compression = zipfile.ZIP_STORED if library_size > MAX_WORKSPACE_FILE else zipfile.ZIP_DEFLATED
        archive.write(library, 'Rustudio-XTool/' + ARCHIVE_PATH, compress_type=library_compression)
        archive.writestr('Rustudio-XTool/rustudio-library.json', receipt_data)
    if kit.stat().st_size > MAX_WORKSPACE_ZIP:
        print('Kit exceeds the 200 MiB direct ZIP limit. Extract it in Files and open the Rustudio-XTool folder in XTool.')
    produce_receipt(output, checkout=state, mode='rustudio-kit',
                    assets=[('rustudioProject', kit), ('buildLog', log)])


def compiler_release(args, output, state):
    swift, sdk, runtime = PROFILES[args.profile]
    source = args.from_ipa.resolve(strict=True)
    prefix = check_ipa(source)
    ipa = output / f'XToolMobile-{args.profile}.ipa'
    engine = output / 'libXToolCompilerEngine.dylib'
    with zipfile.ZipFile(source) as bundle:
        engine_entry = bundle.getinfo(prefix + 'Frameworks/' + engine.name)
        with bundle.open(engine_entry) as file:
            check_macho(file, engine_entry.file_size, kind=6)
        with bundle.open(engine_entry) as file, engine.open('wb') as target:
            shutil.copyfileobj(file, target)
        revision, versions = None, set()
        with bundle.open(prefix + 'MobileRuntime.tar') as file, tarfile.open(fileobj=file, mode='r|*') as runtime_tar:
            for item in runtime_tar:
                p = PurePosixPath(item.name)
                if item.isfile() and p.name == 'XToolRuntimeRevision.txt' and len(p.parts) == 2 and item.size <= 4096:
                    revision = runtime_tar.extractfile(item).read().decode().strip()
                if item.isfile() and p.name == 'SDKSettings.json' and p.parent.name.startswith('iPhoneOS') and item.size <= 1_048_576:
                    versions.add(json.load(runtime_tar.extractfile(item)).get('Version'))
        if revision != runtime or versions != {sdk}:
            raise ValueError(f'IPA runtime is not the selected profile (expected {runtime} with SDK {sdk}).')
    shutil.copyfile(source, ipa)
    profile = {'name': args.profile, 'swiftVersion': swift, 'sdkVersion': sdk, 'runtimeRevision': runtime}
    produce_receipt(output, checkout=state, mode='compiler-release', signing='not verified',
                    profile=profile, assets=[('releaseIPA', ipa), ('compilerEngine', engine)])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('mode', choices=['xcode', 'react-native', 'flutter', 'rustudio-kit', 'compiler-release'])
    p.add_argument('--project', type=Path, default=Path.cwd())
    p.add_argument('--output', type=Path, required=True, help='new results directory')
    p.add_argument('--app-directory', default='.')
    p.add_argument('--container')
    p.add_argument('--scheme')
    p.add_argument('--app-name')
    p.add_argument('--configuration', default='Release', choices=['Debug', 'Release'])
    p.add_argument('--derived-data', type=Path)
    p.add_argument('--from-ipa', type=Path, help='inspect and package a previously built IPA without running a build')
    p.add_argument('--log', type=Path, help='optional existing log with --from-ipa')
    p.add_argument('--profile', choices=PROFILES)
    args = p.parse_args()
    if args.mode == 'compiler-release' and not (args.from_ipa and args.profile):
        p.error('compiler-release needs --from-ipa and --profile')
    project, output = args.project.resolve(), args.output.resolve()
    state = checkout_state(project)
    output.mkdir(parents=True, exist_ok=False)
    if args.mode == 'rustudio-kit':
        rustudio_kit(args, project, output, state)
    elif args.mode == 'compiler-release':
        compiler_release(args, output, state)
    else:
        build_app(args, project, output, state)
    print(f'Ready: {output}; check xtool-artifacts.json before using the result.')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, OverflowError, struct.error, tarfile.TarError, zipfile.BadZipFile,
            subprocess.CalledProcessError) as exc:
        sys.exit(f'error: {exc}')
