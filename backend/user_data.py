import hashlib
import math
import numbers
import re
import shutil
from datetime import date, datetime
from pathlib import Path
from typing import Any

import pandas as pd

try:
    from research_schema import model_dataset_frame
except ModuleNotFoundError:
    from .research_schema import model_dataset_frame


BACKEND_DIR = Path(__file__).resolve().parent
USER_DATA_DIR = BACKEND_DIR / "user_runtime_data"
GLOBAL_DATA_DIR = BACKEND_DIR / "data"


def _ensure_firebase_app() -> bool:
    try:
        import firebase_admin
    except ImportError:
        return False

    try:
        if not firebase_admin._apps:
            firebase_admin.initialize_app()
        return True
    except Exception:
        return False


def safe_user_id(user_id: str) -> str:
    return re.sub(r"[^A-Za-z0-9_.-]", "_", user_id or "unknown")


def user_storage_key(user_id: str) -> str:
    digest = hashlib.sha256((user_id or "unknown").encode("utf-8")).hexdigest()[:24]
    label = safe_user_id(user_id)[:40].strip("._-") or "user"
    return f"{digest}_{label}"


def user_dir(user_id: str) -> Path:
    path = USER_DATA_DIR / user_storage_key(user_id)
    path.mkdir(parents=True, exist_ok=True)
    return path


def user_logs_dir(user_id: str) -> Path:
    path = user_dir(user_id) / "logs"
    path.mkdir(parents=True, exist_ok=True)
    return path


def user_dataset_path(user_id: str) -> Path:
    return user_dir(user_id) / "ml_daily_dataset.csv"


def user_daily_features_path(user_id: str) -> Path:
    return user_dir(user_id) / "daily_features.csv"


def _feature_collection(user_id: str):
    if not _ensure_firebase_app():
        return None

    try:
        from firebase_admin import firestore
    except ImportError:
        return None

    return (
        firestore.client()
        .collection("users")
        .document(user_id)
        .collection("backend_ml_features")
    )


def _feature_collections(user_id):
    canonical = _feature_collection(user_id)
    if canonical is None:
        raise RuntimeError("Firebase is unavailable; feature operation cannot be confirmed")
    from firebase_admin import firestore
    legacy = (firestore.client().collection("users").document(user_storage_key(user_id))
              .collection("backend_ml_features"))
    return [legacy, canonical]


def load_user_feature_records(user_id: str) -> list[dict[str, Any]]:
    try:
        from runtime_store import read_collection
    except ModuleNotFoundError:
        from .runtime_store import read_collection
    # Legacy hashed paths are read first; canonical records win by date.
    from firebase_admin import firestore
    if not _ensure_firebase_app():
        raise RuntimeError("Durable feature storage is unavailable")
    try:
        from runtime_store import client, check_active
    except ModuleNotFoundError:
        from .runtime_store import client, check_active
    check_active(client(), user_id)
    records = {}
    for collection in _feature_collections(user_id):
        for doc in collection.stream():
            record = doc.to_dict()
            if record and record.get('date'):
                records[str(record['date'])] = record
    # Validate the durable lifecycle before and after the read, even for legacy data.
    try:
        from runtime_store import client, check_active
    except ModuleNotFoundError:
        from .runtime_store import client, check_active
    check_active(client(), user_id)
    return list(records.values())


def load_dataset_frame(user_id: str | None = None) -> pd.DataFrame:
    if user_id:
        rows = load_user_feature_records(user_id)
        return model_dataset_frame(rows) if rows else pd.DataFrame()
    # Explicit offline/admin training only; authenticated callers never enter here.
    return pd.read_csv(GLOBAL_DATA_DIR / 'ml_daily_dataset.csv')


def persist_user_feature_records(user_id: str, records: list[dict[str, Any]]) -> int:
    try:
        from runtime_store import write_records
    except ModuleNotFoundError:
        from .runtime_store import write_records
    pairs = []
    for record in records:
        raw_date = record.get('date')
        date_value = raw_date.date().isoformat() if isinstance(raw_date, datetime) else str(raw_date or '')
        if not re.fullmatch(r'\d{4}-\d{2}-\d{2}', date_value):
            raise ValueError('A valid feature date is required')
        pairs.append((date_value, {**_json_safe(record), 'date': date_value}))
    try:
        from biometric_normalization import preserve_biometrics
    except ModuleNotFoundError:
        from .biometric_normalization import preserve_biometrics
    return write_records(user_id, 'backend_ml_features', pairs,
                         merge_record=lambda old, new: _json_safe(preserve_biometrics([new], [old])[0]))


def hydrate_user_dataset_from_firestore(user_id: str) -> bool:
    # Kept for callers that only need to test for available owned history.
    # Online inference uses the in-memory durable frame, never a replica-local CSV.
    return not load_dataset_frame(user_id).empty


def _json_safe(value: Any) -> Any:
    if value is None or isinstance(value, (str, bool)):
        return value
    if isinstance(value, numbers.Integral):
        return int(value)
    if isinstance(value, numbers.Real):
        number = float(value)
        return number if math.isfinite(number) else None
    if isinstance(value, (datetime, date)):
        return value.isoformat()
    if isinstance(value, dict):
        return {str(key): _json_safe(item) for key, item in value.items()}
    if isinstance(value, (list, tuple, set)):
        return [_json_safe(item) for item in value]
    try:
        if pd.isna(value):
            return None
    except (TypeError, ValueError):
        pass
    return value


def export_user_runtime_data(user_id: str) -> dict[str, Any]:
    try:
        from runtime_store import read_collection
    except ModuleNotFoundError:
        from .runtime_store import read_collection
    return {
        'runtime_files': {},
        'firestore_backend_ml_features': {str(row['date']): _json_safe(row) for row in load_user_feature_records(user_id)},
        'prediction_history': read_collection(user_id, 'backend_prediction_events'),
        'insight_cache': read_collection(user_id, 'backend_insight_cache'),
    }


def delete_user_runtime_data(user_id: str) -> dict[str, Any]:
    try:
        from runtime_store import begin_deletion, client, user_collection, account_state
    except ModuleNotFoundError:
        from .runtime_store import begin_deletion, client, user_collection, account_state
    begin_deletion(user_id)
    db = client()
    deleted = 0
    for collection in [*_feature_collections(user_id), *[
        user_collection(db, user_id, name) for name in
        ('wearable_connections', 'backend_prediction_events', 'backend_insight_cache')]]:
        while True:
            docs = list(collection.limit(100).stream())
            if not docs:
                break
            batch = db.batch()
            for doc in docs:
                batch.delete(doc.reference)
            batch.commit()
            deleted += len(docs)
    db.collection('beta_feedback_snapshots').document(user_id).delete()
    runtime_dir = USER_DATA_DIR / user_storage_key(user_id)
    if runtime_dir.exists():
        shutil.rmtree(runtime_dir)
    # Other replicas cannot use old files: every authenticated read checks the
    # permanent shared deletion marker and no online path reads these caches.
    return {'deleted_runtime_dir': True, 'deleted_feature_docs': deleted, 'status': (account_state(db, user_id).get().to_dict() or {}).get('status', 'deleting')}


def active_dataset_path(user_id: str | None = None) -> Path:
    if user_id:
        raise ValueError('Authenticated datasets must use the durable in-memory reader')
    return GLOBAL_DATA_DIR / 'ml_daily_dataset.csv'
