"""Targeted regressions for the isolated historical refresh policy."""

import pandas as pd
import pytest

from build import DAY_KEY, prepare_feature_calendar, preserve_and_extend, verify_variable, without_gaps
from ml.pipelines.clean import VariableClean
from ml.pipelines.merge import COLUMNS


@pytest.mark.parametrize("fault,metric", [
    ("missing", "missing_timestamps"), ("duplicate", "points_on_duplicate_timestamps"),
    ("range", "out_of_range_points"), ("null", "null_non_numeric_or_non_finite_points"),
    ("boolean", "null_non_numeric_or_non_finite_points"),
])
def test_hourly_defect_rejects_entire_day_and_preserves_next_day(fault, metric):
    days = pd.date_range("2026-06-29", periods=2)
    stamps = pd.date_range(days[0], periods=48, freq="h").strftime("%Y-%m-%dT%H:%M").tolist()
    values = [60.0] * 48
    if fault == "missing":
        del stamps[3]
        del values[3]
    elif fault == "duplicate":
        stamps[3] = stamps[4]
    elif fault == "range":
        values[3] = 101
    elif fault == "null":
        values[3] = None
    else:
        values[3] = True
    payload = {"utc_offset_seconds": 0, "hourly_units": {"relative_humidity_2m": "%"},
               "hourly": {"time": stamps, "relative_humidity_2m": values}}
    spec = VariableClean("humidity", "relative_humidity_2m", "hourly", "mean", 0, 100)
    _, accepted, quality = verify_variable(payload, spec, days)
    assert pd.isna(accepted[:24]).all()
    assert accepted[24:] == [60] * 24
    assert quality[metric] > 0
    assert quality["verified_days"] == 1
    assert set(quality["gap_dates_valid_points"]) == {"2026-06-29"}


def test_calendar_does_not_bridge_gaps_or_add_partial_week():
    def row(week, temperature):
        return ["Lahore", 2026, week, 7, temperature, 50.0, 0.0, 20.0, 40.0, 80.0, True]

    historical = pd.DataFrame([row(26, 26.0)], columns=COLUMNS)
    aggregated = pd.DataFrame([row(27, 27.0), row(28, 28.0), row(29, 29.0), row(30, 30.0)], columns=COLUMNS)
    coverage = aggregated[["city", "iso_year", "week_of_year"]].assign(
        status=["complete", "coverage_gap", "complete", "partial_window"])
    eligible = without_gaps(aggregated, coverage)
    assert eligible.week_of_year.tolist() == [27, 29]
    feature = prepare_feature_calendar(historical, eligible, coverage).set_index("week_of_year")
    assert feature.index.tolist() == [27, 28, 29]
    assert feature.loc[27, "temperature_lag1"] == 26.0
    assert feature.loc[28, "temperature_lag1"] == 27.0
    assert pd.isna(feature.loc[28, "temperature"])
    assert pd.isna(feature.loc[29, "temperature_lag1"])
    assert feature.loc[29, "temperature_lag2"] == 27.0


def test_append_rejects_existing_city_day_and_preserves_old_rows(tmp_path):
    old = pd.DataFrame({"city": ["Lahore"], "date": pd.to_datetime(["2026-06-28"]), "value": [1.25]})
    extension = old.assign(date=pd.to_datetime(["2026-06-29"]), value=1.5)
    path = tmp_path / "extended.parquet"
    with pytest.raises(AssertionError):
        preserve_and_extend(old, old, DAY_KEY, path)
    assert not path.exists()
    preserve_and_extend(old, extension, DAY_KEY, path)
    pd.testing.assert_frame_equal(pd.read_parquet(path).iloc[:1], old, check_exact=True)
