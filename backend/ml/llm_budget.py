"""Shared, fail-closed generation allowance; contains counts only, no user data.

Reservations are never refunded, including provider failures. This bounds attempts,
not the GCP invoice: prices, other services, reads, tax and currency are separate.
"""
import os
from contextlib import closing
from datetime import datetime, timezone

from google.cloud import firestore

MAX_MONTHLY_CALLS = 200
MAX_DAILY_CALLS = 20


def _limit(name, maximum):
    value = int(os.getenv(name, str(maximum)))
    if value < 0 or value > maximum:
        raise ValueError('LLM allowance may only be reduced')
    return value


def reserve_generation():
    project = os.environ['VERTEX_PROJECT_ID'].strip()
    month_limit = _limit('LLM_MONTHLY_CALL_LIMIT', MAX_MONTHLY_CALLS)
    day_limit = _limit('LLM_DAILY_CALL_LIMIT', MAX_DAILY_CALLS)
    if not month_limit or not day_limit:
        return False
    now = datetime.now(timezone.utc)
    month, day = now.strftime('%Y-%m'), now.strftime('%Y-%m-%d')
    # One project-wide ledger shared by every process/revision/region/model. Do not
    # change the namespace on redeploy: doing so would reset the allowance.
    with closing(firestore.Client(project=project)) as client:
        ref = client.collection('_navi_llm_budget').document(month)

        @firestore.transactional
        def reserve(transaction):
            data = ref.get(transaction=transaction).to_dict() or {}
            total = data.get('calls', 0)
            today = data.get('day_calls', 0) if data.get('day') == day else 0
            if type(total) is not int or type(today) is not int or min(total, today) < 0:
                raise ValueError('Invalid allowance ledger')
            if total >= month_limit or today >= day_limit:
                return False
            transaction.set(ref, {'calls': total + 1, 'day': day, 'day_calls': today + 1})
            return True

        return reserve(client.transaction(max_attempts=3))
