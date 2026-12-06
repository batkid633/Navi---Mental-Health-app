"""The test gate must itself fail safely and preserve failing subprocess status."""
import os
from pathlib import Path
import subprocess
import sys
from verification.run import run_stage


def test_guard_blocks_network_original_source_and_outside_writes(tmp_path):
    probe = r'''
import os, socket, sys
from verification import offline_guard as guard
sys.addaudithook(guard.audit)
actions = [
 lambda: socket.socket().connect(('127.0.0.1', 9)),
 lambda: open(os.environ['NAVI_TEST_SOURCE_ROOT'] + '/synthetic-protected-probe.txt'),
 lambda: open('/tmp/navi-synthetic-forbidden-write.txt', 'w'),
]
for action in actions:
 try: action()
 except PermissionError: pass
 else: raise AssertionError('Safety guard allowed a forbidden operation')
assert len(guard.VIOLATIONS) == 3
print('Three forbidden operations blocked without accessing data')
'''
    result = subprocess.run([sys.executable, '-c', probe], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    assert 'Three forbidden operations blocked' in result.stdout


def test_failed_subprocess_can_never_be_reported_as_passed(tmp_path):
    result = run_stage('synthetic-failure', [sys.executable, '-c', 'raise SystemExit(7)'], os.environ.copy(), tmp_path)
    assert result['status'] == 'failed'
    assert result['exit_code'] == 7


def test_missing_executable_is_a_failed_stage(tmp_path):
    result = run_stage('synthetic-missing', ['navi-synthetic-no-such-command'], os.environ.copy(), tmp_path)
    assert result['status'] == 'failed'
    assert result['exit_code'] != 0
