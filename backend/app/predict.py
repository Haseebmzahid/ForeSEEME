"""Serve an accepted environmental-suitability bundle with recovery.

A request returns the dominant risk by severity, with ties resolved by the
winning class probability. HTTP and scheduled inference share the probability
contract. The startup health response describes the loaded tier and each
prediction records its actual model version.
"""

from __future__ import annotations

import hashlib
import logging
from collections.abc import Callable, Iterator
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import joblib
import numpy as np
from sklearn.ensemble import ExtraTreesClassifier, RandomForestClassifier
from sklearn.pipeline import Pipeline
from sklearn.utils.validation import check_is_fitted

from app.feature_builder import build_request_features, request_to_base
from app.models.probability import RISK_CLASSES, TemperatureScaledClassifier, predict_probabilities
from app.models.risk_model import RiskModel, StubRiskModel
from app.schemas import PredictRequest, RiskEstimateResponse
from ml.pipelines import paths as ml_paths

logger = logging.getLogger("foreseeme.risk.predict")

#: ``backend/ml/artifacts``. Sprint M6.2: reuses the single, env-overridable
#: definition in ``ml.pipelines.paths`` (``FORESEEME_ML_ARTIFACTS_DIR``) instead
#: of an independently hardcoded path — previously this module silently ignored
#: that override while every other artifact-writing/reading module honoured it.
ARTIFACTS_DIR = ml_paths.ARTIFACTS_DIR

#: Fallback reliability threshold (RISK_SCHEMA.md: confidence below this flags
#: ``lowConfidence``), used ONLY when a loaded artifact predates Sprint M6.1's
#: ``bundle["low_confidence_threshold"]`` field. Every artifact trained after
#: M6.1 carries its own value (sourced from ``config/model.yaml``); this is not
#: a second source of truth, it is what a pre-M6.1 artifact was actually
#: evaluated/served against, preserved for backward compatibility.
DEFAULT_LOW_CONFIDENCE_THRESHOLD = 0.55

_SEVERITY = {"Low": 0, "Medium": 1, "High": 2}

#: Human-readable disease names for the contract ``disease`` field.
_DISPLAY = {"dengue": "Dengue", "smog": "Smog", "influenza": "Influenza"}


STABLE_FILENAME = "model_1.0.0.joblib"
STABLE_VERSION = "rf-1.0.0"
STABLE_SHA256 = "28bd55f49f5d490d8da7423e7fd8eb2214c0affd619d0dc35885038efc127e49"
CANDIDATE_SCHEMA = 3


def display_disease(disease_key: str) -> str:
    """Human-readable disease name for the contract ``disease`` field."""
    return _DISPLAY.get(disease_key, disease_key.title())


def resolve_low_confidence_threshold(bundle: dict[str, Any]) -> float:
    """The ``lowConfidence`` reliability threshold for a loaded bundle.

    Single source of truth (Sprint M6.1): reads ``bundle["low_confidence_threshold"]``
    — the value trained into the artifact from ``config/model.yaml`` — falling back
    to :data:`DEFAULT_LOW_CONFIDENCE_THRESHOLD` only for an artifact promoted before
    this field existed. Every inference component (:class:`RealRiskModel`,
    :mod:`app.explain`, :mod:`app.jobs.compute_risk`) calls this instead of keeping
    its own copy of the threshold.
    """
    return float(bundle.get("low_confidence_threshold", DEFAULT_LOW_CONFIDENCE_THRESHOLD))


def resolve_artifact_path(explicit: str | None = None) -> Path | None:
    """Resolve the model artifact: an explicit override, else the latest promoted one.

    Sprint M6.2: "latest" is semver-aware (``model_10.0.0.joblib`` correctly
    outranks ``model_2.0.0.joblib``), delegated to the single shared
    :func:`ml.pipelines.paths.latest_model_artifact` rather than a locally
    sorted filename glob — the prior implementation sorted filenames as plain
    strings, which is not semver-safe past a two-digit version component.
    """
    if explicit:
        return Path(explicit)
    return ml_paths.latest_model_artifact(ARTIFACTS_DIR)


def load_bundle(path: Path) -> dict[str, Any]:
    """Load the promoted bundle (a plain dict — no custom class needed)."""
    return joblib.load(path)


