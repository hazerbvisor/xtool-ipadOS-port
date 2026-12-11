#!/usr/bin/env python3
"""Print the exact source pin for a Rustudio kit; never fetch or run code."""
import argparse
from pathlib import Path
import re
import sys

PIN = Path(__file__).resolve().parents[1] / '.github' / 'rustudio-kit.revision'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('revision', nargs='?', help='override the committed pin with a full commit SHA')
    override = parser.parse_args().revision
    revision = override if override else PIN.read_text(encoding='ascii').removesuffix('\n')
    if not re.fullmatch('[0-9a-f]{40}', revision):
        parser.error('expected one full lowercase 40-character commit SHA')
    print(revision)


if __name__ == '__main__':
    try:
        main()
    except (OSError, UnicodeError) as exc:
        sys.exit(f'Cannot read the Rustudio revision: {exc}')
