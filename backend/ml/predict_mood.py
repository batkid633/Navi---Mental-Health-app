import json
import joblib
import numpy as np
import pandas as pd
import pathlib
import threading

try:
    from user_data import load_dataset_frame
except ModuleNotFoundError:
    from ..user_data import load_dataset_frame

BASE_DIR = pathlib.Path(__file__).parent
MODELS_DIR = BASE_DIR / "models"
model = None
metadata = None
_model_lock = threading.Lock()


def _load_model():
    global model, metadata
    if model is not None:
        return
    with _model_lock:
        if model is not None:
            return
        try:
            from model_artifacts import ensure_model_assets
        except ModuleNotFoundError:
            from ..model_artifacts import ensure_model_assets
        ensure_model_assets(MODELS_DIR)
        with open(MODELS_DIR / 'metadata.json') as handle:
            approved = json.load(handle)
        active = approved.get('active_model')
        if not isinstance(active, str) or pathlib.Path(active).name != active or active in {'.', '..'}:
            raise RuntimeError('Invalid approved model manifest')
        loaded = joblib.load(MODELS_DIR / active)
        model, metadata = loaded, approved


SCHEMA_PATH = BASE_DIR / "feature_schema.json"


with open(SCHEMA_PATH) as f:
    FEATURES = json.load(f)

TARGET = "Next_day_delta"

def _feature_vector(feature_dict: dict):
    return [feature_dict.get(f, 0.0) or 0.0 for f in FEATURES]

def _user_calibration(user_id: str | None):
    if not user_id:
        return {
            "applied": False,
            "sample_count": 0,
            "mean_residual": 0.0,
            "reason": "no_user",
        }

    df = load_dataset_frame(user_id)
    if TARGET not in df.columns:
        return {
            "applied": False,
            "sample_count": 0,
            "mean_residual": 0.0,
            "reason": "missing_target",
        }

    df = df.dropna(subset=[TARGET])
    if len(df) < 5:
        return {
            "applied": False,
            "sample_count": int(len(df)),
            "mean_residual": 0.0,
            "reason": "not_enough_samples",
        }

    rows = []
    for _, row in df.iterrows():
        rows.append(_feature_vector(row.to_dict()))

    raw_predictions = model.predict(rows)
    residuals = df[TARGET].to_numpy() - raw_predictions
    mean_residual = float(np.clip(np.mean(residuals), -0.3, 0.3))

    return {
        "applied": True,
        "sample_count": int(len(df)),
        "mean_residual": mean_residual,
        "reason": "ok",
    }

def predict_next_day(feature_dict: dict, user_id: str | None = None):
    _load_model()
    x = _feature_vector(feature_dict)
    raw_delta = float(model.predict([x])[0])
    calibration = _user_calibration(user_id)
    delta = raw_delta + calibration["mean_residual"]

    if delta > 0.1:
        label = "Positive"
        color = "green"
    elif delta < -0.1:
        label = "Negative"
        color = "red"
    else:
        label = "Neutral"
        color = "grey"

    return {
        "predicted_delta": float(delta),
        "raw_predicted_delta": raw_delta,
        "confidence": float(min(1.0, abs(delta) * 2)),
        "model_version": metadata["active_model"],
        "calibration": calibration,
    }
