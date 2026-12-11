"""Synthetic in-memory durable-store boundary for non-emulator API tests."""
from backend.research_schema import model_dataset_frame
from backend.user_data import _json_safe


class SyntheticFeatures:
    def __init__(self):
        self.rows = {}

    def save(self, uid, rows):
        account = self.rows.setdefault(uid, {})
        for row in rows:
            account[str(row['date'])] = _json_safe(row)
        return len(rows)

    def records(self, uid):
        return list(self.rows.get(uid, {}).values())

    def frame(self, uid):
        import pandas as pd
        rows = self.records(uid)
        return model_dataset_frame(rows) if rows else pd.DataFrame()
