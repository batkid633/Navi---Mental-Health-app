"""Audit regressions using real routing and synthetic data only."""
from dataclasses import replace
from unittest.mock import Mock
import importlib
import pytest
from fastapi import FastAPI, Request
from fastapi.testclient import TestClient
from verification.python_tests.test_api_regression import client, owner, api, AUTH, DATA


def test_owned_dataset_never_falls_back_to_seed_or_replica_csv(monkeypatch, tmp_path):
    monkeypatch.setattr(DATA, 'GLOBAL_DATA_DIR', tmp_path / 'forbidden-seed')
    monkeypatch.setattr(DATA, 'load_user_feature_records', lambda uid: [])
    trap = Mock(side_effect=AssertionError('No CSV read is permitted for an authenticated user'))
    monkeypatch.setattr(DATA.pd, 'read_csv', trap)
    assert DATA.load_dataset_frame('synthetic-owned').empty
    with pytest.raises(ValueError):
        DATA.active_dataset_path('synthetic-owned')
    monkeypatch.setattr(DATA, 'load_user_feature_records', lambda uid: [
        {'date': '2026-01-01', 'sentiment_today': .8}])
    assert DATA.load_dataset_frame('synthetic-owned').iloc[0]['sentiment_today'] == .8
    trap.assert_not_called()


@pytest.mark.parametrize('count', [0, -1])
def test_failed_durable_save_is_never_acknowledged(owner, monkeypatch, count):
    monkeypatch.setattr(api, 'persist_user_feature_records', lambda uid, records: count)
    response = owner.post('/ml/daily-features', json={'records': [
        {'date': '2026-01-01', 'sentiment_today': .2}]})
    assert response.status_code == 503
    assert 'saved' not in response.json()


def test_header_rotation_does_not_bypass_preauth_limit(client, monkeypatch):
    api._rate_limit_windows.clear()
    monkeypatch.setattr(api, 'SETTINGS', replace(api.SETTINGS, preauth_rate_limit_per_minute=2))
    codes = [client.get('/version', headers={'Authorization': f'Bearer synthetic-{i}',
             'x-forwarded-for': f'192.0.2.{i}'}).status_code for i in range(3)]
    assert codes == [200, 200, 429]
    assert len(api._rate_limit_windows) == 1


def test_unknown_paths_do_not_create_unbounded_monitoring_keys(client):
    api._rate_limit_windows.clear()
    for i in range(20):
        assert client.get(f'/synthetic-unknown-{i}').status_code == 404
    assert not any(key.startswith('/synthetic-unknown-') for key in api.MONITORING_STATE['requests_by_path'])


def test_auth_checks_revocation_before_shared_authorization(client, monkeypatch):
    import runtime_store
    monkeypatch.setattr(AUTH, '_ensure_firebase_app', lambda: None)
    verify = Mock(return_value={'uid': 'synthetic-admin', 'admin': True})
    authorize = Mock(return_value=True)
    monkeypatch.setattr(AUTH.firebase_auth, 'verify_id_token', verify)
    monkeypatch.setattr(runtime_store, 'authorize_request', authorize)
    assert client.get('/monitoring/summary', headers={'Authorization': 'Bearer synthetic'}).status_code == 200
    verify.assert_called_once_with('synthetic', check_revoked=True)
    assert authorize.call_args.args[0] == 'synthetic-admin'


@pytest.mark.parametrize('failure,status', [
    ('quota', 429), ('store', 503), ('deleting', 409),
])
def test_authorization_store_failures_are_closed(client, monkeypatch, failure, status):
    import runtime_store
    monkeypatch.setattr(AUTH, '_ensure_firebase_app', lambda: None)
    monkeypatch.setattr(AUTH.firebase_auth, 'verify_id_token', Mock(return_value={'uid': 'synthetic-admin', 'admin': True}))
    operation = Mock(return_value=False)
    if failure == 'store':
        operation.side_effect = RuntimeError('PRIVATE_SYNTHETIC_DETAIL')
    elif failure == 'deleting':
        operation.side_effect = runtime_store.AccountDeleting('PRIVATE_SYNTHETIC_DETAIL')
    monkeypatch.setattr(runtime_store, 'authorize_request', operation)
    response = client.get('/monitoring/summary', headers={'Authorization': 'Bearer synthetic'})
    assert response.status_code == status
    assert 'PRIVATE_SYNTHETIC_DETAIL' not in response.text


def test_request_body_guard_rejects_before_endpoint():
    from backend.request_guard import RequestBodyLimit
    app = FastAPI()
    reached = []
    app.add_middleware(RequestBodyLimit, max_bytes=8)
    @app.post('/synthetic')
    async def consume(request: Request):
        reached.append(True)
        await request.body()
        return {'ok': True}
    with TestClient(app) as connection:
        assert connection.post('/synthetic', content=b'x' * 9).status_code == 413
        assert not reached
        assert connection.post('/synthetic', content=b'x' * 8).status_code == 200


