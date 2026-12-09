"""Exercise the normal API and scheduled recovery paths with local artifacts."""
import hashlib
import json
from pathlib import Path

import joblib
import numpy as np
import pytest

from app import predict
from app.config import Settings
from app.explain import compute_attributions
from app.main import create_app
from app.models.probability import TemperatureScaledClassifier
from app.schemas import PredictRequest
from tests.test_api import VALID
from tests.test_compute_risk import CITIES, GENERATED_AT, FakeRepository, _all_present
from tests.test_observability import FakeHeartbeat
from app.jobs import compute_risk, publish_model_deployment


@pytest.fixture
def tiers(tmp_path, monkeypatch):
    stable = predict.ARTIFACTS_DIR / predict.STABLE_FILENAME
    published = tmp_path / predict.STABLE_FILENAME
    published.write_bytes(stable.read_bytes())
    monkeypatch.setattr(predict, "ARTIFACTS_DIR", tmp_path)
    candidate = joblib.load(stable)
    candidate.update(model_version="suitability-test", schema_version=predict.CANDIDATE_SCHEMA,
                     release_accepted=True, low_confidence_threshold=0.55)
    candidate["models"] = {
        disease: TemperatureScaledClassifier(pipe, 1.8)
        for disease, pipe in candidate["models"].items()
    }
    primary = tmp_path / "release_test.joblib"
    joblib.dump(candidate, primary)
    return Settings("stub-0.0.0", "INFO", str(primary)), primary, published, candidate


def test_primary_serves_persisted_calibrated_probabilities(tiers, prediction_client):
    settings, _, _, bundle = tiers
    client = prediction_client(create_app(settings=settings))
    assert client.get("/health").json()["modelVersion"] == bundle["model_version"]
    response = client.post("/predict", json=VALID)
    assert response.status_code == 200
    body = response.json()
    disease = body["disease"].lower()
    features = predict.build_request_features(PredictRequest(**VALID), bundle["feature_names"])
    estimator = bundle["models"][disease]
    probabilities = estimator.predict_proba(features)[0]
    expected = round(float(max(probabilities)), 4)
    assert body["modelVersion"] == bundle["model_version"]
    assert body["riskLevel"] == estimator.predict(features)[0]
    assert body["confidence"] == expected
    assert body["lowConfidence"] == (expected < bundle["low_confidence_threshold"])
    original = estimator.estimator.predict_proba(features)[0].max()
    assert body["confidence"] != round(float(original), 4)

    explanation = compute_attributions(bundle, disease, features, top_n=len(bundle["feature_names"]))
    assert explanation.confidence_rationale.confidence == expected
    assert explanation.predicted_class == body["riskLevel"]
    assert explanation.confidence_rationale.low_confidence == body["lowConfidence"]
    total = explanation.base_value + sum(item.contribution for item in explanation.top_contributors)
    assert total == pytest.approx(max(probabilities), abs=3e-5)


@pytest.mark.parametrize("invalid", ["missing", "corrupt", "unaccepted", "bad_features"])
def test_invalid_primary_loads_stable_artifact(tiers, prediction_client, invalid):
    settings, primary, _, candidate = tiers
    if invalid == "missing":
        primary.unlink()
    elif invalid == "corrupt":
        primary.write_bytes(b"invalid artifact")
    else:
        if invalid == "unaccepted":
            candidate["release_accepted"] = False
        else:
            candidate["feature_names"][0] = "future_observation"
        joblib.dump(candidate, primary)
    client = prediction_client(create_app(settings=settings))
    assert client.get("/health").json()["modelVersion"] == predict.STABLE_VERSION
    assert client.post("/predict", json=VALID).json()["modelVersion"] == predict.STABLE_VERSION


