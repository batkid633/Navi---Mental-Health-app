"""Run backend tests against source copies and generated assets, never real data."""
import argparse
import csv
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE_SCHEMAS = {
    'backend/ml/feature_schema.json',
    'backend/ml/research_daily_feature_schema.json',
}


def clean_environment():
    env = os.environ.copy()
    prefixes = ('LLM_', 'VERTEX_', 'OPENAI_', 'WHOOP_', 'FITBIT_', 'GOOGLE_HEALTH_', 'SECRET_MANAGER_',
                'GOOGLE_APPLICATION_', 'FIREBASE_', 'ANALYTICS_', 'RESEARCH_')
    for name in list(env):
        if name.startswith(prefixes):
            env.pop(name)
    env.update(PYTHON_DOTENV_DISABLED='1', ENVIRONMENT='development', AUTH_REQUIRED='true',
               GOOGLE_CLOUD_PROJECT='demo-navi-regression',
               ALLOW_CORS_FROM='https://app.example.invalid', RESEARCH_UID_HASH_SALT='synthetic-research-only-salt', ANALYTICS_UID_HASH_SALT='synthetic-test-only-salt', PYTHONDONTWRITEBYTECODE='1')
    return env


def copy_sources(destination):
    # Include new nonignored code before commit, while excluding runtime/data
    # folders and using an explicit extension/schema allowlist.
    tracked = subprocess.check_output(['git', 'ls-files', '--cached', '--others',
                                       '--exclude-standard', '-z'], cwd=ROOT).decode().split('\0')
    private_prefixes = ('backend/data/', 'backend/logs/', 'backend/user_runtime_data/',
                        'backend/ml/models/', 'credentials/', 'tokens/')
    selected = {
        name for name in tracked if name and not name.startswith(private_prefixes) and (
            (name.startswith(('backend/', 'test/', 'lib/', 'tools/')) and name.endswith(('.py', '.dart')))
            or name in SOURCE_SCHEMAS
            or name in {'backend/Dockerfile', 'backend/requirements.txt', 'backend/.gcloudignore'}
        )
    }
    # Verification itself is source-only; never traverse dependency/report trees.
    for directory, subdirs, files in os.walk(ROOT / 'verification'):
        subdirs[:] = [name for name in subdirs if name not in {'node_modules', '.results', '__pycache__'}]
        selected.update(str((Path(directory) / name).relative_to(ROOT)) for name in files if name.endswith('.py'))
    selected.update(str(p.relative_to(ROOT)) for p in (ROOT / 'test').glob('*regression*.py'))
    for name in sorted(selected):
        if name.startswith(private_prefixes):
            raise RuntimeError('Private runtime/model data must not be in the source fixture allowlist')
        source = ROOT / name
        if source.is_symlink():
            raise RuntimeError(f'Source symlink is not permitted in the test sandbox: {name}')
        target = destination / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)


def synthetic_assets(destination):
    import joblib
    import numpy as np
    from sklearn.dummy import DummyRegressor
    features = json.loads((destination / 'backend/ml/feature_schema.json').read_text())
    models = destination / 'backend/ml/models'
    models.mkdir(parents=True)
    model = DummyRegressor(strategy='constant', constant=0.1).fit(
        np.zeros((8, len(features))), np.full(8, 0.1))
    joblib.dump(model, models / 'synthetic-model.pkl')
    (models / 'metadata.json').write_text(json.dumps({'active_model': 'synthetic-model.pkl'}))
    data = destination / 'backend/data'
    data.mkdir(parents=True)
    rows = [{'date': f'2026-01-{day:02d}', **dict.fromkeys(features, 0.1),
             'sentiment_today': 0.2, 'Next_day_delta': 0.1} for day in range(1, 29)]
    for name in ['ml_daily_dataset.csv', 'daily_features.csv', 'whoop_daily_metrics.csv']:
        with (data / name).open('w', newline='') as handle:
            writer = csv.DictWriter(handle, fieldnames=list(rows[0]))
            writer.writeheader()
            writer.writerows(rows)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--junit', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='navi_synthetic_regression_') as temporary:
        sandbox = Path(temporary)
        copy_sources(sandbox)
        synthetic_assets(sandbox)
        env = clean_environment()
        env.update(PYTHONPATH=str(sandbox), NAVI_TEST_SOURCE_ROOT=str(ROOT),
                   NAVI_TEST_SANDBOX=str(sandbox), TMPDIR=str(sandbox / 'tmp'))
        (sandbox / 'tmp').mkdir()
        command = [sys.executable, '-m', 'pytest', '-p', 'verification.offline_guard',
                   '-q', 'test', 'verification/python_tests', '--import-mode=importlib',
                   '-o', 'python_files=test_*.py *_test.py']
        if args.junit:
            command.append('--junitxml=' + str(sandbox / 'junit.xml'))
        result = subprocess.run(command, cwd=sandbox, env=env)
        if args.junit and (sandbox / 'junit.xml').exists():
            args.junit.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(sandbox / 'junit.xml', args.junit)
        return result.returncode


if __name__ == '__main__':
    raise SystemExit(main())
