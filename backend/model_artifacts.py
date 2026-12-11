"""Load an operator-approved immutable model bundle, never repository datasets.

Pickle/joblib artifacts can execute code. A checksum establishes the approved
artifact identity, not trustworthiness of its training data or contents.
"""
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import tarfile
import tempfile
import threading
from urllib.parse import urlsplit

_lock = threading.Lock()
_loaded = None
MAX_BUNDLE_BYTES = 100 * 1024 * 1024


def unpack_approved_bundle(archive, destination, expected_sha256):
    archive, destination = Path(archive), Path(destination)
    if not re.fullmatch(r'[a-f0-9]{64}', expected_sha256 or ''):
        raise ValueError('A pinned SHA256 model bundle digest is required')
    if archive.stat().st_size > MAX_BUNDLE_BYTES:
        raise ValueError('Model bundle is too large')
    digest = hashlib.sha256()
    with archive.open('rb') as handle:
        for chunk in iter(lambda: handle.read(64 * 1024), b''):
            digest.update(chunk)
    if digest.hexdigest() != expected_sha256:
        raise ValueError('Model bundle digest does not match')
    with tarfile.open(archive, 'r:gz') as bundle:
        members = []
        total = 0
        names = set()
        for member in bundle:
            members.append(member)
            if len(members) > 100:
                raise ValueError('Too many model artifacts')
            path = PurePosixPath(member.name)
            if (not member.isfile() or path.is_absolute() or '..' in path.parts or
                    '\\' in member.name or not path.parts or
                    path.suffix not in {'.json', '.pkl', '.joblib', '.npz', '.npy'} or
                    any(part in {'data', 'logs', 'credentials', 'tokens', 'user_runtime_data'} for part in path.parts) or
                    str(path) in names):
                raise ValueError('Unsafe or unapproved model artifact path')
            total += member.size
            if total > MAX_BUNDLE_BYTES:
                raise ValueError('Expanded model bundle is too large')
            names.add(str(path))
        if total > MAX_BUNDLE_BYTES or 'metadata.json' not in names:
            raise ValueError('Invalid model bundle manifest or size')
        manifest_member = next(member for member in members if member.name == 'metadata.json')
        if manifest_member.size > 256 * 1024:
            raise ValueError('Model manifest is too large')
        metadata = json.loads(bundle.extractfile(manifest_member).read())
        active = metadata.get('active_model')
        if not isinstance(active, str) or not re.fullmatch(r'[A-Za-z0-9_.-]+\.(pkl|joblib)', active) or active not in names:
            raise ValueError('Model manifest must select a bundled local model file')
        # Validate all paths before writing any target file.
        destination.mkdir(parents=True, exist_ok=True)
        for member in members:
            target = destination / member.name
            if target.is_symlink() or any(parent.is_symlink() for parent in target.parents if parent != destination.parent):
                raise ValueError('Model destination cannot contain symlinks')
            target.parent.mkdir(parents=True, exist_ok=True)
            with bundle.extractfile(member) as source, target.open('wb') as output:
                shutil.copyfileobj(source, output, length=64 * 1024)


def ensure_model_assets(destination):
    global _loaded
    uri = os.getenv('MODEL_BUNDLE_GCS_URI', '').strip()
    checksum = os.getenv('MODEL_BUNDLE_SHA256', '').strip()
    production = os.getenv('ENVIRONMENT', '').lower() == 'production'
    if not uri:
        if production:
            raise RuntimeError('Configure an approved model bundle before enabling legacy model serving')
        return  # Development/tests may supply explicitly synthetic fixture assets.
    if not re.fullmatch(r'[a-f0-9]{64}', checksum):
        raise ValueError('A pinned model bundle SHA256 is required')
    parsed = urlsplit(uri)
    if parsed.scheme != 'gs' or not parsed.netloc or not parsed.path.strip('/') or parsed.query or parsed.fragment:
        raise ValueError('Model artifacts must use an explicit gs:// object')
    identity = (uri, checksum, str(destination))
    with _lock:
        if _loaded == identity:
            return
        from google.cloud import storage
        with tempfile.TemporaryDirectory(prefix='navi_approved_model_') as temporary:
            archive = Path(temporary) / 'bundle.tar.gz'
            with storage.Client() as client:
                blob = client.bucket(parsed.netloc).blob(parsed.path.lstrip('/'))
                blob.reload()
                if blob.size is None or blob.size > MAX_BUNDLE_BYTES:
                    raise ValueError('Approved model object is too large')
                blob.download_to_filename(str(archive), if_generation_match=blob.generation)
            staging = Path(temporary) / 'models'
            unpack_approved_bundle(archive, staging, checksum)
            destination = Path(destination)
            destination.mkdir(parents=True, exist_ok=True)
            for path in staging.rglob('*'):
                if path.is_file():
                    target = destination / path.relative_to(staging)
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(path, target)
            _loaded = identity