@pytest.mark.parametrize("failure", ["raise", "nan", "negative", "above_one", "sum", "shape"])
def test_primary_inference_failure_retries_the_complete_stable_bundle(
    tiers, prediction_client, monkeypatch, failure,
):
    settings, _, _, candidate = tiers
    original = TemperatureScaledClassifier.predict_proba
    client = prediction_client(create_app(settings=settings))

    def broken(self, features):
        if failure == "raise":
            raise RuntimeError("injected estimator failure")
        return np.asarray({
            "nan": [[np.nan, 0, 1]], "negative": [[-0.1, 0.1, 1]],
            "above_one": [[0, 0, 1.01]], "sum": [[0.3, 0.3, 0.3]],
            "shape": [[0.5, 0.5], [0.5, 0.5]],
        }[failure])

    monkeypatch.setattr(TemperatureScaledClassifier, "predict_proba", broken)
    result = client.post("/predict", json=VALID)
    assert result.status_code == 200
    assert result.json()["modelVersion"] == predict.STABLE_VERSION
    # Health reports startup selection while the prediction identifies its actual version.
    assert client.get("/health").json()["modelVersion"] == candidate["model_version"]
    monkeypatch.setattr(TemperatureScaledClassifier, "predict_proba", original)


def test_exhausted_models_use_explicit_stub_and_invalid_request_never_predicts(
    tiers, prediction_client, monkeypatch,
):
    settings, primary, stable, _ = tiers
    primary.unlink()
    stable.unlink()
    settings = Settings("rf-custom", settings.log_level, settings.model_artifact_path)
    client = prediction_client(create_app(settings=settings))
    assert client.get("/health").json() == {
        "status": "ok", "modelVersion": "stub-rf-custom", "modelLoaded": False,
    }
    assert client.post("/predict", json=VALID).json()["modelVersion"] == "stub-rf-custom"

    def unexpected(*args):
        pytest.fail("Invalid inputs must be rejected before any prediction")

    monkeypatch.setattr(predict.StubRiskModel, "predict", unexpected)
    for field, value in (("aqi", -1), ("temperature", "NaN"), ("rainfall", "Infinity"),
                         ("humidity", "-Infinity"), ("weekOfYear", 54)):
        assert client.post("/predict", json={**VALID, field: value}).status_code == 422


def test_loaded_models_can_both_fail_at_prediction_time(tiers, prediction_client, monkeypatch):
    settings, _, _, candidate = tiers
    client = prediction_client(create_app(settings=settings))

    def broken(*args):
        raise RuntimeError("both loaded trained models failed")

    monkeypatch.setattr(predict.RealRiskModel, "predict", broken)
    assert client.get("/health").json()["modelVersion"] == candidate["model_version"]
    result = client.post("/predict", json=VALID)
    assert result.status_code == 200
    assert result.json()["modelVersion"] == "stub-0.0.0"


def test_scheduled_job_reports_the_actual_fallback_and_avoids_stub_publication(tiers, monkeypatch):
    settings, primary, stable, _ = tiers
    recovery = predict.ModelRecovery(settings)
    assert [tier for tier, _ in recovery.bundles] == ["primary", "fallback"]
    # Fail after startup validation to exercise per-city recovery.
    def broken(self, features):
        raise RuntimeError("injected estimator failure")

    monkeypatch.setattr(TemperatureScaledClassifier, "predict_proba", broken)
    repository = FakeRepository()
    heartbeat = FakeHeartbeat()
    report, outcomes = compute_risk.run_and_report(
        _all_present(), repository, heartbeat=heartbeat, bundle=recovery,
        cities=CITIES[:1], generated_at=GENERATED_AT,
    )
    assert report.status == "ok"
    assert report.model_version == outcomes[0].model_version == predict.STABLE_VERSION
    document = next(iter(repository.docs.values()))
    assert document["modelVersion"] == document["attributions"]["modelVersion"] == predict.STABLE_VERSION
    assert all(entry["modelVersion"] == predict.STABLE_VERSION for entry in document["diseaseEstimates"])

    primary.unlink()
    stable.unlink()
    repository = FakeRepository()
    report, outcomes = compute_risk.run_and_report(
        _all_present(), repository, heartbeat=heartbeat, bundle=predict.ModelRecovery(settings),
        cities=CITIES[:1], generated_at=GENERATED_AT,
    )
    assert report.status == "failed"
    assert report.model_version is None
    assert outcomes[0].status == "error"
    assert not repository.docs


