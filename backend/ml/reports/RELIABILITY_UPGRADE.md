# ForeSeeMe ML reliability upgrade

The frozen evaluation accepted `suitability-1.1.0`. The release is packaged for opt-in deployment. The repository and its default runtime still use the unchanged stable forest.

| Role | Artifact | Reported version | SHA-256 |
| --- | --- | --- | --- |
| Stable and default | `artifacts/model_1.0.0.joblib` | `rf-1.0.0` | `28bd55f49f5d490d8da7423e7fd8eb2214c0affd619d0dc35885038efc127e49` |
| Accepted primary | `artifacts/release_1.1.0.joblib` | `suitability-1.1.0` | `8a87110e2b9d3bc5c943e0a0fed2320a024a4fb3fc0e7b4721db3ccf918818bf` |

The stable artifact matches the blob at the repository HEAD used for this audit. The checked-in scheduler used the default artifact discovery and the image included that artifact. Live environment overrides and deployment state were outside this local verification.

## Pipeline audit

| Stage | Finding and scope |
| --- | --- |
| Acquisition and cleaning | Historical Open-Meteo ERA5 weather and CAMS air quality use per-city retries, hash-checked caching and coverage records. Cleaning aggregates daily data, applies physical ranges, and can flag short two-sided interpolations. All ten cleaned daily source files had zero filled flags for this freeze. A future freeze with filled gaps needs a check that the later interpolation endpoint stays within the prediction week. The daily and weekly acquisition paths were kept as shipped. |
| Merge and features | Five cities are joined by city and ISO week. Lagged and rolling features use past weeks, seasonal anomalies use earlier years, and city and calendar encodings share the serving feature builder. The deployed 12-week batch window lacks prior-year anomalies. HTTP supplies neither particulate readings nor historical features, so its stored estimator imputes them. |
| Labels | Each disease has a literature-informed suitability index and hard Low, Medium, and High cutoffs. A seeded per-row draw also creates transition-band sampled labels. Disease reference data are used for seasonality checks. The labels describe suitability under observed conditions and cannot establish case incidence, outbreak probability, or personal risk. |
| Validation and training | The checked manifest has 735 training rows and 260 test rows across the 52 weeks starting 2025-W27. The local files match both frozen hashes. The previous row-based temporal split could divide a week across training and validation. Training, legacy evaluation, and the reliability experiment now split on whole ISO weeks. Preprocessing stays inside each fold's fitted pipeline. |
| Evaluation and calibration | The stable forest was trained on sampled labels and its archived test metrics used hard labels. The historical evaluation used test ECE to trigger a sigmoid comparison, then stored the original estimator during promotion. For influenza that comparison reduced ECE from 0.102 to 0.057 while increasing Brier from 0.158 to 0.196. The legacy diagnostic trigger now uses training out-of-fold ECE. The reliability workflow evaluates any calibration on a later training block and serializes the fitted calibration wrapper only if it passes. |
| Persistence and serving | Legacy promotion now refuses to replace a model artifact. The reliability CLI locks the candidate and its input hashes before reading the test file, then writes an immutable release only when it passes the gates and structural validation. The API and scheduled job share the class distribution checks. Existing response and Firestore field shapes are preserved. |
| Scheduled and automation | Existing data freshness policies, daily document IDs, upserts, and independent disease estimates are retained. The startup loader verifies the stable checksum, validates fitted model metadata and outputs, and probes candidate explanations. Each successful prediction carries the actual model version. The scheduled heartbeat omits a single model version when successful cities used different versions, with the individual versions recorded in the run evidence. |

## Experiment design

Five expanding temporal folds over 2022-W36 through 2024-W30 were used to tune separate Random Forest, Extra Trees and HistGradientBoosting estimators for each disease. Each family compared three parameter configurations for each choice of hard or sampled training target. Both target choices were evaluated against hard labels. Model selection used the mean macro-F1 across HTTP and batch, then mean Brier and ECE as tie-breakers. HistGradientBoosting was a benchmark comparator. Eligibility required the existing batch's additive forest explanations, which Random Forest and Extra Trees both support.

The calibration fit block was 2024-W31 through 2025-W02 and the calibration review block was 2025-W03 through 2025-W26. The selected estimators were then fitted on all training rows and locked. The held-out evaluation compared the stable and candidate estimators in three paired input profiles. Historical uses all frozen features for baseline reproduction. Scheduled masks prior-year anomalies. HTTP also masks particulate measurements and lagged/rolling features.

The held-out release comparison allowed absolute regressions of at most 0.02 macro-F1, 0.05 High recall, 0.015 multiclass Brier and 0.025 top-class ECE per disease on each serving profile. All 24 checks passed. Accuracy was reported independently of these gates. The locked candidate SHA-256 was `2d5657e5fe84c5671ddb435aa4a3b5f7bbf24db38a0553bc9fb43836331bf75d`.

