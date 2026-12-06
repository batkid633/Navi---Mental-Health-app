#!/usr/bin/env python3
"""Required local gate. Never deploys, signs in, or reads production data."""
import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
STAGES = ['source', 'python', 'flutter', 'browser', 'web', 'rules']


def command_path(name):
    result = shutil.which(name)
    if not result:
        raise RuntimeError(f'{name} is required; see verification/README.md')
    return result


def run_stage(name, command, env, reports):
    started = time.monotonic()
    path = reports / (name + '.log')
    print(f'[{name}] running', flush=True)
    try:
        with path.open('w', encoding='utf-8') as log:
            result = subprocess.run(command, cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT)
        code = result.returncode
    except (OSError, RuntimeError) as error:
        path.write_text(str(error))
        code = 1
    status = 'passed' if code == 0 else 'failed'
    print(f'[{name}] {status} ({time.monotonic() - started:.1f}s) — {path.relative_to(ROOT) if path.is_relative_to(ROOT) else path}', flush=True)
    if code:
        print('\n'.join(path.read_text(errors='replace').splitlines()[-15:]), flush=True)
    return {'stage': name, 'status': status, 'exit_code': code, 'log': str(path)}


def emulator_command(env, reports):
    # Use the pinned local installation, or an explicitly selected external one.
    package = Path(env.get('NAVI_FIREBASE_TEST_MODULES', ROOT / 'verification/package.json')).resolve()
    executable = package.parent / 'node_modules/.bin' / ('firebase.cmd' if os.name == 'nt' else 'firebase')
    if not executable.exists():
        raise RuntimeError('Install emulator tools with: npm ci --prefix verification')
    env['NAVI_FIREBASE_TEST_MODULES'] = str(package)
    env['FIREBASE_EMULATORS_PATH'] = env.get('FIREBASE_EMULATORS_PATH', str(ROOT / 'verification/.results/emulator-cache'))
    env['XDG_CONFIG_HOME'] = str(reports / 'firebase-config')
    env['FIREBASE_CLI_DISABLE_USAGE'] = 'true'
    config = reports / 'firebase.json'
    config.write_text(json.dumps({
        'firestore': {'rules': str(ROOT / 'firestore.rules')},
        'storage': {'rules': str(ROOT / 'storage.rules')},
        'emulators': {'firestore': {'host': '127.0.0.1', 'port': 8086},
                      'storage': {'host': '127.0.0.1', 'port': 9199},
                      'ui': {'enabled': False}, 'singleProjectMode': False},
    }))
    # The child runs all required emulator checks; a missing/zero-test run fails.
    parts = [sys.executable, str(ROOT / 'verification/emulator_stage.py'), '--junit', str(reports / 'emulator.xml')]
    shell_command = subprocess.list2cmdline(parts) if os.name == 'nt' else shlex.join(parts)
    return [str(executable), 'emulators:exec', '--only', 'firestore,storage',
            '--project', 'demo-navi-security', '--config', str(config), shell_command]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--only', nargs='+', choices=STAGES, help='Partial diagnostic run; does not satisfy the full gate')
    parser.add_argument('--report-dir', type=Path)
    args = parser.parse_args()
    selected = args.only or STAGES
    reports = (args.report_dir or ROOT / 'verification/.results' /
               datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S.%fZ')).resolve()
    reports.mkdir(parents=True, exist_ok=False)
    env = os.environ.copy()
    # Emulator commands need no cloud credentials. Preserve proxy/CA/tool paths,
    # but do not pass personal service credentials to test processes.
    for name in list(env):
        if (name.startswith(('OPENAI_', 'WHOOP_', 'FITBIT_', 'GOOGLE_HEALTH_', 'GOOGLE_APPLICATION_', 'CLOUDSDK_', 'OIC_'))
                or name in {'FIREBASE_TOKEN', 'GOOGLE_OAUTH_ACCESS_TOKEN'}):
            env.pop(name)
    env.update(CI='true', PYTHON_DOTENV_DISABLED='1', FLUTTER_SUPPRESS_ANALYTICS='true')
    results = []
    for name in selected:
        try:
            if name == 'source':
                command = [sys.executable, 'tools/check_sensitive_files.py', '--include-untracked']
            elif name == 'python':
                command = [sys.executable, 'verification/python_suite.py', '--junit', str(reports / 'backend.xml')]
            elif name == 'flutter':
                command = [command_path('flutter'), 'test', '--no-pub', '--coverage',
                           '--coverage-path=' + str(reports / 'lcov.info'), '--reporter', 'expanded',
                           '--dart-define=BACKEND_URL=https://example.invalid']
            elif name == 'browser':
                command = [command_path('flutter'), 'test', '--no-pub', '--platform', 'chrome',
                           '--reporter', 'expanded', 'test/platform_contract_test.dart',
                           '--dart-define=BACKEND_URL=https://example.invalid']
            elif name == 'web':
                command = [command_path('flutter'), 'build', 'web', '--no-pub',
                           '--dart-define=BACKEND_URL=https://example.invalid']
            else:
                command_path('java')
                # emulator_command sets only test-tool configuration, not secrets.
                rules_env = env.copy()
                command = emulator_command(rules_env, reports)
                results.append(run_stage(name, command, rules_env, reports))
                continue
            stage = run_stage(name, command, env, reports)
            results.append(stage)
            if name == 'source' and stage['status'] != 'passed':
                # Do not import/run potentially credential-bearing sources after
                # the redacted scan has detected an exposure.
                results.extend({'stage': remaining, 'status': 'blocked',
                                'reason': 'Source credential scan failed'}
                               for remaining in selected[selected.index(name) + 1:])
                break
            if name == 'source':
                results.append(run_stage('analyze', [command_path('flutter'), 'analyze', '--no-pub', '--no-fatal-infos'], env, reports))
        except (RuntimeError, OSError) as error:
            print(f'[{name}] blocked: {error}', flush=True)
            results.append({'stage': name, 'status': 'blocked', 'reason': str(error)})
    passed = all(item['status'] == 'passed' for item in results)
    complete = not args.only and passed
    revision = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    (reports / 'summary.json').write_text(json.dumps({'complete': complete, 'passed': passed,
        'revision': revision, 'finished_at_utc': datetime.now(timezone.utc).isoformat(),
        'scope': 'synthetic regression; no live cloud/device certification', 'results': results}, indent=2))
    print('FULL GATE PASSED' if complete else 'GATE FAILED' if not passed else 'PARTIAL RUN PASSED — full gate still required', flush=True)
    print(f'Report: {reports / "summary.json"}')
    return 0 if passed else 1


if __name__ == '__main__':
    raise SystemExit(main())
