"""Additive independent intelligence; never changes dominant-risk selection."""
from __future__ import annotations

import logging
from datetime import datetime
from typing import Any

import numpy as np

from app.explain import AttributionSet, compute_attributions
from app.models.probability import predict_probabilities
from app.predict import display_disease, resolve_low_confidence_threshold

SUPPORTED_DISEASES = ("dengue", "smog", "influenza")
logger = logging.getLogger(__name__)


# Preserve one result per disease for the explorer alongside the dominant estimate consumed by the dashboard and dispatch job.
def independent_estimates(
    bundle: dict[str, Any], features: Any, generated_at: datetime, *,
    outputs: dict[str, tuple[list[str], np.ndarray]] | None = None,
    attributions: AttributionSet | None = None,
) -> list[dict[str, Any]]:
    """Evaluate the same single feature row independently, with explicit failures.

    Confidence is the maximum *serving pipeline* class probability. No calibration
    is fitted here. A failure affects only the additive entry, never the summary.
    All entries inherit one model version and UTC computation timestamp.
    """
    results = []
    for disease in SUPPORTED_DISEASES:
        entry = {
            "disease": disease, "displayName": display_disease(disease),
            "modelVersion": bundle["model_version"],
            "generatedAt": generated_at.isoformat(),
            "status": "unavailable",
        }
        try:
            classes, row = (outputs[disease] if outputs is not None
                            else predict_probabilities(bundle["models"][disease], features))
            index = int(np.argmax(row))
            # Parallel forest reductions vary at machine epsilon. Quantize the
            # additive payload so identical daily reruns remain byte-identical.
            confidence = round(float(row[index]), 6)
            entry.update(
                status="available", riskLevel=classes[index],
                confidence=confidence,
                probabilities=dict(zip(classes, (round(float(v), 6) for v in row))),
                lowConfidence=round(float(row[index]), 4) < resolve_low_confidence_threshold(bundle),
            )
        except Exception:
            logger.exception("independent_prediction_unavailable: %s", disease)
            results.append(entry)
            continue
        try:
            attribution = attributions
            if attribution is None or attribution.disease != disease:
                attribution = compute_attributions(bundle, disease, features, prediction=(classes, row))
            if (attribution.disease != disease
                    or attribution.model_version != entry["modelVersion"]
                    or attribution.predicted_class != entry["riskLevel"]
                    or abs(attribution.confidence_rationale.confidence - confidence) > 0.0001):
                raise ValueError("Attribution does not explain the serving output")
            entry["attributions"] = attribution.model_dump(by_alias=True, mode="json")
        except Exception:
            logger.exception("independent_explanation_unavailable: %s", disease)
        results.append(entry)
    return results
