"""Counter-only synthetic ledger tests: no cloud access or real records."""
import os
import unittest
from datetime import datetime, timezone
from unittest.mock import MagicMock, patch
from backend.ml import llm_budget as budget


class BudgetTest(unittest.TestCase):
    def setUp(self):
        self.data = {}
        self.client = MagicMock()
        self.ref = self.client.collection.return_value.document.return_value
        self.ref.get.return_value.to_dict.side_effect = lambda: self.data.copy()
        self.client.transaction.return_value.set.side_effect = lambda ref, data: self.data.update(data)
        patches = [patch.dict(os.environ, {'VERTEX_PROJECT_ID': 'synthetic-project',
                                           'LLM_MONTHLY_CALL_LIMIT': '2', 'LLM_DAILY_CALL_LIMIT': '2'}),
                   patch.object(budget.firestore, 'Client', return_value=self.client),
                   patch.object(budget.firestore, 'transactional', side_effect=lambda function: function)]
        for item in patches:
            item.start()
            self.addCleanup(item.stop)

    def test_limits_count_all_reservations_and_block_after_limit(self):
        self.assertTrue(budget.reserve_generation())
        self.assertTrue(budget.reserve_generation())
        self.assertFalse(budget.reserve_generation())
        self.assertEqual(self.data['calls'], 2)
        self.assertEqual(set(self.data), {'calls', 'day', 'day_calls'})

    def test_daily_reset_does_not_reset_monthly_total(self):
        self.data.update(calls=1, day='2000-01-01', day_calls=20)
        self.assertTrue(budget.reserve_generation())
        self.assertEqual(self.data['day_calls'], 1)
        self.assertFalse(budget.reserve_generation())

    def test_daily_limit_does_not_spend_remaining_monthly_slots(self):
        self.data.update(calls=1, day=datetime.now(timezone.utc).strftime('%Y-%m-%d'), day_calls=2)
        self.assertFalse(budget.reserve_generation())
        self.client.transaction.return_value.set.assert_not_called()

    def test_cannot_raise_caps_or_spend_on_corrupt_ledger(self):
        for name, value in [('LLM_MONTHLY_CALL_LIMIT', '201'), ('LLM_DAILY_CALL_LIMIT', '21'),
                            ('LLM_MONTHLY_CALL_LIMIT', '-1'), ('LLM_MONTHLY_CALL_LIMIT', 'bad')]:
            with patch.dict(os.environ, {name: value}):
                with self.assertRaises(ValueError):
                    budget.reserve_generation()
        self.data.update(calls=-1)
        with self.assertRaises(ValueError):
            budget.reserve_generation()
        self.client.transaction.return_value.set.assert_not_called()

    def test_zero_limit_avoids_database_access(self):
        with patch.dict(os.environ, {'LLM_MONTHLY_CALL_LIMIT': '0'}):
            self.assertFalse(budget.reserve_generation())
        budget.firestore.Client.assert_not_called()