# Compare each disease's top-probability class by severity first, then by the winning class probability.
def classify_dominant(
    bundle: dict[str, Any], features: Any, *,
    outputs: dict[str, tuple[list[str], np.ndarray]] | None = None,
) -> tuple[str, str, float]:
    """Return the dominant ``(disease_key, risk_level, confidence)`` for one feature row.

    Runs every disease Pipeline on the single-row ``features`` frame and selects the
    most severe risk level, breaking ties by confidence. Shared by the ``/predict``
    endpoint (via :class:`RealRiskModel`) and the batch job
    (:mod:`app.jobs.compute_risk`) so the selection logic has one definition.

    This is the one authoritative production classification path (Sprint M6.4).
    ``ml.training.train.predict_risk`` looks similar but is a distinct,
    non-serving artifact-testing utility (per-disease, bulk, no dominant-disease
    selection) — see its docstring for the full distinction.
    """
    best: tuple[tuple[int, float], str, str, float] | None = None
    for disease in bundle["diseases"]:
        classes, proba = (outputs[disease] if outputs is not None
                          else predict_probabilities(bundle["models"][disease], features))
        idx = int(np.argmax(proba))
        level = str(classes[idx])
        confidence = float(proba[idx])
        rank = (_SEVERITY[level], confidence)
        if best is None or rank > best[0]:
            best = (rank, disease, level, confidence)
    assert best is not None  # diseases is non-empty by construction
    return best[1], best[2], best[3]


class RealRiskModel(RiskModel):
    """Serve trained per-disease estimators behind the frozen contract."""

    def __init__(self, bundle: dict[str, Any]) -> None:
        self._bundle = bundle
        self._version: str = bundle["model_version"]
        self._feature_names: list[str] = bundle["feature_names"]
        self._low_confidence_threshold = resolve_low_confidence_threshold(bundle)

    @property
    def model_version(self) -> str:
        return self._version

    def predict(self, request: PredictRequest) -> RiskEstimateResponse:
        """Classify the dominant environmental risk for one city/week request.

        Deliberately does not compute attributions (:mod:`app.explain`): the
        frozen :class:`~app.schemas.RiskEstimateResponse` contract has no field
        for them (Sprint M6.4 clarification — not an oversight). Attributions
        are added additively only to the batch job's Firestore document
        (:func:`app.jobs.compute_risk.estimate_for_city_full`), which owns a
        separate, richer response type for exactly that reason.
        """
        features = build_request_features(request, self._feature_names)
        disease, risk_level, confidence = classify_dominant(self._bundle, features)
        confidence = round(confidence, 4)

        return RiskEstimateResponse(
            city=request.city,
            risk_level=risk_level,
            disease=display_disease(disease),
            confidence=confidence,
            temperature=request.temperature,
            humidity=request.humidity,
            aqi=request.aqi,
            generated_at=datetime.now(timezone.utc),
            model_version=self._version,
            low_confidence=confidence < self._low_confidence_threshold,
        )


