"""Real FastAPI routing/middleware in a disposable synthetic backend tree."""
import importlib
import asyncio
from dataclasses import replace
from pathlib import Path
from unittest.mock import Mock
import pytest
from fastapi.testclient import TestClient
from fastapi.routing import APIRoute
from backend import app as api

AUTH = importlib.import_module(api.get_current_user.__module__)
DATA = importlib.import_module(api.export_user_runtime_data.__module__)


@pytest.fixture
def client():
    api.app.dependency_overrides.clear()
    with TestClient(api.app) as connection:
        yield connection
    api.app.dependency_overrides.clear()


@pytest.fixture
def owner(client, monkeypatch):
    api.app.dependency_overrides[api.get_current_user] = lambda: AUTH.CurrentUser(uid='synthetic-api-a', claims={})
    from test.support.durable_backend import SyntheticFeatures
    features = SyntheticFeatures()
    client.synthetic_features = features
    monkeypatch.setattr(api, 'persist_user_feature_records', features.save)
    monkeypatch.setattr(api, 'load_dataset_frame', features.frame)
    monkeypatch.setattr(api, 'log_prediction_event', lambda event: None)
    return client


def dependencies(node):
    return {node.call, *(call for child in node.dependencies for call in dependencies(child))}


PROTECTED = [(route.path, method) for route in api.app.routes if isinstance(route, APIRoute)
             and api.get_current_user in dependencies(route.dependant)
             for method in sorted(route.methods)]


@pytest.mark.parametrize('path,method', PROTECTED)
def test_every_authenticated_route_rejects_anonymous_access(client, path, method):
    response = client.request(method, path, json={} if method == 'POST' else None)
    assert response.status_code == 401, (method, path, response.text)


@pytest.mark.parametrize('path', ['/', '/health', '/live', '/ready', '/version'])
def test_public_service_health_and_request_ids(client, path):
    response = client.get(path, headers={'x-request-id': 'synthetic-request'})
    assert response.status_code == 200
    import uuid
    assert str(uuid.UUID(response.headers['x-request-id'])) == response.headers['x-request-id']
    assert response.headers['x-request-id'] != 'synthetic-request'
    assert isinstance(response.json(), dict)


@pytest.mark.parametrize('header', ['Basic synthetic', 'Bearer', 'synthetic'])
def test_malformed_authentication_never_reaches_provider(client, header, monkeypatch):
    verifier = Mock(side_effect=AssertionError('Provider must not be called'))
    monkeypatch.setattr(AUTH.firebase_auth, 'verify_id_token', verifier)
    response = client.post('/sentiment', json={'text': 'Synthetic happy'}, headers={'Authorization': header})
    assert response.status_code == 401
    verifier.assert_not_called()


def test_invalid_token_errors_are_redacted(client, monkeypatch):
    monkeypatch.setattr(AUTH, '_ensure_firebase_app', lambda: None)
    monkeypatch.setattr(AUTH.firebase_auth, 'verify_id_token', Mock(side_effect=ValueError('PRIVATE_FIXTURE_DETAIL')))
    response = client.get('/data/export', headers={'Authorization': 'Bearer synthetic-invalid'})
    assert response.status_code == 401
    assert 'PRIVATE_FIXTURE_DETAIL' not in response.text


@pytest.mark.parametrize('path,method,payload', [
    ('/config-check', 'GET', None), ('/monitoring/summary', 'GET', None),
    ('/audio/train', 'POST', {}), ('/whoop/retrain', 'POST', {}),
    ('/model/trajectory-v2/train', 'POST', {}),
])
def test_ordinary_user_cannot_invoke_admin_routes(owner, path, method, payload):
    assert owner.request(method, path, json=payload).status_code == 403


def test_admin_claim_is_accepted_without_disabling_auth(client, monkeypatch):
    monkeypatch.setattr(AUTH, '_ensure_firebase_app', lambda: None)
    monkeypatch.setattr(AUTH.firebase_auth, 'verify_id_token', lambda _, **kwargs: {'uid': 'synthetic-admin', 'admin': True})
    import runtime_store
    monkeypatch.setattr(runtime_store, 'authorize_request', lambda *args, **kwargs: True)
    response = client.get('/monitoring/summary', headers={'Authorization': 'Bearer synthetic-admin'})
    assert response.status_code == 200
    assert 'requests_total' in response.json()


@pytest.mark.parametrize('text,label', [('Synthetic happy wonderful day', 'positive'),
                                       ('Synthetic terrible miserable day', 'negative'), ('table', 'neutral')])
