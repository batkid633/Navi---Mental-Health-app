"""Server token-store integration, restricted to the local demo Firestore emulator."""
import os
os.environ["PYTHON_DOTENV_DISABLED"] = "1"
from concurrent.futures import ThreadPoolExecutor
import unittest
from unittest.mock import patch
import firebase_admin
from google.auth.credentials import AnonymousCredentials
from google.cloud import firestore
from backend import wearable_store as store


@unittest.skipUnless(os.getenv('FIRESTORE_EMULATOR_HOST') == '127.0.0.1:8086',
                     'Requires the isolated local demo emulator')
class ServerStoreEmulatorTest(unittest.TestCase):
    def setUp(self):
        self.client = firestore.Client(project='demo-navi-security', credentials=AnonymousCredentials())
        if not firebase_admin._apps:
            firebase_admin.initialize_app(options={'projectId': 'demo-navi-security'})
        self.mock_client = patch('firebase_admin.firestore.client', return_value=self.client)
        self.mock_client.start()

    def tearDown(self):
        for uid in ['synthetic-store-a', 'synthetic-store-b']:
            with store.user_scope(uid):
                for provider in ['whoop', 'google_health']:
                    store._document(provider).delete()
        self.mock_client.stop()
        self.client.close()

    def state(self):
        with store.user_scope('synthetic-store-a'):
            return store.validate_state(store.issue_state('whoop', 'synthetic-secret'), 'whoop', 'synthetic-secret')

    def test_actual_server_store_separates_owners_and_providers(self):
        with store.user_scope('synthetic-store-a'):
            store.save_tokens('whoop', {'access_token': 'synthetic-a'})
        with store.user_scope('synthetic-store-b'):
            with self.assertRaises(FileNotFoundError):
                store.load_tokens('whoop')
        with store.user_scope('synthetic-store-a'):
            with self.assertRaises(FileNotFoundError):
                store.load_tokens('google_health')
            self.assertEqual(store.load_tokens('whoop')['access_token'], 'synthetic-a')

    def test_state_consumption_is_single_use(self):
        data = self.state()
        with store.user_scope('synthetic-store-a'):
            store.consume_state('whoop', data)
            with self.assertRaises(ValueError):
                store.consume_state('whoop', data)

    def test_concurrent_callbacks_consume_state_exactly_once(self):
        data = self.state()
        def consume(_):
            with store.user_scope('synthetic-store-a'):
                try:
                    store.consume_state('whoop', data)
                    return True
                except ValueError as error:
                    if str(error) != 'OAuth state was replaced or already used':
                        raise
                    return False
        with ThreadPoolExecutor(max_workers=4) as executor:
            results = list(executor.map(consume, range(4)))
        self.assertEqual(results.count(True), 1)

    def test_llm_allowance_is_shared_and_cannot_overspend_concurrently(self):
        from backend.ml import llm_budget
        from datetime import datetime, timezone
        ref = self.client.collection('_navi_llm_budget').document(datetime.now(timezone.utc).strftime('%Y-%m'))
        ref.delete()
        # Borrow the open emulator client without closing it per reservation.
        from contextlib import nullcontext
        try:
            with patch.object(llm_budget.firestore, 'Client', return_value=self.client), patch.object(llm_budget, 'closing', side_effect=nullcontext), patch.dict(os.environ, {
                'VERTEX_PROJECT_ID': 'demo-navi-security', 'LLM_MONTHLY_CALL_LIMIT': '5', 'LLM_DAILY_CALL_LIMIT': '5'
            }):
                # Establish the ledger without contention; concurrent attempts
                # may all fail closed when the emulator aborts transactions.
                self.assertTrue(llm_budget.reserve_generation())
                def attempt(_):
                    from google.api_core.exceptions import Aborted
                    try:
                        return llm_budget.reserve_generation()
                    except (Aborted, ValueError):
                        return False  # The caller also falls back on transaction failure.
                with ThreadPoolExecutor(max_workers=4) as executor:
                    results = list(executor.map(attempt, range(12)))
                used = ref.get().to_dict()['calls']
                self.assertEqual(used, 1 + sum(results))
                self.assertGreater(used, 0)
                self.assertLessEqual(used, 5)
                while used < 5:
                    self.assertTrue(llm_budget.reserve_generation())
                    used += 1
                self.assertFalse(llm_budget.reserve_generation())
        finally:
            ref.delete()


@unittest.skipUnless(os.getenv('FIRESTORE_EMULATOR_HOST') == '127.0.0.1:8086',
                     'Requires the isolated local demo emulator')
