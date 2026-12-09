# ForeSeeMe historical refresh through December 3, 2026

The isolated daily datasets now extend the June 28 baseline through **December 3, 2026**, with consistent coverage for both environmental sources across all five cities. Complete weekly outputs extend through **November 29, 2026**. The four days from November 30 through December 3 are available in the daily outputs and recorded as a partial ISO week in the coverage report.

## Before and after

| Dataset | Original cutoff | Verified refreshed cutoff | Original rows | New rows | Refreshed rows |
| --- | --- | --- | ---: | ---: | ---: |
| Cleaned weather, city-days | June 28 | December 3 | 7,120 | 790 | 7,910 |
| Cleaned CAMS air quality, city-days | June 28 | December 3 | 7,120 | 790 | 7,910 |
| Weekly base, city-weeks | June 28 | November 29 | 1,020 | 110 | 1,130 |
| Archived feature snapshot plus extension, city-weeks | June 28 | November 29 | 1,020 | 110 | 1,130 |

| City | Weather, first to last added UTC date | CAMS, first to last added UTC date | City-days per source | Complete city-weeks |
| --- | --- | --- | ---: | ---: |
| Islamabad | June 29–December 3 | June 29–December 3 | 158 | 22 |
| Rawalpindi | June 29–December 3 | June 29–December 3 | 158 | 22 |
| Lahore | June 29–December 3 | June 29–December 3 | 158 | 22 |
| Karachi | June 29–December 3 | June 29–December 3 | 158 | 22 |
| Peshawar | June 29–December 3 | June 29–December 3 | 158 | 22 |

The additions span ISO weeks 2026-W27 through W48. Every city has all seven verified days for each of those weeks. The W49 tail has four verified days per city. The historical files start on August 5, 2022. The original 1,020 weekly rows include the original boundary-week behavior.

## Acquisition and quality

The first run made ten upstream HTTP requests, one per city and source, for June 29–December 3. The existing adapters supplied temperature, humidity and precipitation from the Open-Meteo archive, and PM2.5, PM10 and US AQI from Open-Meteo’s CAMS integration. The December 3 bound preserves the five-day buffer for this refresh. The raw window found during the audit with invalid recorded checksums was left in place and did not supply any rows to this refresh. [Raw manifest](raw/manifest.json) · [Initial acquisition receipt](reports/acquisition_initial.json) · [Open-Meteo historical weather](https://open-meteo.com/en/docs/historical-weather-api) · [Open-Meteo CAMS air quality](https://open-meteo.com/en/docs/air-quality-api)

| Check on the added daily window | Weather | CAMS air quality |
| --- | ---: | ---: |
| Raw values received across requested variables | 20,540 | 56,880 |
| Missing, invalid, or out-of-window timestamps | 0 | 0 |
| Values on duplicate timestamps | 0 | 0 |
| Null, non-numeric, or non-finite values | 0 | 0 |
| Out-of-range values | 0 | 0 |
| Cleaned missing daily values | 0 | 0 |
| Interpolated values | 0 | 0 |
| Duplicate city/date rows in refreshed copies | 0 | 0 |

A request day must have the expected UTC units, timestamps and range-valid samples for every required variable to count as fully verified for that source. The refresh uses the existing cleaner with interpolation disabled for these new rows. It retains incomplete closed weeks as empty input rows in the feature calendar so past-week lags cannot jump gaps. The confirmed window contained no gap weeks. [Per-city and per-variable quality](reports/quality.json) · [Daily coverage](reports/daily_coverage.csv) · [Weekly coverage](reports/weekly_coverage.csv)

## Historical and production integrity

- All **462 protected files** have identical before/after SHA-256 hashes, including the local June-cutoff data, frozen train/test split and manifest, archived feature snapshot, benchmark reports, both model artifacts, and the captured app, workflow and Firebase configuration files. [Before](reports/protected_before.json) · [After](reports/protected_after.json)
- Exact comparisons after reloading Parquet verified all original rows in the refreshed daily, weekly and feature copies, including column dtypes. The refreshed Parquet files were written separately.
- The archived feature snapshot has historical base values that differ from the later intermediate weekly base, especially AQI. The extension computes new feature rows using the archived feature snapshot’s historical base columns as context. The combined feature output copies all archived feature rows exactly. The combined weekly base instead preserves its own corresponding historical rows. Lag and rolling reconstruction checks passed on the combined feature output.
- No model retraining, promotion, deployment, Firebase writes, or production configuration edits were performed.

## Deliverables and verification

- `raw/` contains the ten provider responses, sidecars and request/hash manifest. `daily/weather/` and `daily/aqi/` contain the refreshed per-city Parquet copies. [Weather example](daily/weather/Lahore.parquet) · [CAMS example](daily/aqi/Lahore.parquet)
- `weekly/` contains the 110 new complete city-weeks and the combined weekly base. [New complete weeks](weekly/new_complete_weeks.parquet) · [Extended weekly base](weekly/weekly_base_extended.parquet)
- `features/` contains the new features and the separate extended snapshot. [New feature rows](features/weekly_features_extension.parquet) · [Extended feature snapshot](features/weekly_features_extended.parquet)
- `acquire.py`, `build.py`, `test_refresh.py`, and `record_evidence.py` are refresh-only orchestration, tests, and evidence scripts. All new files are in this directory. [Dataset lineage](reports/lineage.json) · [Package SHA-256 checksums](SHA256SUMS)
- **140 existing pipeline tests and 7 refresh-specific tests passed.** Refresh tests covered missing and duplicate timestamps, invalid values, incomplete weeks, lag continuity, and exact append preservation. A second acquisition pass produced ten cache hits and zero HTTP requests. The raw response, sidecar and raw manifest hashes were identical after the replay. [Pipeline tests](reports/pipeline_tests.txt) · [Refresh tests](reports/refresh_tests.txt) · [Cache replay receipt](reports/acquisition_verify_cache.json)
