"""Server-only, per-user wearable tokens and single-use OAuth state.

Client Firestore rules intentionally grant no access to wearable_connections.
Never fall back to the historical shared token file or global token secrets.
"""
import base64
from contextlib import contextmanager
from contextvars import ContextVar
from datetime import datetime, timezone
from functools import wraps
import hashlib
import hmac
import json
import secrets
import time

_user = ContextVar("wearable_user", default=None)


def current_user():
    uid = _user.get()
    if not uid:
        raise ValueError("Wearable operation requires an authenticated user")
    return uid


@contextmanager
def user_scope(uid):
    if not isinstance(uid, str) or not uid or "/" in uid:
        raise ValueError("Invalid wearable user")
    token = _user.set(uid)
    try:
        yield
    finally:
        _user.reset(token)


def scoped(function):
    @wraps(function)
    def run(*args, user_id=None, **kwargs):
        with user_scope(user_id or current_user()):
            return function(*args, **kwargs)
    return run


def _document(provider):
    import firebase_admin
    from firebase_admin import firestore
    if not firebase_admin._apps:
        firebase_admin.initialize_app()
    return (firestore.client().collection("users").document(current_user())
            .collection("wearable_connections").document(provider))


def load_tokens(provider):
    data = _document(provider).get().to_dict() or {}
    tokens = data.get("tokens")
    if not isinstance(tokens, dict):
        raise FileNotFoundError("Wearable is not connected for this user")
    return tokens


def save_tokens(provider, tokens):
    _document(provider).set({"tokens": tokens, "updated_at": datetime.now(timezone.utc)}, merge=True)


def issue_state(provider, key):
    nonce = secrets.token_urlsafe(32)
    payload = base64.urlsafe_b64encode(json.dumps({
        "uid": current_user(), "provider": provider, "iat": int(time.time()), "nonce": nonce,
    }, separators=(",", ":")).encode()).decode().rstrip("=")
    signature = hmac.new(key.encode(), payload.encode(), hashlib.sha256).hexdigest()
    # One pending authorization per user/provider. Starting again invalidates the old link.
    _document(provider).set({"oauth_nonce": nonce}, merge=True)
    return f"{payload}.{signature}"


def validate_state(state, provider, key):
    try:
        payload, signature = state.split(".")
        expected = hmac.new(key.encode(), payload.encode(), hashlib.sha256).hexdigest()
        if not hmac.compare_digest(signature, expected):
            raise ValueError()
        data = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        issued = data["iat"]
        if (data["provider"] != provider or not isinstance(issued, int)
                or issued > time.time() + 60 or time.time() - issued > 600
                or not isinstance(data["nonce"], str) or not data["nonce"]):
            raise ValueError()
        with user_scope(data["uid"]):
            pass
        return data
    except (ValueError, TypeError, KeyError, UnicodeError) as exc:
        raise ValueError("Invalid or expired OAuth state") from exc


def consume_state(provider, data):
    from firebase_admin import firestore
    ref = _document(provider)
    @firestore.transactional
    def consume(transaction):
        snapshot = ref.get(transaction=transaction)
        if (snapshot.to_dict() or {}).get("oauth_nonce") != data["nonce"]:
            raise ValueError("OAuth state was replaced or already used")
        transaction.update(ref, {"oauth_nonce": firestore.DELETE_FIELD})
    consume(firestore.client().transaction())


def callback(provider, signing_key):
    def decorate(function):
        @wraps(function)
        def run(code, state, redirect_uri=None):
            data = validate_state(state, provider, signing_key())
            with user_scope(data["uid"]):
                consume_state(provider, data)
                return function(code, state, redirect_uri)
        return run
    return decorate