## Temporal model comparisons

Cells show macro-F1 / Brier. The fixed forest rows use the exact released hyperparameters with its original sampled target, refitted within each training fold. The other rows show the best configuration for that family and target. Bold rows are the selected per-disease estimators.

| Disease | Family | Target | Scheduled | HTTP |
| --- | --- | --- | --- | --- |
| Dengue | Fixed production forest | Sampled | .679 / .358 | .596 / .561 |
| Dengue | **Random Forest** | **Hard** | **.685 / .351** | **.615 / .515** |
| Dengue | Random Forest | Sampled | .714 / .344 | .568 / .581 |
| Dengue | Extra Trees | Hard | .689 / .377 | .566 / .552 |
| Dengue | Extra Trees | Sampled | .688 / .362 | .514 / .573 |
| Dengue | HistGradientBoosting | Hard | .679 / .481 | .610 / .682 |
| Dengue | HistGradientBoosting | Sampled | .671 / .480 | .618 / .604 |
| Smog | Fixed production forest | Sampled | .733 / .261 | .489 / .372 |
| Smog | Random Forest | Hard | .751 / .276 | .500 / .361 |
| Smog | Random Forest | Sampled | .736 / .251 | .491 / .338 |
| Smog | Extra Trees | Hard | .731 / .284 | .563 / .356 |
| Smog | **Extra Trees** | **Sampled** | **.725 / .269** | **.574 / .343** |
| Smog | HistGradientBoosting | Hard | .712 / .425 | .580 / .501 |
| Smog | HistGradientBoosting | Sampled | .730 / .316 | .708 / .378 |
| Influenza | Fixed production forest | Sampled | .673 / .295 | .454 / .362 |
| Influenza | **Random Forest** | **Hard** | **.779 / .222** | **.809 / .269** |
| Influenza | Random Forest | Sampled | .720 / .279 | .698 / .302 |
| Influenza | Extra Trees | Hard | .793 / .217 | .571 / .318 |
| Influenza | Extra Trees | Sampled | .719 / .260 | .608 / .331 |
| Influenza | HistGradientBoosting | Hard | .769 / .331 | .722 / .366 |
| Influenza | HistGradientBoosting | Sampled | .702 / .437 | .657 / .419 |

Hard and sampled labels disagree on 8.0% of dengue, 5.3% of smog, and 4.9% of influenza training rows. Held-out disagreement was 7.3%, 3.1%, and 5.0% respectively. Exact parameters, class precision and recall, confusion matrices, and all probability metrics for the tuned runs are in the machine-readable CV evidence. [Temporal CV evidence](reliability_1.1.0_cv.json)

## Frozen-test results

Historical stable metrics, including class precision and recall, confusion matrices, and calibration, reproduced the archived metrics to their recorded precision. In the table, each cell compares stable to candidate on the same 260 rows. Brier and ECE are lower-is-better measures.

| Disease | Profile | Accuracy | Macro-F1 | High recall | Brier | ECE |
| --- | --- | --- | --- | --- | --- | --- |
| Dengue | Historical | .854 → .900 | .833 → .882 | .847 → .874 | .191 → .167 | .053 → .062 |
| Dengue | Scheduled | .858 → .892 | .837 → .873 | .847 → .856 | .187 → .164 | .052 → .043 |
| Dengue | HTTP | .715 → .800 | .713 → .789 | .685 → .694 | .510 → .412 | .249 → .221 |
| Smog | Historical | .954 → .958 | .926 → .938 | .941 → .912 | .074 → .073 | .053 → .056 |
| Smog | Scheduled | .935 → .946 | .898 → .917 | .912 → .882 | .087 → .083 | .038 → .048 |
| Smog | HTTP | .823 → .835 | .581 → .590 | .059 → .059 | .177 → .171 | .097 → .081 |
| Influenza | Historical | .908 → .950 | .839 → .911 | .893 → .893 | .158 → .060 | .102 → .027 |
| Influenza | Scheduled | .904 → .950 | .832 → .911 | .893 → .893 | .160 → .062 | .096 → .020 |
| Influenza | HTTP | .727 → .965 | .423 → .938 | .000 → .893 | .310 → .077 | .161 → .066 |

Scheduled smog High recall went from 31/34 to 30/34 within the release margin. HTTP smog High recall remained 2/34. The historical baseline, both serving comparisons, all per-class precision/recall values, confusion matrices in Low/Medium/High order, and the individual acceptance calculations are in the held-out evidence. [Frozen-test evidence](reliability_1.1.0_holdout.json)

## Calibration decision

On the training review block the calibrated estimator needed to preserve macro-F1 within 0.01, avoid Brier regression in either serving profile, limit ECE regression to 0.01 in each, and reduce mean Brier by more than 0.001. Every disease kept its original estimator. The runtime supports artifact-carried calibration and consistently uses the same validated distribution for the class, the confidence and the batch explanation.

