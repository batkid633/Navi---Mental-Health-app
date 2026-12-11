"""Authoritative server state in Firestore. No local user-data fallback.

All writes serialize against the durable account deletion marker. The Admin SDK
bypasses client rules, so callers must always use a verified UID, never a body UID.
"""
from datetime import datetime, timezone
import hashlib
import uuid


class StoreUnavailable(RuntimeError):
    pass


class AccountDeleting(RuntimeError):
    pass


def client():
    import firebase_admin
    from firebase_admin import firestore
    if not firebase_admin._apps:
        firebase_admin.initialize_app()
    return firestore.client()


def account_state(db, uid):
    if not isinstance(uid, str) or not uid or '/' in uid:
        raise ValueError('Verified account UID required')
    return db.collection('_backend_account_state').document(uid)


def user_collection(db, uid, name):
    account_state(db, uid)  # Validate the identity before constructing a path.
    return db.collection('users').document(uid).collection(name)


def check_active(db, uid, transaction=None):
    data = account_state(db, uid).get(transaction=transaction).to_dict() or {}
    if data.get('status', 'active') != 'active':
        raise AccountDeleting('Account deletion is in progress or complete')


def read_collection(uid, name):
    db = client()
    # Do not return an old replica's cached snapshot after deletion begins.
    check_active(db, uid)
    result = {doc.id: doc.to_dict() for doc in user_collection(db, uid, name).stream()}
    check_active(db, uid)
    return result


def write_records(uid, name, records, *, merge=True, merge_record=None):
    from firebase_admin import firestore
    db = client()
    pairs = list(records)
    for start in range(0, len(pairs), 200):
        chunk = pairs[start:start + 200]
        @firestore.transactional
        def commit(transaction):
            check_active(db, uid, transaction)
            refs = [user_collection(db, uid, name).document(key) for key, _ in chunk]
            previous = [ref.get(transaction=transaction).to_dict() or {} for ref in refs] if merge_record else [{}] * len(refs)
            for ref, (_, value), old in zip(refs, chunk, previous):
                transaction.set(ref, merge_record(old, value) if merge_record else value, merge=merge)
        commit(db.transaction())
    return len(pairs)


def save_event(uid, event):
    payload = dict(event)
    payload.pop('user_id', None)
    return write_records(uid, 'backend_prediction_events', [(uuid.uuid4().hex, payload)], merge=False)


def cached_insight(uid, key):
    db = client()
    check_active(db, uid)
    data = user_collection(db, uid, 'backend_insight_cache').document(key).get().to_dict() or {}
    check_active(db, uid)
    return data.get('insight')


def begin_deletion(uid):
    from firebase_admin import firestore
    db = client()
    @firestore.transactional
    def begin(transaction):
        ref = account_state(db, uid)
        data = ref.get(transaction=transaction).to_dict() or {}
        if data.get('status') != 'deleted':
            transaction.set(ref, {'status': 'deleting', 'started_at': firestore.SERVER_TIMESTAMP}, merge=True)
    begin(db.transaction())


def complete_deletion(uid):
    db = client()
    # Verify metadata only; never read journal/audio contents during reconciliation.
    if db.collection('users').document(uid).get().exists:
        raise StoreUnavailable('Account profile deletion is incomplete')
    for name in ('journal_entries', 'audio_entries', 'keyboard_sessions', 'evaluation_feedback',
                 'mood_predictions', 'profile', 'notification_devices', 'consent_records',
                 'backend_ml_features', 'analytics_events', 'daily_analytics',
                 'wearable_connections', 'backend_prediction_events', 'backend_insight_cache'):
        if list(user_collection(db, uid, name).limit(1).stream()):
            raise StoreUnavailable('Cloud deletion is incomplete; retry cleanup')
    import os
    from google.cloud import storage
    project = os.getenv('GOOGLE_CLOUD_PROJECT') or os.getenv('SECRET_MANAGER_PROJECT_ID')
    bucket = os.getenv('FIREBASE_STORAGE_BUCKET') or (f'{project}.firebasestorage.app' if project else None)
    if not bucket:
        raise StoreUnavailable('Configure FIREBASE_STORAGE_BUCKET for deletion reconciliation')
    with storage.Client(project=project) as blobs:
        if next(iter(blobs.list_blobs(bucket, prefix=f'users/{uid}/audio/', max_results=1)), None) is not None:
            raise StoreUnavailable('Audio deletion is incomplete; retry cleanup')
    for doc in user_collection(db, uid, 'sync_tombstones').stream():
        doc.reference.delete()
    account_state(db, uid).set({'status': 'deleted', 'completed_at': datetime.now(timezone.utc)}, merge=True)


def authorize_request(uid, per_minute, *, allow_deleting=False):
    """Shared verified-UID quota; one bounded counter document per account."""
    from firebase_admin import firestore
    db = client()
    key = hashlib.sha256(uid.encode()).hexdigest()
    ref = db.collection('_backend_request_limits').document(key)
    window = int(datetime.now(timezone.utc).timestamp()) // 60
    @firestore.transactional
    def reserve(transaction):
        state = account_state(db, uid).get(transaction=transaction).to_dict() or {}
        status = state.get('status', 'active')
        if status != 'active' and not (allow_deleting and status in ('deleting', 'deleted')):
            raise AccountDeleting('Account deletion is in progress or complete')
        data = ref.get(transaction=transaction).to_dict() or {}
        count = data.get('count', 0) if data.get('window') == window else 0
        if type(count) is not int or count < 0:
            raise StoreUnavailable('Invalid request counter')
        if per_minute > 0 and count >= per_minute:
            return False
        transaction.set(ref, {'window': window, 'count': count + 1})
        return True
    return reserve(db.transaction())