class DurableRuntimeEmulatorTest(unittest.TestCase):
    def setUp(self):
        import tempfile
        from pathlib import Path
        from backend import runtime_store, user_data
        self.runtime, self.data = runtime_store, user_data
        self.client = firestore.Client(project='demo-navi-security', credentials=AnonymousCredentials())
        if not firebase_admin._apps:
            firebase_admin.initialize_app(options={'projectId': 'demo-navi-security'})
        self.directory = tempfile.TemporaryDirectory(prefix='navi_runtime_emulator_')
        self.patches = [patch.object(runtime_store, 'client', return_value=self.client),
                        patch('firebase_admin.firestore.client', return_value=self.client),
                        patch.object(user_data, 'USER_DATA_DIR', Path(self.directory.name))]
        for item in self.patches:
            item.start()
        self.uid = 'synthetic-durable-a'
        self.other = 'synthetic-durable-b'

    def tearDown(self):
        import hashlib
        for uid in [self.uid, self.other]:
            root = self.client.collection('users').document(uid)
            for collection in root.collections():
                for doc in collection.stream():
                    doc.reference.delete()
            root.delete()
            self.runtime.account_state(self.client, uid).delete()
            self.client.collection('_backend_request_limits').document(hashlib.sha256(uid.encode()).hexdigest()).delete()
        for item in reversed(self.patches):
            item.stop()
        self.directory.cleanup()
        self.client.close()

    def test_feature_reads_are_durable_scoped_and_fresh(self):
        self.data.persist_user_feature_records(self.uid, [{'date': '2026-01-01', 'sentiment_today': .2}])
        self.data.persist_user_feature_records(self.other, [{'date': '2026-01-01', 'sentiment_today': .9}])
        self.assertAlmostEqual(self.data.load_dataset_frame(self.uid).iloc[0]['sentiment_today'], .2)
        self.data.persist_user_feature_records(self.uid, [{'date': '2026-01-01', 'sentiment_today': .4}])
        self.assertAlmostEqual(self.data.load_dataset_frame(self.uid).iloc[0]['sentiment_today'], .4)
        self.assertAlmostEqual(self.data.load_dataset_frame(self.other).iloc[0]['sentiment_today'], .9)
        self.assertFalse(self.data.user_dataset_path(self.uid).exists())

    def test_deletion_marker_prevents_stale_reads_and_recreation(self):
        self.data.persist_user_feature_records(self.uid, [{'date': '2026-01-01', 'sentiment_today': .2}])
        self.runtime.begin_deletion(self.uid)
        with self.assertRaises(self.runtime.AccountDeleting):
            self.data.load_dataset_frame(self.uid)
        with self.assertRaises(self.runtime.AccountDeleting):
            self.data.persist_user_feature_records(self.uid, [{'date': '2026-01-02', 'sentiment_today': .9}])
        result = self.data.delete_user_runtime_data(self.uid)
        self.assertEqual(result['status'], 'deleting')
        self.assertEqual(list(self.runtime.user_collection(self.client, self.uid, 'backend_ml_features').stream()), [])

    def test_counter_is_shared_and_honors_deletion_state(self):
        from datetime import datetime, timezone
        import hashlib
        fixed = datetime(2026, 1, 1, tzinfo=timezone.utc)
        with patch.object(self.runtime, 'datetime') as clock:
            clock.now.return_value = fixed
            def attempt(_):
                from google.api_core.exceptions import Aborted
                try:
                    return self.runtime.authorize_request(self.uid, 2)
                except (ValueError, Aborted):
                    return False
            with ThreadPoolExecutor(max_workers=4) as executor:
                accepted = list(executor.map(attempt, range(8)))
        ref = self.client.collection('_backend_request_limits').document(hashlib.sha256(self.uid.encode()).hexdigest())
        self.assertEqual(sum(accepted), ref.get().to_dict()['count'])
        self.assertLessEqual(sum(accepted), 2)
        self.assertGreater(sum(accepted), 0)
        self.runtime.begin_deletion(self.uid)
        with self.assertRaises(self.runtime.AccountDeleting):
            self.runtime.authorize_request(self.uid, 120)
        self.assertTrue(self.runtime.authorize_request(self.uid, 120, allow_deleting=True))

    def test_durable_cache_and_history_are_removed_and_cannot_be_recreated(self):
        self.runtime.save_event(self.uid, {'user_id': self.uid, 'insight': 'Synthetic support'})
        self.runtime.write_records(self.uid, 'backend_insight_cache', [('synthetic-key', {'insight': 'Synthetic'})])
        self.assertEqual(self.runtime.cached_insight(self.uid, 'synthetic-key'), 'Synthetic')
        self.assertIsNone(self.runtime.cached_insight(self.other, 'synthetic-key'))
        self.data.delete_user_runtime_data(self.uid)
        for name in ['backend_insight_cache', 'backend_prediction_events']:
            self.assertFalse(list(self.runtime.user_collection(self.client, self.uid, name).stream()))
        with self.assertRaises(self.runtime.AccountDeleting):
            self.runtime.save_event(self.uid, {'insight': 'Must not be stored'})