| Disease | Temperature tried | Scheduled Brier / ECE, raw → scaled | HTTP Brier / ECE, raw → scaled | Reason |
| --- | --- | --- | --- | --- |
| Dengue | .858 | .2243 / .0983 → .2167 / .0770 | .3272 / .0907 → .3206 / .1350 | HTTP ECE exceeded its guardrail |
| Smog | 1.151 | .0777 / .0423 → .0811 / .0611 | .1149 / .0765 → .1162 / .0729 | Brier regressed on both profiles |
| Influenza | .732 | .1133 / .0673 → .1108 / .0407 | .1787 / .0984 → .1897 / .0925 | HTTP Brier regressed |

## Recovery, deployment and rollback

- Configure the accepted primary explicitly. With the primary unset or unavailable, the API and scheduler load the pinned stable forest. A failed inference or invalid probability distribution retries the complete prediction on the stable model.
- If both trained models fail, the API returns the existing heuristic using a `stub-`-prefixed version. The job skips that city's Firestore publication and records the error so a heuristic does not enter the alert feed. If every city fails, the heartbeat is failed and the scheduled process exits nonzero. Invalid HTTP features are rejected before inference.
- Verify the artifact digests above and stage the reviewed backend image with `MODEL_ARTIFACT_PATH=/app/ml/artifacts/release_1.1.0.joblib`. For the GitHub Actions compute job use the repository variable `COMPUTE_RISK_MODEL_ARTIFACT_PATH=ml/artifacts/release_1.1.0.joblib` when ready for the existing guarded rollout. The job runs from `backend`. For a reviewed Cloud Run compute job, set the image path via `MODEL_ARTIFACT_PATH` in its container environment. Use the existing scheduler authorization and deployment-evidence runbook. [Compute deployment runbook](../../deploy/README.md)
- In staging, check that `/health` shows the loaded candidate, that predictions independently report their actual `modelVersion`, and that the scheduled run publishes all cities with the expected model version and explanations. Check `risk_model_inference_failed` and the per-city versions in `run_evidence` for recovery. Use an isolated Firestore project for staging.
- Roll back by clearing the primary override or redeploying the previous reviewed revision. For Actions, clear `COMPUTE_RISK_MODEL_ARTIFACT_PATH`. Confirm `rf-1.0.0` on new predictions and scheduled documents. A separately authorized same-day rerun can replace already published city documents through the existing idempotent upsert.
- Reproduce locally from `backend` with `python -m ml.training.reliability train <fresh-output-dir>` and then `python -m ml.training.reliability evaluate <fresh-output-dir>`. Keep that directory outside `ml/artifacts`. Use the release SHA from its held-out report when packaging. Do not tune a later submission on this published holdout.

## Changed files

- `app/predict.py`, `app/models/probability.py`, `app/models/risk_model.py`, `app/main.py`, `app/config.py`, `app/schemas.py` implement artifact validation, routing, probability checks, explicit stub versioning, and finite request validation.
- `app/disease_estimates.py`, `app/explain.py`, `app/jobs/compute_risk.py`, `app/jobs/publish_model_deployment.py` share the validated probability row, preserve forest attributions, and report the actual serving or verified deployment version.
- `ml/training/train.py`, `ml/training/evaluate.py`, `ml/training/persist.py`, `ml/training/reliability.py` implement whole-week folds, a training-only legacy calibration trigger, immutable artifact writes, and the locked release workflow.
- `backend/.env.example`, `backend/.dockerignore`, `.github/workflows/compute-risk.yml`, and `.gitignore` document opt-in configuration and include the approved artifact and evidence in the intended contexts.
- `tests/test_api.py`, `tests/test_api_validation_boundary.py`, `tests/test_predict.py`, `tests/test_model_recovery.py`, and `ml/tests/test_reliability.py` cover recovery, serving consistency, finite inputs, artifact immutability and train/test isolation.
- `ml/artifacts/release_1.1.0.joblib` and the two linked JSON files contain the separate candidate and the experimental evidence.

## Verification and remaining limits

- The full backend and ML suite finished with **866 passed, 18 skipped**. Frozen fixtures were required.
- The final focused run finished with **146 passed**, including the packaged candidate on HTTP and in the scheduled job, stable fallback, explicit stub responses, invalid features, invalid probabilities, actual version reporting, and consistency between serving probabilities and explanations.
- The full suite emitted existing Starlette/httpx and cryptography/DSA deprecation warnings.

The validation data cover one recent year and five cities. Repeated observations share seasonal and city structure. Feature-masked test profiles approximate live inputs without reproducing archives' observation delays or partial weeks. Medium and High class errors, especially HTTP smog High, remain operational limitations. The metrics measure agreement with proxy labels derived from weather and air quality. Docker Desktop had no running Linux engine, so container build verification remains a staging check. No traffic, production Firestore jobs, or rollout controls were changed.
