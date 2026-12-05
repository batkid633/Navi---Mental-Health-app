"""Validate packaging metadata without loading data/model artifacts or credentials."""
from pathlib import Path
import shlex
import unittest

ROOT = Path(__file__).resolve().parents[1]


class ContainerPackagingTest(unittest.TestCase):
    def test_runtime_wearable_module_is_in_container_context(self):
        copies = []
        for line in (ROOT / 'backend/Dockerfile').read_text().splitlines():
            if not line.startswith('COPY '):
                continue
            parts = shlex.split(line)
            if parts and parts[0] == 'COPY':
                copies.extend(parts[1:-1])
        self.assertIn('wearable_store.py', copies)
        for name in copies:
            self.assertTrue((ROOT / 'backend' / name).exists(), name)

    def test_build_upload_boundary_excludes_private_runtime_paths(self):
        rules = set((ROOT / 'backend/.gcloudignore').read_text().splitlines())
        for path in ['.env', '.env.*', 'user_runtime_data/**', 'credentials/**',
                     'tokens/**', 'recovery_artifacts/**', '*.pem', '*.key']:
            self.assertIn(path, rules)
