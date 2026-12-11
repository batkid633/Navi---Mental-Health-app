"""Only invoked inside the demo Firestore/Storage emulator lifecycle."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import xml.etree.ElementTree as ET


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--junit', required=True, type=Path)
    args = parser.parse_args()
    if (os.environ.get('FIRESTORE_EMULATOR_HOST') != '127.0.0.1:8086'
            or os.environ.get('FIREBASE_STORAGE_EMULATOR_HOST') != '127.0.0.1:9199'):
        raise RuntimeError('Both isolated loopback emulators are required')
    for script in ['test/security_rules.cjs', 'test/beta_feedback_rules.cjs', 'test/sync_rules.cjs']:
        subprocess.run(['node', script], check=True)
    result = subprocess.run([sys.executable, '-m', 'pytest', '-q', 'test/security_emulator_test.py',
                             '--junitxml=' + str(args.junit)])
    if result.returncode:
        return result.returncode
    cases = ET.parse(args.junit).findall('.//testcase')
    if len(cases) < 8 or any(case.find('skipped') is not None for case in cases):
        raise RuntimeError('Required server emulator tests did not execute')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
