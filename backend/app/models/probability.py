"""Probability contracts shared by training, serving, and explanations."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

import numpy as np
from scipy.special import softmax

RISK_CLASSES = {"Low", "Medium", "High"}


def scale_probabilities(probabilities: np.ndarray, temperature: float) -> np.ndarray:
    """Temperature-scale a distribution while preserving class order and rank."""
    if not np.isfinite(temperature) or temperature <= 0:
        raise ValueError("Temperature must be positive and finite")
    with np.errstate(divide="ignore"):
        return softmax(np.log(probabilities) / temperature, axis=-1)


@dataclass
class TemperatureScaledClassifier:
    """A fitted estimator and its train-validated calibration parameter."""

    estimator: Any
    temperature: float

    @property
    def classes_(self) -> np.ndarray:
        return self.estimator.classes_

    def predict_proba(self, features: Any) -> np.ndarray:
        probabilities = self.estimator.predict_proba(features)
        return scale_probabilities(probabilities, self.temperature)

    def predict(self, features: Any) -> np.ndarray:
        return self.classes_[self.predict_proba(features).argmax(axis=1)]


def predict_probabilities(estimator: Any, features: Any) -> tuple[list[str], np.ndarray]:
    """Return a validated single-row distribution in estimator class order."""
    classes = list(map(str, estimator.classes_))
    probabilities = np.asarray(estimator.predict_proba(features), dtype=float)
    if (len(classes) != len(RISK_CLASSES) or set(classes) != RISK_CLASSES
            or probabilities.shape != (1, len(classes))
            or not np.isfinite(probabilities).all()
            or (probabilities < 0).any() or (probabilities > 1 + 1e-12).any()
            or not np.isclose(probabilities.sum(), 1, atol=1e-8, rtol=0)):
        raise ValueError("Invalid model probability distribution")
    return classes, np.minimum(probabilities[0], 1.0)