def test_real_sentiment_engine_has_bounded_output(owner, text, label):
    response = owner.post('/sentiment', json={'text': text})
    assert response.status_code == 200
    assert response.json()['label'] == label
    assert -1 <= response.json()['compound'] <= 1


@pytest.mark.parametrize('text', ['', 'x' * 20001])
def test_journal_request_bounds(owner, text):
    assert owner.post('/sentiment', json={'text': text}).status_code == 422


def test_cors_accepts_only_configured_origin(client):
    headers = {'access-control-request-method': 'POST', 'origin': 'https://app.example.invalid'}
    good = client.options('/sentiment', headers=headers)
    assert good.status_code == 200
    assert good.headers['access-control-allow-origin'] == headers['origin']
    headers['origin'] = 'https://untrusted.example.invalid'
    bad = client.options('/sentiment', headers=headers)
    assert bad.status_code == 400
    assert 'access-control-allow-origin' not in bad.headers


def test_rate_limit_returns_429_without_breaking_health_checks(client, monkeypatch):
    monkeypatch.setattr(api, 'SETTINGS', replace(api.SETTINGS, preauth_rate_limit_per_minute=1))
    assert client.get('/version').status_code == 200
    assert client.get('/version').status_code == 429
    assert client.get('/health').status_code == 200


def test_request_timeout_returns_gateway_timeout(client, monkeypatch):
    monkeypatch.setattr(api, 'SETTINGS', replace(api.SETTINGS, request_timeout_seconds=0.01))
    async def slow():
        await asyncio.sleep(0.1)
        return {'synthetic': True}
    api.app.add_api_route('/_synthetic/timeout', slow, methods=['GET'])
    route = api.app.routes[-1]
    try:
        response = client.get('/_synthetic/timeout')
        assert response.status_code == 504
        assert response.json()['detail'] == 'Request timed out'
    finally:
        api.app.router.routes.remove(route)


@pytest.mark.parametrize('path,payload', [
    ('/predict/tomorrow', {'date': '2026-02-01', 'model': 'v1'}),
    ('/predict/trajectory', {'date': '2026-02-01'}),
    ('/predict/trajectory-v2', {'date': '2026-02-01'}),
])
def test_forecast_routes_keep_owner_and_shared_service_contract(owner, monkeypatch, path, payload):
    monkeypatch.setattr(api, 'load_features_for_date', lambda day, uid: {'sentiment_today': .2})
    predict = Mock(return_value={'predicted_delta': .1, 'confidence': .2, 'model_version': 'synthetic',
                                 'primary_model': 'v2', 'insight': 'Synthetic insight', 'trajectory': []})
    monkeypatch.setattr(api, 'predict_current', predict)
    response = owner.post(path, json=payload)
    assert response.status_code == 200, response.text
    assert response.json()['model_version'] == 'synthetic'
    assert predict.call_args.args[1] == 'synthetic-api-a'


def test_unavailable_forecast_is_not_replaced_with_neutral(owner, monkeypatch):
    monkeypatch.setattr(api, 'load_features_for_date', lambda *args: {})
    monkeypatch.setattr(api, 'predict_current', Mock(side_effect=RuntimeError('synthetic model unavailable')))
    response = owner.post('/predict/tomorrow', json={'date': '2026-02-01'})
    assert response.status_code == 503
    assert 'predicted_delta' not in response.json()


def test_generated_model_fixture_exercises_real_legacy_inference():
    from backend.ml.predict_mood import predict_next_day
    result = predict_next_day({})
    assert result['model_version'] == 'synthetic-model.pkl'
    assert result['predicted_delta'] == .1
    assert result['calibration']['applied'] is False


@pytest.mark.parametrize('module,prefix', [('whoop_api', 'whoop'), ('fitbit_api', 'fitbit')])
def test_wearable_status_and_connect_use_authenticated_uid(owner, monkeypatch, module, prefix):
    provider = getattr(api, module)
    status = Mock(return_value={'connected': False, 'configured': True})
    connect = Mock(return_value='https://provider.example.invalid/authorize')
    monkeypatch.setattr(provider, f'get_{prefix}_status', status)
    monkeypatch.setattr(provider, f'generate_{prefix}_auth_url', connect)
    assert owner.get(f'/{prefix}/status').json()['connected'] is False
    assert owner.get(f'/{prefix}/connect').json()['auth_url'].startswith('https://provider.example.invalid/')
    assert status.call_args.kwargs == {'user_id': 'synthetic-api-a'}
    assert connect.call_args.kwargs == {'user_id': 'synthetic-api-a'}


