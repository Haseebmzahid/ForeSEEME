"""Train a locked candidate and evaluate it against the pinned production forest.

Run from backend with separate commands: train OUTPUT_DIR, then evaluate
OUTPUT_DIR. Archived stable metrics can be reproduced from the pinned artifact.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any

import joblib
import numpy as np
import pandas as pd
from scipy.optimize import minimize_scalar
from sklearn.base import clone
from sklearn.ensemble import ExtraTreesClassifier, HistGradientBoostingClassifier
from threadpoolctl import threadpool_limits

from app.models.probability import TemperatureScaledClassifier, scale_probabilities
from app.predict import CANDIDATE_SCHEMA, STABLE_FILENAME, STABLE_VERSION, validate_bundle
from ml.pipelines import paths
from ml.training import evaluate as E
from ml.training import train as T
from ml.training.persist import atomic_joblib

TARGETS = ("label", "label_sampled")
PROFILES = ("batch", "http")
CLASSES = E.CLASSES
CALIBRATION_WEEKS = 24
CANDIDATE_VERSION = "suitability-1.1.0"
# Absolute non-inferiority margins, fixed before opening the frozen test set.
GATE = {"f1_macro": 0.02, "high_recall": 0.05, "brier_multiclass": 0.015, "ece_top_class": 0.025}


def check_frozen(name: str, manifest: dict[str, Any]) -> None:
    path = paths.PROCESSED_DIR / f"{name}.parquet"
    if T._sha256_file(path) != manifest[f"{name}_sha256"]:
        raise ValueError(f"{name}.parquet differs from the frozen manifest")


def week_key(frame: pd.DataFrame) -> np.ndarray:
    return (frame.iso_year * 100 + frame.week_of_year).to_numpy()


def input_profiles(frame: pd.DataFrame, names: list[str]) -> dict[str, pd.DataFrame]:
    historical = T.feature_frame(frame, names)
    batch = historical.copy()
    # The scheduled 12-week window cannot contain the same week from a prior year.
    batch[[name for name in names if name.endswith("_anom")]] = np.nan
    http = batch.copy()
    missing = [name for name in names if name in {"pm2_5", "pm10"}
               or "_lag" in name or "_roll" in name]
    http[missing] = np.nan
    if "aqi_available" in names:
        http["aqi_available"] = 1.0
    return {"batch": batch, "http": http, "historical": historical}


def score(y: np.ndarray, pred: np.ndarray, probabilities: np.ndarray, bins: int) -> dict:
    metrics = E.classification_metrics(y, pred, probabilities, CLASSES)
    return {**metrics, **E.calibration_assessment(y, pred, probabilities, bins)}


def predictions(estimator: Any, frame: pd.DataFrame) -> tuple[np.ndarray, np.ndarray]:
    raw = estimator.predict_proba(frame)
    classes = np.asarray(estimator.classes_)
    return classes[raw.argmax(axis=1)], T._remap_proba(raw, classes, CLASSES)


def measure(estimator: Any, profiles: dict, labels: np.ndarray, bins: int) -> dict:
    return {profile: score(labels, *predictions(estimator, X), bins) for profile, X in profiles.items()}


def rank(metrics: dict) -> tuple[float, float, float]:
    return tuple(sum(profile[metric] for profile in metrics.values()) / len(metrics) * sign
                 for metric, sign in (("f1_macro", 1), ("brier_multiclass", -1), ("ece_top_class", -1)))


def specifications(cfg: dict, baseline_params: dict) -> dict:
    baseline = T.build_estimator(cfg)
    baseline.set_params(rf__n_jobs=1)
    seed = cfg["random_state"]
    extra = clone(baseline).set_params(rf=ExtraTreesClassifier(
        n_estimators=200, class_weight="balanced", random_state=seed, n_jobs=1,
    ))
    histogram = clone(baseline).set_params(rf=HistGradientBoostingClassifier(
        class_weight="balanced", random_state=seed, early_stopping=False,
    ))
    return {
        "random_forest": (baseline, [
            baseline_params,
            dict(n_estimators=200, max_depth=6, min_samples_leaf=3, max_features=0.5),
            dict(n_estimators=200, max_depth=None, min_samples_leaf=1, max_features=0.75),
        ]),
        "extra_trees": (extra, [
            dict(max_depth=8, min_samples_leaf=2, max_features=0.5),
            dict(max_depth=None, min_samples_leaf=1, max_features=1.0),
            dict(max_depth=None, min_samples_leaf=3, max_features=0.75),
        ]),
        "hist_gradient_boosting": (histogram, [
            dict(max_iter=150, max_leaf_nodes=7, learning_rate=0.08, min_samples_leaf=10),
            dict(max_iter=150, max_leaf_nodes=15, learning_rate=0.10, min_samples_leaf=10),
            dict(max_iter=100, max_leaf_nodes=15, learning_rate=0.06, min_samples_leaf=20),
        ]),
    }


def cv_metrics(estimator: Any, profiles: dict, y: np.ndarray, canonical: np.ndarray,
               folds: list, bins: int) -> dict:
    outputs = {profile: [] for profile in PROFILES}
    for fit, validation in folds:
        model = clone(estimator).fit(profiles["historical"].iloc[fit], y[fit])
        for profile in PROFILES:
            outputs[profile].append(predictions(model, profiles[profile].iloc[validation]))
    labels = np.concatenate([canonical[validation] for _, validation in folds])
    return {
        profile: score(labels, np.concatenate([pred for pred, _ in blocks]),
                       np.concatenate([proba for _, proba in blocks]), bins)
        for profile, blocks in outputs.items()
    }


def choose_temperature(estimator: Any, calibration: dict, y: np.ndarray) -> float:
    if set(y) != set(CLASSES):
        return 1.0
    rows = [predictions(estimator, frame)[1] for frame in calibration.values()]
    truth = np.tile(np.equal.outer(y, CLASSES), (len(rows), 1))
    probabilities = np.concatenate(rows)

    def brier(temperature: float) -> float:
        scaled = scale_probabilities(probabilities, temperature)
        return float(np.square(scaled - truth).sum(axis=1).mean())

    result = minimize_scalar(brier, bounds=(0.35, 3.0), method="bounded")
    return float(result.x) if result.success and result.fun < brier(1.0) else 1.0


def calibration_improves(raw: dict, calibrated: dict) -> bool:
    return (all(calibrated[p]["brier_multiclass"] <= raw[p]["brier_multiclass"]
                and calibrated[p]["ece_top_class"] <= raw[p]["ece_top_class"] + 0.01
                and calibrated[p]["f1_macro"] >= raw[p]["f1_macro"] - 0.01
                for p in PROFILES)
            and rank(calibrated)[1] > rank(raw)[1] + 0.001)


def train_candidate(frame: pd.DataFrame, stable: dict, cfg: dict) -> tuple[dict, dict]:
    frame = T.time_sort(frame)
    keys = week_key(frame)
    weeks = np.unique(keys)
    if len(weeks) <= 2 * CALIBRATION_WEEKS + cfg["search"]["cv"]["n_splits"]:
        raise ValueError("Insufficient weeks for independent training and calibration blocks")
    cal_start, review_start = weeks[[-2 * CALIBRATION_WEEKS, -CALIBRATION_WEEKS]]
    search_mask = keys < cal_start
    calibration_mask = (keys >= cal_start) & (keys < review_start)
    review_mask = keys >= review_start
    names = T.select_feature_columns(frame, cfg["features"])
    X = input_profiles(frame, names)
    search = {p: values.loc[search_mask].reset_index(drop=True) for p, values in X.items()}
    calibration = {p: X[p].loc[calibration_mask] for p in PROFILES}
    review = {p: X[p].loc[review_mask] for p in PROFILES}
    folds = T.week_splits(frame.loc[search_mask], T.build_cv(cfg["search"]))
    bins = cfg["evaluation"]["calibration_bins"]
    bundle = {
        "schema_version": CANDIDATE_SCHEMA,
        "model_version": CANDIDATE_VERSION,
        "release_accepted": False,
        "feature_names": names,
        "diseases": list(cfg["diseases"]),
        "classes": list(CLASSES),
        "low_confidence_threshold": cfg["evaluation"]["low_confidence_threshold"],
        "models": {},
    }
    report = {
        "candidate_version": CANDIDATE_VERSION,
        "class_order": CLASSES,
        "profiles": list(PROFILES),
        "library_versions": T._library_versions(),
        "windows": {
            "search": [int(weeks[0]), int(weeks[-2 * CALIBRATION_WEEKS - 1])],
            "calibration_fit": [int(cal_start), int(weeks[-CALIBRATION_WEEKS - 1])],
            "calibration_review": [int(review_start), int(weeks[-1])],
        },
        "diseases": {},
    }
    for disease in cfg["diseases"]:
        labels = {t: frame[f"{disease}_{t}"].astype(str).to_numpy() for t in TARGETS}
        canonical = labels["label"]
        results = []
        winner = None
        for family, (template, configurations) in specifications(cfg, stable["best_params"][disease]).items():
            for target in TARGETS:
                trials = []
                for params in configurations:
                    estimator = clone(template).set_params(**{f"rf__{k}": v for k, v in params.items()})
                    metrics = cv_metrics(estimator, search, labels[target][search_mask],
                                         canonical[search_mask], folds, bins)
                    trials.append((rank(metrics), estimator, params, metrics))
                ranking, best, params, metrics = max(trials, key=lambda trial: trial[0])
                results.append({"family": family, "target": target, "params": params,
                                "cv": metrics})
                # The scheduled job requires additive explanations from the serving estimator.
                if family != "hist_gradient_boosting" and (winner is None or ranking > winner[0]):
                    winner = (ranking, best, family, target, params)
        _, template, family, target, params = winner
        estimator = clone(template).fit(search["historical"], labels[target][search_mask])
        temperature = choose_temperature(estimator, calibration, canonical[calibration_mask])
        raw = measure(estimator, review, canonical[review_mask], bins)
        scaled = measure(TemperatureScaledClassifier(estimator, temperature),
                         review, canonical[review_mask], bins)
        selected = temperature != 1.0 and calibration_improves(raw, scaled)
        trained = clone(template).fit(X["historical"], labels[target])
        bundle["models"][disease] = TemperatureScaledClassifier(trained, temperature) if selected else trained
        report["diseases"][disease] = {
            "train_hard_sampled_disagreement": float(np.mean(canonical != labels["label_sampled"])),
            "benchmarks": results,
            "selected": {"family": family, "target": target, "params": params},
            "calibration": {"selected": selected, "temperature": temperature,
                            "review_raw": raw, "review_scaled": scaled},
        }
        print(f"{disease}: {family}, {target}, temperature {temperature:.4f}, selected={selected}", flush=True)
    # Apply the exact runtime structural check before any frozen test evaluation.
    validate_bundle({**bundle, "release_accepted": True}, candidate=True)
    return bundle, report


def compare(candidate: dict, baseline: dict) -> dict:
    changes = {
        "f1_macro": baseline["f1_macro"] - candidate["f1_macro"],
        "high_recall": baseline["per_class"]["High"]["recall"] - candidate["per_class"]["High"]["recall"],
        "brier_multiclass": candidate["brier_multiclass"] - baseline["brier_multiclass"],
        "ece_top_class": candidate["ece_top_class"] - baseline["ece_top_class"],
    }
    return {metric: {"regression": difference, "margin": GATE[metric],
                     "passed": difference <= GATE[metric]} for metric, difference in changes.items()}


def evaluate_locked(frame: pd.DataFrame, bundle: dict, stable: dict, cfg: dict) -> dict:
    X = input_profiles(frame, bundle["feature_names"])
    baseline_X = input_profiles(frame, stable["feature_names"])
    bins = cfg["evaluation"]["calibration_bins"]
    report = {"baseline_version": STABLE_VERSION, "candidate_version": CANDIDATE_VERSION,
              "diseases": {}, "accepted": True}
    for disease in bundle["diseases"]:
        canonical = frame[f"{disease}_label"].astype(str).to_numpy()
        sampled = frame[f"{disease}_label_sampled"].astype(str).to_numpy()
        estimator = bundle["models"][disease]
        raw = estimator.estimator if isinstance(estimator, TemperatureScaledClassifier) else estimator
        baseline = measure(stable["models"][disease], baseline_X, canonical, bins)
        candidate = measure(estimator, X, canonical, bins)
        gates = {p: compare(candidate[p], baseline[p]) for p in PROFILES}
        report["accepted"] &= all(g["passed"] for p in gates.values() for g in p.values())
        report["diseases"][disease] = {
            "held_out_hard_sampled_disagreement": float(np.mean(canonical != sampled)),
            "baseline": baseline,
            "baseline_sampled_target": measure(stable["models"][disease], baseline_X, sampled, bins),
            "candidate": candidate,
            "candidate_without_calibration": measure(raw, X, canonical, bins),
            "gates": gates,
        }
    return report


def write_report(path: Path, report: dict) -> None:
    with path.open("x", encoding="utf-8") as handle:
        json.dump(T._round_floats(report), handle, indent=2, sort_keys=True, allow_nan=False)
        handle.write("\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", choices=("train", "evaluate"))
    parser.add_argument("output", type=Path, help="Experiment directory outside the production artifact folder")
    args = parser.parse_args()
    output = args.output.resolve()
    if output == paths.ARTIFACTS_DIR.resolve() or paths.ARTIFACTS_DIR.resolve() in output.parents:
        parser.error("Use a separate experiment output directory")
    output.mkdir(parents=True, exist_ok=True)
    stable_path = paths.ARTIFACTS_DIR / STABLE_FILENAME
    stable = joblib.load(stable_path)
    validate_bundle(stable)
    if stable["model_version"] != STABLE_VERSION:
        raise ValueError("The stable artifact version has changed")
    cfg = T.load_model_config()
    manifest = T._split_manifest()
    if not manifest.get("all_passed"):
        raise ValueError("The data validation gate has not passed")
    provenance = {
        "train_sha256": manifest["train_sha256"],
        "test_sha256": manifest["test_sha256"],
        "baseline_sha256": T._sha256_file(stable_path),
        "config_sha256": T._sha256_file(paths.MODEL_PATH),
        "experiment_code_sha256": T._sha256_file(Path(__file__)),
    }
    lock = output / "locked_candidate.joblib"
    validation = output / "temporal_cv.json"
    held_out = output / "held_out.json"
    release = output / "release_1.1.0.joblib"
    with threadpool_limits(limits=1):
        if args.stage == "train":
            if lock.exists() or validation.exists() or held_out.exists() or release.exists():
                parser.error("Use a fresh experiment directory for training")
            check_frozen("train", manifest)
            bundle, report = train_candidate(T.load_train(), stable, cfg)
            bundle["reproducibility"] = provenance
            atomic_joblib(bundle, lock, compress=3)
            write_report(validation, {**report, **provenance, "candidate_sha256": T._sha256_file(lock)})
        else:
            if held_out.exists() or release.exists():
                parser.error("This candidate already has a held-out result")
            bundle = joblib.load(lock)
            report = json.loads(validation.read_text(encoding="utf-8"))
            if (bundle["reproducibility"] != provenance
                    or T._sha256_file(lock) != report["candidate_sha256"]):
                raise ValueError("Locked candidate, data, baseline, or configuration changed")
            check_frozen("test", manifest)
            evaluation = evaluate_locked(E.load_test(), bundle, stable, cfg)
            if evaluation["accepted"]:
                bundle["release_accepted"] = True
                validate_bundle(bundle, candidate=True)
                atomic_joblib(bundle, release, compress=3)
                evaluation["release_sha256"] = T._sha256_file(release)
            write_report(held_out, {**evaluation, **provenance, "candidate_sha256": report["candidate_sha256"]})
            print(f"Held-out acceptance: {evaluation['accepted']}", flush=True)


if __name__ == "__main__":
    main()
