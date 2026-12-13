import hashlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import struct
import subprocess
import sys
import tarfile
import tempfile
import types
import unittest
from unittest.mock import patch
import zipfile

SCRIPT = Path(__file__).resolve().parents[2] / 'scripts/xtool-host-build.py'
spec = importlib.util.spec_from_file_location('xtool_host_build', SCRIPT)
host = importlib.util.module_from_spec(spec)
spec.loader.exec_module(host)


def image(kind=2, platform=2, minimum=16 << 16):
    return struct.pack('<14I', 0xfeedfacf, 0x0100000c, 0, kind, 1, 24, 0, 0,
                       0x32, 24, platform, minimum, minimum, 0)


def library(*members):
    def item(name, data):
        header = (f'{name:16}{0:12}{0:6}{0:6}{"644":8}{len(data):10}' + chr(0x60) + '\n').encode('ascii')
        return header + data + (b'\n' if len(data) % 2 else b'')
    return b'!<arch>\n' + b''.join(item(name, data) for name, data in members)


def runtime_tar(sdk='27.2'):
    target = io.BytesIO()
    with tarfile.open(fileobj=target, mode='w') as archive:
        root = 'XToolMobileRuntime-swift643/'
        for name, contents in {
            'XToolRuntimeRevision.txt': 'swift-sdk-v8-swift643-ios272\n',
            'Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/SDKSettings.json':
                json.dumps({'Version': sdk}),
        }.items():
            data = contents.encode()
            info = tarfile.TarInfo(root + name)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
    return target.getvalue()


class HostPipelineTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.project = self.root / 'proj'
        self.project.mkdir()
        subprocess.run(['git', 'init', '-q', self.project], check=True)
        subprocess.run(['git', '-C', self.project, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test',
                        'commit', '-q', '--allow-empty', '-m', 'Fixture'],
                       check=True)

    def tearDown(self):
        self.temporary.cleanup()

    def ipa(self, *, simulator=False, with_engine=False, wrong_runtime=False):
        path = self.root / ('Sim.ipa' if simulator else 'Device.ipa')
        prefix = 'Payload/App.app/'
        with zipfile.ZipFile(path, 'w') as archive:
            archive.writestr(prefix + 'Info.plist', plistlib.dumps({'CFBundleExecutable': 'App'}))
            archive.writestr(prefix + 'App', image(platform=7 if simulator else 2))
            if with_engine:
                archive.writestr(prefix + 'Frameworks/libXToolCompilerEngine.dylib', image(kind=6))
                archive.writestr(prefix + 'MobileRuntime.tar', runtime_tar(sdk='27.1' if wrong_runtime else '27.2'))
        return path

    def cmd(self, *args):
        return subprocess.run([sys.executable, SCRIPT, *args], capture_output=True, text=True)

    def test_returned_ipa_and_log_are_integrity_checked_in_receipt(self):
        ipa = self.ipa()
        output = self.root / 'out'
        result = self.cmd('xcode', '--project', self.project, '--from-ipa', ipa, '--output', output)
        self.assertEqual(result.returncode, 0, result.stderr)
        receipt = json.loads((output / 'xtool-artifacts.json').read_text())
        self.assertEqual(receipt['sourceRevision'], host.git(self.project, 'rev-parse', 'HEAD'))
        self.assertEqual([asset['kind'] for asset in receipt['files']], ['ipa', 'buildLog'])
        for asset in receipt['files']:
            data = (output / asset['name']).read_bytes()
            self.assertEqual((len(data), hashlib.sha256(data).hexdigest()), (asset['byteCount'], asset['sha256']))
        rejected = self.root / 'rejected'
        failure = self.cmd('xcode', '--project', self.project, '--from-ipa', self.ipa(simulator=True), '--output', rejected)
        self.assertIn('not an iOS device', failure.stderr)
        self.assertFalse((rejected / 'xtool-artifacts.json').exists())

    def test_only_matching_compiler_release_and_app_pass(self):
        source = self.ipa(with_engine=True)
        output = self.root / 'release'
        result = self.cmd('compiler-release', '--profile', 'swift-6.4.3-ios-27.2', '--project', self.project,
                          '--from-ipa', source, '--output', output)
        self.assertEqual(result.returncode, 0, result.stderr)
        receipt = json.loads((output / 'xtool-artifacts.json').read_text())
        self.assertEqual(receipt['compilerProfile']['sdkVersion'], '27.2')
        self.assertEqual((output / 'libXToolCompilerEngine.dylib').read_bytes(), image(kind=6))
        rejected = self.root / 'wrong-profile'
        result = self.cmd('compiler-release', '--profile', 'swift-6.4.3-ios-27.2', '--project', self.project,
                          '--from-ipa', self.ipa(with_engine=True, wrong_runtime=True), '--output', rejected)
        self.assertEqual(result.returncode, 1)
        self.assertIn('not the selected profile', result.stderr)
        self.assertFalse((rejected / 'xtool-artifacts.json').exists())

    def test_archive_validates_payload_device_abi_and_deployment(self):
        path = self.root / 'Rust.a'
        path.write_bytes(library(('one.o/', image(kind=1))))
        self.assertEqual(host.check_archive(path, '16.0'), '16.0.0')
        path.write_bytes(library(('device.o/', image(kind=1)), ('sim.o/', image(kind=1, platform=7))))
        with self.assertRaisesRegex(ValueError, 'sim.o.*not an iOS device'):
            host.check_archive(path, '16.0')
        path.write_bytes(library(('one.o/', image(kind=1, minimum=17 << 16))))
        with self.assertRaisesRegex(ValueError, 'requires a newer iOS'):
            host.check_archive(path, '16.0')

    def test_rustudio_kit_includes_matching_receipt_and_exact_library_path(self):
        manifest = {'name': 'Rustudio', 'deploymentTarget': '16.0',
                    'nativeArtifacts': [{'language': 'rust', 'path': host.ARCHIVE_PATH}]}
        for path, contents in {'xtool-mobile.json': json.dumps(manifest), 'Cargo.lock': '',
                              'LICENSE': 'fixture', 'api-dump.json': '{}',
                              'tools/ios/Sources/IosBridge.swift': '', 'tools/ios/Sources/main.m': '',
                              '.gitignore': 'target/\n'}.items():
            target = self.project / path
            target.parent.mkdir(exist_ok=True, parents=True)
            target.write_text(contents)
        subprocess.run(['git', '-C', self.project, 'add', '.'], check=True)
        subprocess.run(['git', '-C', self.project, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test',
                        'commit', '-qm', 'Rustudio fixture'], check=True)
        source = host.checkout_state(self.project)
        artifact_bytes = library(('device.o/', image(kind=1)))
        entry_name = 'Rustudio-XTool/' + host.ARCHIVE_PATH
        for large in (False, True):
            with self.subTest(large=large):
                output = self.root / ('large-kit' if large else 'kit')
                output.mkdir()

                def fake_cargo(argv, *, cwd, log, env):
                    self.assertEqual(argv[-3:], ['--locked', '--target', 'aarch64-apple-ios'])
                    self.assertEqual(env['IPHONEOS_DEPLOYMENT_TARGET'], '16.0')
                    destination = cwd / host.ARCHIVE_PATH
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    destination.write_bytes(artifact_bytes)
                    if large:
                        with destination.open('r+b') as handle:
                            size = host.MAX_WORKSPACE_FILE
                            handle.seek(8 + 48)
                            handle.write(f'{size:<10}'.encode('ascii'))
                            handle.truncate(8 + 60 + size)
                    log.write_text('Fixture Cargo output (no real host build)\n')

                with patch.object(host.sys, 'platform', 'darwin'), patch.object(host, 'run', fake_cargo):
                    host.rustudio_kit(types.SimpleNamespace(), self.project, output, source)
                source_archive = self.project / host.ARCHIVE_PATH
                with zipfile.ZipFile(output / 'Rustudio-XTool.zip') as kit:
                    library_info = kit.getinfo(entry_name)
                    self.assertEqual(library_info.compress_type, zipfile.ZIP_STORED if large else zipfile.ZIP_DEFLATED)
                    if large:
                        self.assertGreater(library_info.file_size, host.MAX_WORKSPACE_FILE)
                    else:
                        self.assertEqual(kit.read(entry_name), artifact_bytes)
                    receipt = json.loads(kit.read('Rustudio-XTool/rustudio-library.json'))
                    self.assertEqual((receipt['sourceRevision'], receipt['sha256'], receipt['byteCount']),
                                     (source[0], host.digest(source_archive), library_info.file_size))

        rejected = self.root / 'too-large'
        rejected.mkdir()
        with patch.object(host.sys, 'platform', 'darwin'), patch.object(host, 'run', fake_cargo), \
                patch.object(host, 'MAX_RUSTUDIO_LIBRARY', host.MAX_WORKSPACE_FILE):
            with self.assertRaisesRegex(ValueError, 'workspace limit'):
                host.rustudio_kit(types.SimpleNamespace(), self.project, rejected, source)
        self.assertFalse((rejected / 'Rustudio-XTool.zip').exists())
