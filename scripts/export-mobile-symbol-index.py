#!/usr/bin/env python3
"""Export a *prebuilt* Swift/Clang IndexStore as a portable XTool symbol snapshot.
Reads files/index data only. Never invokes the project, SwiftPM or Xcode.
"""
import argparse
import collections
import ctypes as C
import ctypes.util
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile


class StringRef(C.Structure):
    _fields_ = [("data", C.c_void_p), ("length", C.c_size_t)]

    def text(self):
        return C.string_at(self.data, self.length).decode("utf-8", "replace") if self.data else ""


def load(explicit):
    if explicit:
        return C.CDLL(str(Path(explicit).resolve(strict=True)))
    candidates = []
    exe = shutil.which("swiftc")
    if exe:
        lib = Path(os.path.realpath(exe)).parent.parent / "lib"
        candidates.extend(lib / v for v in ("libIndexStore.so", "libIndexStore.dylib"))
    developer = os.getenv("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    candidates.append(Path(developer) / "Toolchains/XcodeDefault.xctoolchain/usr/lib/libIndexStore.dylib")
    for candidate in candidates:
        if candidate.is_file():
            return C.CDLL(str(candidate))
    found = ctypes.util.find_library("IndexStore")
    if found:
        return C.CDLL(found)
    raise ValueError("libIndexStore not found; use --library /path/to/the/compiler/libIndexStore.so (or .dylib)")


def fingerprint(raw):
    value = 14695981039346656037
    for b in raw:
        value = ((value ^ b) * 1099511628211) & ((1 << 64)-1)
    return format(value, "x")


EXTENSIONS = {".swift",".m",".mm",".c",".cc",".cpp",".cxx",".h",".hpp",".hxx",".hh"}
IGNORED = {"Pods", "DerivedData", "node_modules", "vendor", "target", "build", "Carthage"}


def source_roster(root):
    """Track the workspace source set, not just files with records in this target."""
    result, total, visited = {}, 0, 0
    for base, dirs, names in os.walk(root, followlinks=False):
        b = Path(base)
        dirs[:] = [d for d in sorted(dirs) if d not in IGNORED and not d.startswith(".")
                   and not (b / d).is_symlink() and len((b/d).relative_to(root).parts) <= 20]
        for name in sorted(names):
            visited += 1
            if visited > 14_000:
                raise ValueError("workspace exceeds the mobile search budget")
            f = b/name
            if name.startswith(".") or f.suffix.lower() not in EXTENSIONS or f.is_symlink() or not f.is_file():
                continue
            size = f.stat().st_size
            if size > 384_000:
                continue  # Also skipped by the device scanner.
            if total+size > 3_000_000 or len(result) >= 240:
                raise ValueError("workspace source exceeds the mobile search budget")
            data = f.read_bytes()
            try:
                data.decode("utf-8")
            except UnicodeDecodeError:
                continue
            if b"\0" not in data:
                result[f.relative_to(root).as_posix()] = fingerprint(data)
                total += len(data)
    return result


def export(root, store_path, library):
    lib = load(library)
    p, s, u, b, z, c, ll = C.c_void_p, C.c_char_p, C.c_uint, C.c_bool, StringRef, C.c_int, C.c_int64
    unit_cb = C.CFUNCTYPE(b, p, z)
    handle_cb = C.CFUNCTYPE(b, p, p)

    def fn(name, ret, *args):
        f = getattr(lib, "indexstore_"+name)
        f.restype, f.argtypes = ret, list(args)
        return f

    create, dispose = fn("store_create", p, s, p), fn("store_dispose", None, p)
    units = fn("store_units_apply_f", b, p, u, p, unit_cb)
    unit, close_u = fn("unit_reader_create", p, p, s, p), fn("unit_reader_dispose", None, p)
    mtime = fn("unit_reader_get_modification_time", None, p, C.POINTER(ll), C.POINTER(ll))
    deps = fn("unit_reader_dependencies_apply_f", b, p, p, handle_cb)
    dkind, dsys = fn("unit_dependency_get_kind", c, p), fn("unit_dependency_is_system", b, p)
    path_of, name_of = fn("unit_dependency_get_filepath", z, p), fn("unit_dependency_get_name", z, p)
    rec, close_r = fn("record_reader_create", p, p, s, p), fn("record_reader_dispose", None, p)
    occurrences = fn("record_reader_occurrences_apply_f", b, p, p, handle_cb)
    roles = fn("occurrence_get_roles", C.c_uint64, p)
    where = fn("occurrence_get_line_col", None, p, C.POINTER(u), C.POINTER(u))
    sym = fn("occurrence_get_symbol", p, p)
    name, usr, kind = fn("symbol_get_name", z, p), fn("symbol_get_usr", z, p), fn("symbol_get_kind", c, p)
    kinds = {2:"namespace", 4:"macro", 5:"enum", 6:"struct", 7:"class", 8:"protocol", 9:"extension",
             10:"union", 11:"typealias", 12:"func", 13:"var", 14:"field", 15:"case", 16:"method", 17:"method",
             18:"method", 19:"property", 20:"property", 21:"property", 22:"initializer", 23:"deinitializer",
             25:"parameter", 27:"concept"}
    store = create(os.fsencode(store_path), None)
    if not store:
        raise ValueError("cannot open index store; pass the index/store directory containing v5")
    names, records = [], collections.defaultdict(dict)
    files, total, count = {}, 0, 0
    try:
        units(store, 1, None, unit_cb(lambda _, n: names.append(n.text()) is None))
        for n in names:
            reader = unit(store, n.encode(), None)
            if not reader:
                raise ValueError("unit unreadable: "+n)
            try:
                sec, ns, found = ll(), ll(), []
                mtime(reader, C.byref(sec), C.byref(ns))
                def collect(_, dep):
                    if dkind(dep) == 2 and not dsys(dep):
                        found.append((path_of(dep).text(), name_of(dep).text()))
                    return True
                deps(reader, None, handle_cb(collect))
                for full, record in found:
                    f = Path(full)
                    if not f.is_absolute():
                        continue
                    try:
                        rel = f.relative_to(root)
                    except ValueError:
                        continue
                    if any(x.startswith(".") or x in IGNORED for x in rel.parts):
                        continue
                    if f.suffix.lower() not in EXTENSIONS:
                        continue
                    if not f.is_file() or f.resolve() != f:
                        continue
                    # Multiple nonidentical records for the same source can be different build conditions.
                    # Do not merge references across incompatible configurations.
                    stamp = sec.value * 1_000_000_000 + ns.value
                    records[rel.as_posix()][record] = min(stamp, records[rel.as_posix()].get(record, stamp))
            finally:
                close_u(reader)
        if not records:
            raise ValueError("no project-owned Swift/Clang sources in index; check --root and rebuild with indexing enabled")
        for path, candidates in sorted(records.items()):
            if len(candidates) != 1:
                raise ValueError("conflicting index records for "+path+"; rebuild in a fresh index store")
            record, stamp = next(iter(candidates.items()))
            f = root / path
            stat = f.stat()
            if stat.st_mtime_ns > stamp:
                raise ValueError(path+" was edited after the index was built; rebuild before exporting")
            if stat.st_size > 384_000 or total + stat.st_size > 3_000_000 or len(files) >= 240:
                raise ValueError("snapshot exceeds the mobile indexing budget; use a smaller project/target")
            raw = f.read_bytes()
            raw.decode("utf-8")
            lines = raw.split(b"\n")
            rows = set()
            reader = rec(store, record.encode(), None)
            if not reader:
                raise ValueError("record unreadable: "+record)
            try:
                def occurrence(_, entry):
                    role = roles(entry)
                    if not role & 7 or role & (1 << 8):
                        return True
                    symbol = sym(entry)
                    ident = usr(symbol).text()
                    spelling = name(symbol).text().split("(", 1)[0]
                    if not ident or not spelling or not spelling.isidentifier():
                        return True
                    line, col = u(), u()
                    where(entry, C.byref(line), C.byref(col))
                    i, j = line.value-1, col.value-1
                    encoded = spelling.encode()
                    if i<0 or i>=len(lines) or j<0 or lines[i][j:j+len(encoded)] != encoded:
                        return True
                    # IndexStore is 1-based UTF-8 bytes; the mobile editor wants UTF-16.
                    before = lines[i][:j].decode("utf-8", errors="replace")
                    ui_col = len(before.encode("utf-16-le"))//2+1
                    label = kinds.get(kind(symbol),"declaration") if role & 3 else ""
                    rows.add((i+1, ui_col, spelling, ident, label))
                    return len(rows) + count <= 95_000
                occurrences(reader, None, handle_cb(occurrence))
            finally:
                close_r(reader)
            count += len(rows)
            if count > 95_000:
                raise ValueError("symbol budget exceeded; use a smaller target")
            total += len(raw)
            files[path] = {"fingerprint": fingerprint(raw), "symbols": [
                {"line":a,"column":b,"name":s,"usr":v,**({"kind":k} if k else {})} for a,b,s,v,k in sorted(rows)]}
    finally:
        dispose(store)
    return {"schema":1, "provider":"swift-clang-indexstore", "files":files, "sourceRoster":source_roster(root)}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--root", default=".", type=Path, help="original checkout used for the host build")
    p.add_argument("--store", required=True, type=Path, help="Swift/Clang index/store directory")
    p.add_argument("--library", help="explicit toolchain libIndexStore.so or .dylib")
    args = p.parse_args()
    root = args.root.resolve(strict=True)
    data = export(root, args.store.resolve(strict=True), args.library)
    output = json.dumps(data, separators=(",",":"), ensure_ascii=False).encode()
    if len(output) > 8_000_000:
        raise ValueError("index exceeds the 8 MB iPad limit")
    if not any(v["symbols"] for v in data["files"].values()):
        raise ValueError("no actionable source symbol positions were found")
    with tempfile.NamedTemporaryFile(dir=root, delete=False) as tmp:
        tmp.write(output)
    destination = root / "xtool-symbols.json"
    os.replace(tmp.name, destination)
    print(f"Exported {sum(len(v['symbols']) for v in data['files'].values())} compiler occurrences from {len(data['files'])} files to {destination.name}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, AttributeError) as ex:
        sys.exit(str(ex))
