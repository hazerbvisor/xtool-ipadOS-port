"""Local tests for manual CI routing, the source pin, and the Xcode command.
No GitHub calls, Mac runner, package fetching or signing.
"""
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
PIN = ROOT / 'scripts' / 'rustudio-kit-revision.py'
CHECK = ROOT / 'scripts' / 'check-mobile-workspace.sh'


class PreviewHandoffTests(unittest.TestCase):
    def test_only_opt_in_push_or_dispatch(self):
        for file, branch in [('mobile-2-check.yml', 'xtool-ci/run-mobile-checks'),
                             ('mobile-rustudio-kit.yml', 'xtool-ci/run-rustudio-kit')]:
            config = (ROOT / '.github/workflows' / file).read_text()
            events = config.split('\non:\n', 1)[1].split('\npermissions:\n', 1)[0].splitlines()
            self.assertEqual([s for s in events if s.startswith('  ') and not s.startswith('   ')],
                             ['  workflow_dispatch:', '  push:'])
            self.assertEqual(events[events.index('  push:') + 1:], [f"    branches: ['{branch}']"])
            self.assertIn("if: github.event_name == 'workflow_dispatch' || !github.event.deleted", config)
            self.assertIn('permissions:\n  contents: read\n', config)

    def test_rustudio_pin(self):
        expected = (ROOT / '.github/rustudio-kit.revision').read_text().strip()
        override = 'abcde12345' * 4
        for args, wanted in [([], expected), ([''], expected), ([override], override)]:
            result = subprocess.run([sys.executable, PIN, *args], text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, wanted + '\n')
        for bad in ['main', override.upper(), override[:-1], override + '\n']:
            result = subprocess.run([sys.executable, PIN, bad], capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(result.stdout)

    def test_ios_command_propagates_failure_and_does_not_sign(self):
        with tempfile.TemporaryDirectory() as t:
            folder = Path(t)
            for name, body in [('xcrun', 'test "$1 $2 $3" = "--sdk iphoneos --show-sdk-path"'),
                               ('xcodebuild', 'test "$1" != -version || exit 0\nprintf "%s\\n" "$@" > "$CAPTURE"\nexit 19')]:
                tool = folder / name
                tool.write_text('#!/bin/sh\n' + body + '\n')
                tool.chmod(0o755)
            captured = folder / 'args'
            env = {**os.environ, 'PATH': t + os.pathsep + os.environ['PATH'],
                   'CAPTURE': str(captured), 'DEVELOPER_DIR': str(folder)}
            result = subprocess.run(['bash', CHECK, '--ios'], cwd=t, env=env)
            self.assertEqual(result.returncode, 19)
            args = captured.read_text().splitlines()
            self.assertEqual(args[:5], ['build', '-scheme', 'XToolMobileApp', '-destination', 'generic/platform=iOS'])
            self.assertIn('CODE_SIGNING_ALLOWED=NO', args)
            self.assertNotIn('archive', args)
            self.assertNotIn('-allowProvisioningUpdates', args)


if __name__ == '__main__':
    unittest.main()
