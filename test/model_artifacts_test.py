"""Never load or execute trained artifacts; all archive payloads are fabricated."""
import hashlib
import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch
from backend import model_artifacts as assets


class ApprovedArtifactsTest(unittest.TestCase):
    def bundle(self, root, *, extra=None, active='fixture.pkl'):
        archive = root / 'synthetic.tar.gz'
        with tarfile.open(archive, 'w:gz') as output:
            for name, data in {'metadata.json': json.dumps({'active_model': active}).encode(),
                               'fixture.pkl': b'SYNTHETIC_NOT_EXECUTABLE_MODEL', **(extra or {})}.items():
                info = tarfile.TarInfo(name)
                info.size = len(data)
                output.addfile(info, io.BytesIO(data))
        return archive, hashlib.sha256(archive.read_bytes()).hexdigest()

    def test_exact_approved_bundle_is_extracted_without_loading_pickle(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive, checksum = self.bundle(root)
            assets.unpack_approved_bundle(archive, root / 'output', checksum)
            self.assertEqual((root / 'output/fixture.pkl').read_bytes(), b'SYNTHETIC_NOT_EXECUTABLE_MODEL')

    def test_bad_digest_cannot_write_model_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive, _ = self.bundle(root)
            with self.assertRaises(ValueError):
                assets.unpack_approved_bundle(archive, root / 'output', '0' * 64)
            self.assertFalse((root / 'output').exists())

    def test_traversal_private_data_and_manifest_escape_are_rejected_before_writes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for extra, active in [({'../escape.pkl': b'synthetic'}, 'fixture.pkl'),
                                  ({'data/records.pkl': b'synthetic'}, 'fixture.pkl'),
                                  ({'private.csv': b'synthetic'}, 'fixture.pkl'),
                                  ({}, '../escape.pkl')]:
                archive, checksum = self.bundle(root, extra=extra, active=active)
                with self.assertRaises(ValueError):
                    assets.unpack_approved_bundle(archive, root / 'output', checksum)
                self.assertFalse((root / 'output').exists())

    def test_unpinned_or_missing_production_bundle_never_accesses_cloud(self):
        import os
        with patch.dict(os.environ, {'ENVIRONMENT': 'production', 'MODEL_BUNDLE_GCS_URI': '', 'MODEL_BUNDLE_SHA256': ''}):
            with self.assertRaises(RuntimeError):
                assets.ensure_model_assets(Path('synthetic-unused'))
        with patch.dict(os.environ, {'ENVIRONMENT': 'production', 'MODEL_BUNDLE_GCS_URI': 'gs://synthetic-bucket/model.tar.gz', 'MODEL_BUNDLE_SHA256': ''}):
            with self.assertRaises(ValueError):
                assets.ensure_model_assets(Path('synthetic-unused'))
