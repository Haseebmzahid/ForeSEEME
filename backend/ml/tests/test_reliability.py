"""Regression checks for experiment isolation and release safeguards."""
import json

import numpy as np
import pandas as pd
import pytest

from ml.training import persist, reliability


def test_temporal_folds_keep_all_cities_of_a_week_together():
    frame = pd.DataFrame([(2024, week) for week in range(1, 15) for _ in range(1 + week % 3)],
                         columns=["iso_year", "week_of_year"])
    keys = reliability.week_key(frame)
    splitter = reliability.T.build_cv({"cv": {"n_splits": 5}})
    folds = reliability.T.week_splits(frame, splitter)
    assert len(folds) == 5
    for fit, validation in folds:
        assert keys[fit].max() < keys[validation].min()
        assert np.array_equal(validation, np.flatnonzero(np.isin(keys, keys[validation])))


def test_http_profile_masks_only_unavailable_features():
    names = ["temperature", "pm2_5", "pm10", "humidity_lag1", "humidity_roll4",
             "humidity_anom", "week_cos", "aqi_available"]
    frame = pd.DataFrame([[20, 32, 52, 55, 62, 6, 0.5, True]], columns=names)
    profiles = reliability.input_profiles(frame, names)
    assert profiles["historical"].loc[0].notna().all()
    assert profiles["batch"].loc[0].isna().sum() == 1
    assert np.isnan(profiles["batch"].loc[0, "humidity_anom"])
    assert profiles["http"].loc[0].dropna().index.tolist() == ["temperature", "week_cos", "aqi_available"]


def test_temperature_is_selected_from_training_calibration_examples():
    class Estimator:
        classes_ = np.asarray(["Low", "Medium", "High"])

        def predict_proba(self, frame):
            return np.asarray(frame)

    labels = np.asarray(["Low", "Medium", "High"] * 5)
    probabilities = np.tile(np.eye(3) * 0.5 + 1 / 6, (5, 1))
    calibration = {p: pd.DataFrame(probabilities) for p in reliability.PROFILES}
    estimator = Estimator()
    temperature = reliability.choose_temperature(estimator, calibration, labels)
    assert 0 < temperature < 1
    raw = reliability.measure(estimator, calibration, labels, 10)
    scaled = reliability.measure(
        reliability.TemperatureScaledClassifier(estimator, temperature), calibration, labels, 10,
    )
    assert reliability.calibration_improves(raw, scaled)


def test_gate_uses_high_class_recall_and_calibration_even_with_higher_accuracy():
    baseline = dict(accuracy=0.9, f1_macro=0.8, brier_multiclass=0.1, ece_top_class=0.05,
                    per_class={"High": {"recall": 0.9}})
    candidate = {**baseline, "accuracy": 0.99, "brier_multiclass": 0.16,
                 "per_class": {"High": {"recall": 0.6}}}
    result = reliability.compare(candidate, baseline)
    assert not result["high_recall"]["passed"]
    assert not result["brier_multiclass"]["passed"]


def test_existing_release_cannot_be_replaced(tmp_path, monkeypatch):
    monkeypatch.setattr(persist.paths, "ARTIFACTS_DIR", tmp_path)
    model = tmp_path / "model_1.0.0.joblib"
    model.write_bytes(b"original")
    with pytest.raises(FileExistsError):
        persist.promote({"release": {"version": "1.0.0"}})
    with pytest.raises(FileExistsError):
        persist.atomic_joblib({"model_version": "different"}, model)
    assert model.read_bytes() == b"original"


def test_train_cli_never_opens_frozen_test(tmp_path, monkeypatch):
    manifest = {"all_passed": True, "test_sha256": "test", "train_sha256": "train"}
    seen = []
    monkeypatch.setattr(reliability.T, "_split_manifest", lambda: manifest)
    monkeypatch.setattr(reliability.T, "load_train", lambda: "train frame")
    monkeypatch.setattr(reliability, "check_frozen", lambda name, manifest: seen.append(name))
    monkeypatch.setattr(reliability, "train_candidate",
                        lambda frame, stable, cfg: ({"frame": frame}, {"experiment": True}))
    monkeypatch.setattr(reliability.E, "load_test", lambda: pytest.fail("test data opened during training"))
    monkeypatch.setattr("sys.argv", ["reliability", "train", str(tmp_path)])
    reliability.main()
    assert seen == ["train"]
    assert (tmp_path / "locked_candidate.joblib").exists()
    assert json.loads((tmp_path / "temporal_cv.json").read_text())["experiment"]