def validate_bundle(bundle: dict[str, Any], *, candidate: bool = False) -> None:
    """Check metadata, fitted input/output contracts, and a live serving probe."""
    if not isinstance(bundle, dict):
        raise ValueError("Expected a model bundle")
    version = bundle.get("model_version")
    names = bundle.get("feature_names")
    diseases = bundle.get("diseases")
    models = bundle.get("models")
    if (not isinstance(version, str) or not version.strip() or version.startswith("stub")
            or not isinstance(names, (list, tuple)) or not names
            or any(not isinstance(name, str) or not name for name in names)
            or len(set(names)) != len(names)
            or not isinstance(diseases, (list, tuple)) or len(diseases) != len(_DISPLAY)
            or set(diseases) != set(_DISPLAY) or not isinstance(models, dict)
            or set(models) != set(diseases)
            or len(bundle.get("classes", ())) != len(RISK_CLASSES)
            or set(bundle.get("classes", ())) != RISK_CLASSES
            or not 0 <= resolve_low_confidence_threshold(bundle) <= 1):
        raise ValueError("Invalid model bundle metadata")
    if candidate and (bundle.get("schema_version") != CANDIDATE_SCHEMA
                      or bundle.get("release_accepted") is not True
                      or version == STABLE_VERSION or "low_confidence_threshold" not in bundle):
        raise ValueError("Candidate requires a distinct version and release acceptance")

    request = PredictRequest(
        city="Lahore", temperature=25, humidity=60, rainfall=5, aqi=100, week_of_year=26,
    )
    if candidate:
        from app.feature_builder import _city_vocab, _feature_config
        from ml.pipelines.features import engineer_features

        produced, _ = engineer_features(request_to_base(request), _feature_config(), list(_city_vocab()))
        if any(name not in produced.columns or name in {"city", "iso_year", "week_of_year"}
               for name in names):
            raise ValueError("Candidate references unsupported serving features")
    probe = build_request_features(request, list(names))
    for disease in diseases:
        estimator = models[disease]
        pipeline = estimator.estimator if isinstance(estimator, TemperatureScaledClassifier) else estimator
        check_is_fitted(pipeline)
        forest_types = (RandomForestClassifier, ExtraTreesClassifier) if candidate else (RandomForestClassifier,)
        if (not isinstance(pipeline, Pipeline)
                or not isinstance(pipeline.named_steps.get("rf"), forest_types)
                or list(getattr(pipeline, "feature_names_in_", ())) != list(names)):
            raise ValueError(f"Incompatible serving pipeline for {disease}")
        predict_probabilities(estimator, probe)
        if candidate:
            from app.explain import compute_attributions

            compute_attributions(bundle, disease, probe)


class ModelRecovery:
    """Use a complete per-request tier and record the version that produced it."""

    def __init__(self, settings: Any) -> None:
        self.stub = StubRiskModel(settings.model_version)
        self.bundles: list[tuple[str, dict[str, Any]]] = []
        stable = ARTIFACTS_DIR / STABLE_FILENAME
        primary = settings.model_artifact_path
        if primary and Path(primary).resolve() != stable.resolve():
            self._load("primary", Path(primary))
        self._load("fallback", stable)

    def _load(self, tier: str, path: Path) -> None:
        try:
            if tier == "fallback":
                with path.open("rb") as handle:
                    digest = hashlib.file_digest(handle, "sha256").hexdigest()
                    if digest != STABLE_SHA256:
                        raise ValueError("Stable model checksum mismatch")
                    handle.seek(0)
                    bundle = joblib.load(handle)
            else:
                bundle = load_bundle(path)
            validate_bundle(bundle, candidate=tier == "primary")
            if tier == "fallback" and bundle["model_version"] != STABLE_VERSION:
                raise ValueError("Unexpected stable model version")
        except Exception:
            logger.warning("risk_model_load_failed", exc_info=True,
                           extra={"modelTier": tier, "path": str(path)})
            return
        self.bundles.append((tier, bundle))

    def attempts(self, operation: Callable[[dict[str, Any]], Any]) -> Iterator[tuple[str, Any]]:
        for tier, bundle in self.bundles:
            try:
                result = operation(bundle)
            except Exception:
                logger.warning("risk_model_inference_failed", exc_info=True, extra={
                    "modelTier": tier, "modelVersion": bundle["model_version"],
                })
                continue
            yield tier, result


def log_prediction(tier: str, response: RiskEstimateResponse) -> None:
    logger.info("risk_prediction_served", extra={
        "modelTier": tier, "modelVersion": response.model_version,
    })


class RecoveringRiskModel(RiskModel):
    def __init__(self, recovery: ModelRecovery) -> None:
        self.recovery = recovery

    def predict(self, request: PredictRequest) -> RiskEstimateResponse:
        for tier, result in self.recovery.attempts(lambda bundle: RealRiskModel(bundle).predict(request)):
            log_prediction(tier, result)
            return result
        result = self.recovery.stub.predict(request)
        log_prediction("stub", result)
        return result


def load_risk_model(settings: Any) -> tuple[RiskModel, bool, str]:
    """Return the recovering model and the startup state for /health."""
    recovery = ModelRecovery(settings)
    if not recovery.bundles:
        return RecoveringRiskModel(recovery), False, recovery.stub.model_version
    return RecoveringRiskModel(recovery), True, recovery.bundles[0][1]["model_version"]
