#!/usr/bin/env python3
"""Validate the helper's *command routing*, not CoreSimulator, using a fake Xcode toolchain."""
import json
import os
import pathlib
import subprocess
import sys
import tempfile


def main():
    script = pathlib.Path(sys.argv[1]).absolute()
    with tempfile.TemporaryDirectory(prefix="xtool-handoff-test ") as tmp:
        root = pathlib.Path(tmp)
        tools = root/"bin"; tools.mkdir()
        project = root/"Two Words.xcodeproj"; project.mkdir()
        log = root/"calls.jsonl"
        fake = """#!/usr/bin/env python3
import sys, json, os, pathlib, plistlib
tool=pathlib.Path(sys.argv[0]).name
a=sys.argv[1:]
with open(os.environ['COMMAND_LOG'], 'a') as f: f.write(json.dumps([tool]+a)+'\\n')
if tool=='xcodebuild':
    derived=pathlib.Path(a[a.index('-derivedDataPath')+1])
    products=derived/'Build'/'Products'/'Debug-iphonesimulator'
    app=products/'Space App.app'
    if '-showBuildSettings' in a:
        print(json.dumps([{'target':'Space App','buildSettings':{'PRODUCT_TYPE':'com.apple.product-type.application','TARGET_BUILD_DIR':str(products),'FULL_PRODUCT_NAME':app.name}}]))
    else:
        app.mkdir(parents=True)
        (app/'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier':'org.example.SpaceApp'},fmt=plistlib.FMT_BINARY))
"""
        for t in ("xcodebuild","xcrun"):
            f=tools/t; f.write_text(fake); f.chmod(0o755)
        env = {**os.environ, "PATH":str(tools)+":"+os.environ['PATH'], "COMMAND_LOG":str(log), "TMPDIR":str(root)}
        device = 'A1234567-89AB-CDEF-0123-456789ABCDEF'
        subprocess.run(["bash",str(script),str(project),"Space App",device], env=env, check=True)
        calls = [json.loads(x) for x in log.read_text().splitlines()]
        assert len(calls)==5, calls
        assert calls[0][:7] == ['xcodebuild','-project',str(project),'-scheme','Space App','-configuration','Debug'],calls[0]
        assert calls[0][-1]=='build' and calls[0][calls[0].index('-sdk')+1]=='iphonesimulator'
        assert '-showBuildSettings' in calls[1]
        assert calls[2]==['xcrun','simctl','bootstatus',device,'-b']
        assert calls[3][:4]==['xcrun','simctl','install',device] and calls[3][-1].endswith('/Space App.app')
        assert calls[4]==['xcrun','simctl','launch',device,'org.example.SpaceApp']
        print("PASS: simulated Xcode builds and simulator boot/install/launch route to chosen UUID, including paths with spaces")


if __name__ == '__main__':
    main()
