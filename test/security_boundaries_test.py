"""No real data, credentials, cloud clients, or provider network calls."""
import copy
import os
os.environ["PYTHON_DOTENV_DISABLED"] = "1"
import unittest
from unittest.mock import patch, Mock
from backend import wearable_store as store
from backend import whoop_api, fitbit_api, user_data


class WearableIsolationTest(unittest.TestCase):
    def setUp(self):
        self.data = {}
        owner = self
        class Document:
            def __init__(self, identity):
                self.identity = identity
            def get(self):
                return self
            def to_dict(self):
                return copy.deepcopy(owner.data.get(self.identity, {}))
            def set(self, values, merge=False):
                owner.data.setdefault(self.identity, {}).update(copy.deepcopy(values))
        self.patch = patch.object(store, '_document', side_effect=lambda p: Document((store.current_user(), p)))
        self.patch.start()
        self.addCleanup(self.patch.stop)

    def test_no_shared_fallback_and_context_does_not_leak(self):
        with store.user_scope('synthetic-a'):
            store.save_tokens('whoop', {'access_token': 'fixture-a'})
        with store.user_scope('synthetic-b'):
            with self.assertRaises(FileNotFoundError):
                store.load_tokens('whoop')
            store.save_tokens('google_health', {'access_token': 'fixture-b'})
        with store.user_scope('synthetic-a'):
            self.assertEqual(store.load_tokens('whoop')['access_token'], 'fixture-a')
            with self.assertRaises(FileNotFoundError):
                store.load_tokens('google_health')
        with self.assertRaises(ValueError):
            store.load_tokens('whoop')

    def test_signed_state_binds_owner_provider_and_expiration(self):
        with store.user_scope('synthetic-a'), patch.object(store.time, 'time', return_value=1000):
            state = store.issue_state('whoop', 'fixture-secret')
        with patch.object(store.time, 'time', return_value=1100):
            self.assertEqual(store.validate_state(state, 'whoop', 'fixture-secret')['uid'], 'synthetic-a')
            for provider, key in [('google_health', 'fixture-secret'), ('whoop', 'other')]:
                with self.assertRaises(ValueError):
                    store.validate_state(state, provider, key)
        with patch.object(store.time, 'time', return_value=1700), self.assertRaises(ValueError):
            store.validate_state(state, 'whoop', 'fixture-secret')

    def test_callback_consumes_state_before_exchange_and_saves_only_owner(self):
        with patch.object(whoop_api, '_client_secret', return_value='fixture-secret'), \
             patch.object(whoop_api, '_client_id', return_value='fixture-id'), \
             patch.object(store.time, 'time', return_value=1000):
            with store.user_scope('synthetic-a'):
                state = whoop_api.generate_whoop_state()
            used = set()
            def consume(provider, data):
                self.assertEqual(store.current_user(), 'synthetic-a')
                if data['nonce'] in used:
                    raise ValueError('Already used')
                used.add(data['nonce'])
            response = Mock(status_code=200)
            response.json.return_value = {'access_token': 'fixture-only', 'refresh_token': 'fixture-refresh'}
            with patch.object(store, 'consume_state', side_effect=consume), \
                 patch.object(whoop_api.requests, 'post', return_value=response) as post:
                whoop_api.handle_whoop_callback('fixture-code', state)
                self.assertIn(('synthetic-a', 'whoop'), self.data)
                with self.assertRaises(ValueError):
                    whoop_api.handle_whoop_callback('fixture-code', state)
                self.assertEqual(post.call_count, 1)

    def test_both_provider_entrypoints_require_explicit_owner(self):
        for function in [whoop_api.get_whoop_status, whoop_api.fetch_daily_metrics,
                         fitbit_api.get_fitbit_status, fitbit_api.sync_google_health_day]:
            with self.assertRaises(ValueError):
                function()


class DeleteFailureTest(unittest.TestCase):
    def test_remote_failure_does_not_delete_local_copy_or_report_success(self):
        collection = Mock()
        collection.limit.return_value.stream.side_effect = RuntimeError('Synthetic remote failure')
        import runtime_store
        with patch.object(runtime_store, 'begin_deletion'), \
             patch.object(runtime_store, 'client', return_value=Mock()), \
             patch.object(user_data, '_feature_collections', return_value=[collection]), \
             patch.object(user_data.shutil, 'rmtree') as remove:
            with self.assertRaises(RuntimeError):
                user_data.delete_user_runtime_data('synthetic-delete-user')
            remove.assert_not_called()

    def test_canonical_features_use_raw_firebase_uid(self):
        client = Mock()
        with patch.object(user_data, '_ensure_firebase_app', return_value=True), \
             patch('firebase_admin.firestore.client', return_value=client):
            user_data._feature_collection('synthetic-user')
            client.collection.return_value.document.assert_called_once_with('synthetic-user')


if __name__ == '__main__':
    unittest.main()