def test_predictive_cache_is_durable_and_never_writes_local_files(monkeypatch):
    insights = importlib.import_module(api.generate_insight.__module__)
    import runtime_store
    stored = {}
    monkeypatch.setattr(runtime_store, 'write_records', lambda uid, name, pairs, **kw:
                        stored.update({(uid, name, key): value for key, value in pairs}))
    monkeypatch.setattr(runtime_store, 'cached_insight', lambda uid, key:
                        stored.get((uid, 'backend_insight_cache', key), {}).get('insight'))
    context = {'predicted_delta': .1, 'model_version': 'synthetic-v1'}
    insights.save_cached_insight('2026-01-01', 'Synthetic support', 'synthetic-a', context)
    assert insights.load_cached_insight('2026-01-01', 'synthetic-a', context) == 'Synthetic support'
    assert insights.load_cached_insight('2026-01-01', 'synthetic-b', context) is None
    assert insights.load_cached_insight('2026-01-02', 'synthetic-a', context) is None


def test_chunked_body_guard_counts_all_chunks():
    from backend.request_guard import RequestBodyLimit
    app = FastAPI()
    app.add_middleware(RequestBodyLimit, max_bytes=8)
    @app.post('/synthetic')
    async def consume(request: Request):
        await request.body()
        return {'ok': True}
    with TestClient(app) as connection:
        assert connection.post('/synthetic', content=iter([b'12345', b'6789'])).status_code == 413


@pytest.mark.parametrize('kind', ['InsufficientPermissionError', 'CertificateFetchError'])
def test_auth_service_failure_is_redacted_and_retryable(client, monkeypatch, kind):
    monkeypatch.setattr(AUTH, '_ensure_firebase_app', lambda: None)
    cause = RuntimeError('PRIVATE_SYNTHETIC_DETAIL')
    error = (AUTH.firebase_auth.InsufficientPermissionError('PRIVATE_SYNTHETIC_DETAIL', cause, None)
             if kind == 'InsufficientPermissionError' else AUTH.firebase_auth.CertificateFetchError('PRIVATE_SYNTHETIC_DETAIL', cause))
    monkeypatch.setattr(AUTH.firebase_auth, 'verify_id_token', Mock(side_effect=error))
    response = client.get('/monitoring/summary', headers={'Authorization': 'Bearer synthetic'})
    assert response.status_code == 503
    assert 'PRIVATE_SYNTHETIC_DETAIL' not in response.text


def test_decoded_audio_is_bounded_and_never_silently_truncated(monkeypatch):
    audio = importlib.import_module(api.predict_audio_mood.__module__)
    from types import SimpleNamespace
    decoder = Mock(return_value=(range(22050 * (audio.MAX_AUDIO_SECONDS + 1)), 22050))
    monkeypatch.setattr(audio, 'librosa', SimpleNamespace(load=decoder))
    with pytest.raises(ValueError, match='five-minute'):
        audio.load_bounded_audio('synthetic-unread-path')
    decoder.assert_called_once_with('synthetic-unread-path', sr=22050, duration=audio.MAX_AUDIO_SECONDS + 1)


@pytest.mark.parametrize('module_name,salt_function,prefix', [
    ('analytics_ingestion', '_analytics_hash_salt', 'ANALYTICS'),
    ('research_packets', '_research_hash_salt', 'RESEARCH'),
])
def test_production_pseudonyms_fail_closed_without_secret(monkeypatch, module_name, salt_function, prefix):
    module = importlib.import_module(module_name)
    monkeypatch.setattr(module, 'SETTINGS', replace(module.SETTINGS, environment='production'))
    monkeypatch.setenv(prefix + '_UID_HASH_SALT', 'synthetic-but-disallowed-plaintext')
    monkeypatch.setenv(prefix + '_UID_HASH_SALT_SECRET', 'synthetic-inaccessible-secret')
    monkeypatch.setattr(module, 'get_secret', Mock(side_effect=RuntimeError('PRIVATE_SYNTHETIC_DETAIL')))
    with pytest.raises(RuntimeError, match='private .* pseudonymization salt'):
        getattr(module, salt_function)()


def test_global_inference_needs_explicit_consent_even_on_force_reload(owner, monkeypatch):
    monkeypatch.setattr(api, 'load_features_for_date', lambda *args: {'sentiment_today': .1})
    monkeypatch.setattr(api, 'predict_current', lambda *args, **kwargs: {
        'primary_model': 'v1', 'model_version': 'synthetic', 'predicted_delta': .1, 'confidence': .5})
    provider = Mock(return_value='Synthetic supportive reflection')
    monkeypatch.setattr(api, 'generate_insight', provider)
    monkeypatch.setattr(api, 'save_cached_insight', Mock())
    response = owner.post('/predict/tomorrow', json={'date': '2026-01-01', 'force_reload': True})
    assert response.status_code == 200
    provider.assert_not_called()
    response = owner.post('/predict/tomorrow', headers={'X-Navi-Inference-Consent': 'global-v2'},
                          json={'date': '2026-01-01', 'force_reload': True})
    assert response.status_code == 200
    provider.assert_called_once()


def test_optional_analytics_endpoint_requires_consent(owner, monkeypatch):
    sink = Mock(return_value={'enabled': True, 'inserted': 1, 'errors': []})
    monkeypatch.setattr(api.analytics_sink, 'insert_events', sink)
    response = owner.post('/analytics/events', json={'events': [{'name': 'settings_saved'}]})
    assert response.status_code == 403
    sink.assert_not_called()