def test_deployment_evidence_verifies_the_configured_artifact(tiers):
    _, primary, _, candidate = tiers
    container = {"env": [{"name": "MODEL_ARTIFACT_PATH", "value": str(primary)}]}
    assert publish_model_deployment.verified_model_version(container) == candidate["model_version"]
    assert publish_model_deployment.verified_model_version({}) == predict.STABLE_VERSION
    primary.unlink()
    with pytest.raises(ValueError, match="unavailable or ineligible"):
        publish_model_deployment.verified_model_version(container)


def test_packaged_accepted_candidate_serves_http_and_batch(prediction_client):
    ml = Path(__file__).resolve().parents[1] / "ml"
    artifact = ml / "artifacts" / "release_1.1.0.joblib"
    evidence = json.loads((ml / "reports" / "reliability_1.1.0_holdout.json").read_text(encoding="utf-8"))
    assert evidence["accepted"]
    with artifact.open("rb") as handle:
        assert hashlib.file_digest(handle, "sha256").hexdigest() == evidence["release_sha256"]
    settings = Settings("stub-0.0.0", "WARNING", str(artifact))
    version = evidence["candidate_version"]
    client = prediction_client(create_app(settings=settings))
    assert client.get("/health").json()["modelVersion"] == version
    assert client.post("/predict", json=VALID).json()["modelVersion"] == version

    repository = FakeRepository()
    outcomes = compute_risk.run(_all_present(), repository, bundle=predict.ModelRecovery(settings),
                                cities=CITIES[:1], generated_at=GENERATED_AT)
    assert outcomes[0].model_version == version
    document = next(iter(repository.docs.values()))
    assert document["modelVersion"] == document["attributions"]["modelVersion"] == version
    assert all(entry["status"] == "available" for entry in document["diseaseEstimates"])


def test_candidate_deployment_paths_are_packaged_and_opt_in():
    root = Path(__file__).resolve().parents[2]
    workflow = (root / ".github" / "workflows" / "compute-risk.yml").read_text(encoding="utf-8")
    assert "MODEL_ARTIFACT_PATH: ${{ vars.COMPUTE_RISK_MODEL_ARTIFACT_PATH }}" in workflow
    dockerignore = (root / "backend" / ".dockerignore").read_text(encoding="utf-8")
    assert "!ml/artifacts/release_*.joblib" in dockerignore


def test_corrupt_stable_bundle_is_unavailable(tiers, prediction_client):
    settings, primary, stable, _ = tiers
    primary.unlink()
    stable.write_bytes(b"corrupt stable bundle")
    client = prediction_client(create_app(settings=settings))
    assert not client.get("/health").json()["modelLoaded"]
    assert client.post("/predict", json=VALID).json()["modelVersion"] == "stub-0.0.0"


def test_scheduled_primary_keeps_calibrated_attributions_and_independent_estimates(tiers, monkeypatch):
    settings, _, _, candidate = tiers
    repository = FakeRepository()
    recovery = predict.ModelRecovery(settings)
    original = TemperatureScaledClassifier.predict_proba
    calls = []

    def count_predictions(self, features):
        calls.append(self)
        return original(self, features)

    monkeypatch.setattr(TemperatureScaledClassifier, "predict_proba", count_predictions)
    outcomes = compute_risk.run(_all_present(), repository, bundle=recovery,
                                cities=CITIES[:1], generated_at=GENERATED_AT)
    assert len(calls) == len(candidate["diseases"])
    assert outcomes[0].model_version == candidate["model_version"]
    body = next(iter(repository.docs.values()))
    independent = next(row for row in body["diseaseEstimates"] if row["disease"] == body["disease"].lower())
    assert independent["status"] == "available"
    assert independent["riskLevel"] == body["riskLevel"]
    assert independent["confidence"] == max(independent["probabilities"].values())
    assert independent["confidence"] == pytest.approx(body["confidence"], abs=0.000051)
    assert independent["lowConfidence"] == body["lowConfidence"]
    assert body["attributions"]["confidenceRationale"]["confidence"] == body["confidence"]
