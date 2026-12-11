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
        included = []
        for name in copies:
            matches = list((ROOT / 'backend').glob(name))
            self.assertTrue(matches, name)
            included.extend(path.name for path in matches)
        for required in ['wearable_store.py', 'runtime_store.py', 'request_guard.py', 'model_artifacts.py']:
            self.assertIn(required, included)
        self.assertNotIn('data/', copies)
        self.assertNotIn('ml/models/', copies)

    def test_build_upload_boundary_excludes_private_runtime_paths(self):
        rules = set((ROOT / 'backend/.gcloudignore').read_text().splitlines())
        for path in ['.env', '.env.*', 'user_runtime_data/**', 'credentials/**',
                     'tokens/**', 'recovery_artifacts/**', 'data/**', 'ml/models/**', '*.pem', '*.key']:
            self.assertIn(path, rules)
