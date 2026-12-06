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