@pytest.mark.parametrize('provider', ['whoop', 'fitbit'])
def test_oauth_callback_errors_never_echo_codes_or_details(client, monkeypatch, provider):
    monkeypatch.setattr(getattr(api, f'{provider}_api'), f'handle_{provider}_callback',
                        Mock(side_effect=RuntimeError('PRIVATE_FIXTURE_DETAIL')))
    response = client.get(f'/{provider}/callback', params={'code': 'SYNTHETIC_CODE', 'state': 'synthetic'})
    assert response.status_code == 500
    assert 'SYNTHETIC_CODE' not in response.text
    assert 'PRIVATE_FIXTURE_DETAIL' not in response.text


def test_daily_feature_write_is_account_scoped_and_deduplicated(owner):
    payload = {'records': [{'date': '2026-02-01', 'sentiment_today': 0.2}]}
    first = owner.post('/ml/daily-features', json=payload)
    assert first.status_code == 200
    assert first.json()['durable_saved'] == 1
    assert len(owner.synthetic_features.records('synthetic-api-a')) == 1
    assert 'dataset_path' not in first.json()
    assert owner.post('/ml/daily-features', json=payload).json()['saved'] == 1
    api.app.dependency_overrides[api.get_current_user] = lambda: AUTH.CurrentUser(uid='synthetic-api-b', claims={})
    other = owner.post('/ml/daily-features', json=payload)
    assert other.status_code == 200
    assert len(owner.synthetic_features.records('synthetic-api-b')) == 1
    assert len(owner.synthetic_features.records('synthetic-api-a')) == 1


@pytest.mark.parametrize('date', ['not-a-date', '../private', '2026-99-99'])
def test_invalid_feature_dates_are_rejected(owner, date):
    response = owner.post('/ml/daily-features', json={'records': [{'date': date}]})
    assert response.status_code == 422


def test_deletion_failure_cannot_report_success(owner, monkeypatch):
    monkeypatch.setattr(api, 'delete_user_runtime_data', Mock(side_effect=RuntimeError('PRIVATE_FIXTURE_DETAIL')))
    response = owner.delete('/data/delete')
    assert response.status_code == 503
    assert 'PRIVATE_FIXTURE_DETAIL' not in response.text


@pytest.mark.parametrize('mode', ['emotional_venting', 'deeper_analysis'])
def test_audio_flow_uses_owner_and_removes_temporary_file(owner, monkeypatch, mode):
    paths = []
    def mood(path, uid):
        assert uid == 'synthetic-api-a'
        assert Path(path).read_bytes() == b'synthetic-wave'
        paths.append(Path(path))
        return {'predicted_mood': 'neutral', 'model_status': 'synthetic'}
    monkeypatch.setattr(api, 'predict_audio_mood', mood)
    monkeypatch.setattr(api, 'analyze_audio_comprehensive', lambda _: {'rms_energy': 0.1})
    monkeypatch.setattr(api, 'generate_emotional_intervention', lambda _: {'message': 'synthetic'})
    monkeypatch.setattr(api, 'analyze_mfcc_deep', lambda _: {'synthetic': True})
    response = owner.post('/audio/analyze', data={'mode': mode},
                          files={'file': ('../../synthetic.wav', b'synthetic-wave', 'audio/wav')})
    assert response.status_code == 200
    assert response.json()['filename'] == 'synthetic.wav'
    assert response.json()['mood_analysis']['model_status'] == 'synthetic'
    assert paths and all(not path.exists() for path in paths)


@pytest.mark.parametrize('mode,content_type,expected', [
    ('unknown', 'audio/wav', 400), ('emotional_venting', 'text/html', 415),
])
def test_audio_rejects_unsupported_inputs(owner, mode, content_type, expected):
    response = owner.post('/audio/analyze', data={'mode': mode}, files={'file': ('synthetic', b'x', content_type)})
    assert response.status_code == expected


def test_audio_size_limit_is_enforced_without_large_fixture(owner, monkeypatch):
    monkeypatch.setattr(api, 'MAX_AUDIO_UPLOAD_BYTES', 4)
    response = owner.post('/audio/analyze', files={'file': ('synthetic.wav', b'12345', 'audio/wav')})
    assert response.status_code == 413


def test_audio_failure_also_cleans_temp_and_redacts_details(owner, monkeypatch):
    paths = []
    def fail(path, _):
        paths.append(Path(path))
        raise RuntimeError('PRIVATE_FIXTURE_DETAIL')
    monkeypatch.setattr(api, 'predict_audio_mood', fail)
    response = owner.post('/audio/analyze', files={'file': ('synthetic.wav', b'x', 'audio/wav')})
    assert response.status_code == 500
    assert 'PRIVATE_FIXTURE_DETAIL' not in response.text
    assert paths and all(not path.exists() for path in paths)
