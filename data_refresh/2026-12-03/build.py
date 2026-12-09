"""Validate the refresh, append confirmed data, and prove historical integrity."""

import json
from datetime import date, timedelta

import numpy as np
import pandas as pd

from acquire import BACKEND, ROOT, WINDOW, protected_hashes, sha256, write_json
from ml.pipelines import clean, features, merge, validate

HISTORY = BACKEND / "ml" / "data" / "interim"
START = date.fromisoformat(WINDOW.start)
END = date.fromisoformat(WINDOW.end)
FULL_WEEK_END = END - timedelta(days=END.isoweekday() % 7)
DATES = pd.date_range(START, END)
DAY_KEY = ["city", "date"]
WEEK_KEY = merge.KEY
UNITS = {
    "temperature": {"°C"}, "humidity": {"%"}, "precipitation": {"mm"},
    "pm2_5": {"μg/m³", "µg/m³"}, "pm10": {"μg/m³", "µg/m³"},
    "us_aqi": {"USAQI", "US AQI"},
}


def verify_variable(raw, spec, dates):
    """Return native observations only on fully valid UTC dates for this variable."""
    hourly = spec.granularity == "hourly"
    samples = 24 if hourly else 1
    expected = pd.date_range(dates.min(), periods=len(dates) * samples, freq="h" if hourly else "D")
    block = raw.get(spec.granularity) or {}
    times = block.get("time", [])
    values = block.get(spec.raw_key, [])
    units = (raw.get(f"{spec.granularity}_units") or {}).get(spec.raw_key)
    issues = []
    if raw.get("utc_offset_seconds") != 0:
        issues.append("unverified_utc_offset")
    if units not in UNITS[spec.name]:
        issues.append("unexpected_or_missing_units")
    if not isinstance(times, list) or not isinstance(values, list) or len(times) != len(values):
        issues.append("length_mismatch")
        times, values = [], []

    stamps = pd.DatetimeIndex(pd.to_datetime(times, errors="coerce", utc=True)).tz_convert(None)
    duplicate = stamps.notna() & stamps.duplicated(keep=False)
    inside = stamps.isin(expected)
    keep = inside & ~duplicate
    numeric = pd.Series([value if type(value) in (int, float) else np.nan for value in values], dtype=float)
    finite = np.isfinite(numeric.to_numpy(dtype=float))
    deviation = finite & ((numeric < spec.range_lo) | (numeric > spec.range_hi)).to_numpy()
    indexed = pd.Series(numeric.to_numpy(dtype=float)[keep], index=stamps[keep])
    aligned = indexed.reindex(expected)
    valid = np.isfinite(aligned) & aligned.between(spec.range_lo, spec.range_hi)
    counts = valid.groupby(expected.normalize()).sum()
    complete = counts.eq(samples) & (not issues)
    gap_dates = {day.date().isoformat(): int(counts.loc[day]) for day in dates if not complete.loc[day]}
    accepted = aligned.where(valid & expected.normalize().isin(complete[complete].index))
    return expected, accepted.tolist(), {
        "units": units, "issues": issues, "expected_points": len(expected), "received_points": len(values),
        "missing_timestamps": int((~expected.isin(stamps)).sum()), "invalid_timestamps": int(stamps.isna().sum()),
        "out_of_window_timestamps": int((stamps.notna() & ~inside).sum()),
        "points_on_duplicate_timestamps": int(duplicate.sum()),
        "null_non_numeric_or_non_finite_points": int((~finite).sum()),
        "out_of_range_points": int(deviation.sum()), "verified_days": int(complete.sum()),
        "gap_dates_valid_points": gap_dates,
    }


def build_daily(raw, source_key, city, source, config, aliases):
    specs = clean.variable_cleans(source, config)
    sanitized = {}
    quality = {}
    for spec in specs:
        grid, values, stats = verify_variable(raw, spec, DATES)
        block = sanitized.setdefault(spec.granularity, {})
        block["time"] = grid.strftime("%Y-%m-%dT%H:%M" if spec.granularity == "hourly" else "%Y-%m-%d").tolist()
        block[spec.raw_key] = values
        quality[spec.name] = stats
    cleaned, stats = clean.clean_city(sanitized, source_key, city, WINDOW, specs, 0, aliases,
                                      add_aqi_flag=source_key == clean.AQI_SOURCE)
    for variable in stats.variables:
        summary = quality[variable.variable]
        summary["cleaned_daily_missing"] = variable.missing
        summary["cleaned_daily_out_of_range"] = variable.out_of_range
        summary["interpolated_days"] = variable.interpolated
        summary["first_verified_date"] = variable.coverage_start
        summary["last_verified_date"] = variable.coverage_end
        assert variable.present == summary["verified_days"]
        assert variable.interpolated == 0
    variables = [spec.name for spec in specs]
    complete = cleaned[variables].notna().all(axis=1)
    return cleaned, complete, quality


def write_frame(frame, path):
    path.parent.mkdir(parents=True, exist_ok=True)
    frame.to_parquet(path, index=False)
    pd.testing.assert_frame_equal(pd.read_parquet(path), frame, check_exact=True)


def preserve_and_extend(old, new, key, path):
    assert not old.duplicated(key).any() and not new.duplicated(key).any()
    old_index, new_index = old.set_index(key).index, new.set_index(key).index
    assert old_index.intersection(new_index).empty
    combined = pd.concat([old, new], ignore_index=True).sort_values(key).reset_index(drop=True)
    write_frame(combined, path)
    reloaded = pd.read_parquet(path).set_index(key)
    pd.testing.assert_frame_equal(reloaded.loc[old_index], old.set_index(key), check_exact=True)
    return combined


def without_gaps(weekly, coverage):
    eligible = coverage.loc[coverage.status.eq("complete"), WEEK_KEY]
    return weekly.merge(eligible, on=WEEK_KEY, how="inner", validate="one_to_one")


def prepare_feature_calendar(historical, complete_weeks, coverage):
    grid = coverage.loc[coverage.status.ne("partial_window"), WEEK_KEY]
    extension = grid.merge(complete_weeks, on=WEEK_KEY, how="left", validate="one_to_one")
    extension["days_in_week"] = extension["days_in_week"].fillna(0).astype(historical.days_in_week.dtype)
    extension["aqi_available"] = extension["aqi_available"].eq(True)
    model_input = pd.concat([historical[merge.COLUMNS], extension[merge.COLUMNS]], ignore_index=True)
    weeks = model_input.sort_values(WEEK_KEY)
    starts = pd.to_datetime([date.fromisocalendar(y, w, 1) for y, w in zip(weeks.iso_year, weeks.week_of_year)])
    offsets = pd.Series(starts, index=weeks.index).groupby(weeks.city).diff().dropna()
    assert offsets.eq(pd.Timedelta(days=7)).all(), "Non-contiguous city-week feature calendar"
    feature_config = features.load_feature_config()
    rebuilt, _ = features.engineer_features(model_input, feature_config, features.load_city_vocab())
    new = rebuilt.merge(grid, on=WEEK_KEY, how="inner", validate="one_to_one")
    old_index = historical.set_index(WEEK_KEY).index
    rebuilt_old = rebuilt.set_index(WEEK_KEY).loc[old_index]
    # Keep the original feature rows regardless of any harmless differences in
    # recomputation. Audit continuity from the same archived feature inputs.
    pd.testing.assert_frame_equal(rebuilt_old[merge.COLUMNS[3:]],
                                  historical.set_index(WEEK_KEY)[merge.COLUMNS[3:]], check_exact=True)
    return new


def date_strings(series):
    return series.dt.strftime("%Y-%m-%d").tolist()


def range_summary(frame, verified):
    dates = frame.loc[verified, "date"]
    invalid = frame.loc[~verified, "date"]
    consecutive_end = END if invalid.empty else invalid.min().date() - pd.Timedelta(days=1)
    return {
        "scheduled_city_days": len(frame), "verified_city_days": len(dates), "gap_dates": date_strings(invalid),
        "first_verified_date": dates.min().date().isoformat() if len(dates) else None,
        "last_verified_date": dates.max().date().isoformat() if len(dates) else None,
        "consecutive_verified_through": max(consecutive_end, START - timedelta(days=1)).isoformat(),
    }


def main():
    before_path = ROOT / "reports" / "protected_before.json"
    before = json.loads(before_path.read_bytes())
    assert before == protected_hashes(), "Protected inputs have changed since acquisition started"
    history_lineage = json.loads((HISTORY / "lineage.json").read_bytes())["entries"]
    manifest_path = ROOT / "raw" / "manifest.json"
    manifest = json.loads(manifest_path.read_bytes())["entries"] if manifest_path.exists() else {}
    sources = clean.load_sources()
    config = clean.load_cleaning_config()
    cities = clean.load_cities()
    aliases = clean._canonical_aliases(cities)
    stats = {}
    daily_sources = {}
    availability = None
    for folder, source_key in (("weather", clean.WEATHER_SOURCE), ("aqi", clean.AQI_SOURCE)):
        stats[folder] = {}
        new_parts, status_parts = [], []
        for city_config in cities:
            city = city_config["name"]
            raw_key = f"raw/{folder}/{city}.json"
            path = ROOT / raw_key
            entry = manifest.get(raw_key)
            if entry:
                sidecar = json.loads(path.with_suffix(".meta.json").read_bytes())
                assert (entry["sha256"] == sha256(path) == sidecar["sha256"]
                        and entry["source"] == source_key and entry["city"] == city
                        and entry["window"] == {"start": WINDOW.start, "end": WINDOW.end}
                        and entry["params"]["latitude"] == city_config["lat"]
                        and entry["params"]["longitude"] == city_config["lon"]
                        and entry["params"]["timezone"] == "UTC"), raw_key
                raw = json.loads(path.read_bytes())
            else:
                raw = {}
            new, verified, quality = build_daily(raw, source_key, city, sources[source_key], config, aliases)
            old_path = HISTORY / folder / f"{city}.parquet"
            old_hash = sha256(old_path)
            assert old_hash == history_lineage[f"interim/{folder}/{city}.parquet"]["sha256"]
            old = pd.read_parquet(old_path)
            assert old.date.max() == pd.Timestamp(START - timedelta(days=1))
            output = ROOT / "daily" / folder / f"{city}.parquet"
            combined = preserve_and_extend(old, new, DAY_KEY, output)
            stats[folder][city] = {
                **range_summary(new, verified), "variables": quality, "raw_sha256": entry["sha256"] if entry else None,
                "baseline_rows": len(old), "extended_rows": len(combined), "baseline_sha256": old_hash,
                "extended_sha256": sha256(output), "historical_rows_value_equal": True,
            }
            new_parts.append(new)
            status_parts.append(new[DAY_KEY].assign(**{f"{folder}_verified": verified}))
        daily_sources[folder] = pd.concat(new_parts, ignore_index=True)
        status = pd.concat(status_parts, ignore_index=True)
        availability = status if availability is None else availability.merge(status, on=DAY_KEY, validate="one_to_one")

    days = availability.assign(both_verified=availability.weather_verified & availability.aqi_verified)
    days = merge.with_iso_week(days)
    coverage = days.groupby(WEEK_KEY, sort=True).agg(
        requested_days=("date", "size"), weather_verified_days=("weather_verified", "sum"),
        aqi_verified_days=("aqi_verified", "sum"), common_verified_days=("both_verified", "sum"),
    ).reset_index()
    coverage["status"] = np.select([coverage.requested_days.lt(7), coverage.common_verified_days.eq(7)],
                                  ["partial_window", "complete"], default="coverage_gap")
    days.to_csv(ROOT / "reports" / "daily_coverage.csv", index=False)
    coverage.to_csv(ROOT / "reports" / "weekly_coverage.csv", index=False)

    grouped = merge.merge_sources(merge.aggregate_weekly_weather(daily_sources["weather"]),
                                  merge.aggregate_weekly_aqi(daily_sources["aqi"]))
    new_weekly = without_gaps(grouped, coverage)
    assert new_weekly.days_in_week.eq(7).all() and not new_weekly.isna().any().any()
    weekly_path = HISTORY / "weekly_base.parquet"
    assert sha256(weekly_path) == history_lineage["interim/weekly_base.parquet"]["sha256"]
    old_weekly = pd.read_parquet(weekly_path)
    write_frame(new_weekly, ROOT / "weekly" / "new_complete_weeks.parquet")
    preserve_and_extend(old_weekly, new_weekly, WEEK_KEY, ROOT / "weekly" / "weekly_base_extended.parquet")

    historical_features = pd.read_parquet(HISTORY / "weekly_features.parquet")
    new_features = prepare_feature_calendar(historical_features, new_weekly, coverage)
    feature_output = ROOT / "features" / "weekly_features_extended.parquet"
    combined_features = preserve_and_extend(historical_features, new_features, WEEK_KEY, feature_output)
    causal = validate.check_feature_leakage(combined_features, features.load_feature_config())
    assert causal.passed, causal.detail
    write_frame(new_features, ROOT / "features" / "weekly_features_extension.parquet")

    after = protected_hashes()
    assert before == after, "Protected file set or one of its SHA-256 hashes changed"
    write_json(ROOT / "reports" / "protected_after.json", after)
    combined_daily = {city["name"]: range_summary(
        days.loc[days.city.eq(city["name"])], days.loc[days.city.eq(city["name"]), "both_verified"]
    ) for city in cities}
    dates_by_city = [tuple(date_strings(days.loc[days.city.eq(city["name"]) & days.both_verified, "date"]))
                    for city in cities]
    weekly_by_city = dict(new_weekly.groupby("city").size())
    summary = {
        "window": {"start": WINDOW.start, "end": WINDOW.end},
        "historical_cutoff": (START - timedelta(days=1)).isoformat(),
        "new_complete_calendar_week_cutoff": FULL_WEEK_END.isoformat(),
        "common_consecutive_verified_through": min(s["consecutive_verified_through"] for s in combined_daily.values()),
        "consistent_verified_dates_all_cities": len(set(dates_by_city)) == 1,
        "common_daily_coverage_by_city": combined_daily,
        "verified_city_days_per_source": {source: sum(s["verified_city_days"] for s in city_data.values())
                                           for source, city_data in stats.items()},
        "new_complete_city_weeks": len(new_weekly),
        "new_complete_city_weeks_by_city": {city["name"]: int(weekly_by_city.get(city["name"], 0)) for city in cities},
        "partial_week_city_rows_excluded": int(coverage.status.eq("partial_window").sum()),
        "incomplete_closed_city_weeks": int(coverage.status.eq("coverage_gap").sum()),
        "feature_gap_placeholders": len(new_features) - len(new_weekly),
        "historical_weekly_rows": len(old_weekly), "historical_feature_rows": len(historical_features),
        "extended_weekly_rows": len(old_weekly) + len(new_weekly), "extended_feature_rows": len(combined_features),
        "historical_daily_weekly_and_feature_rows_value_equal": True,
        "feature_context": "Archived weekly feature snapshot base columns for old weeks; verified acquisition for new weeks",
        "feature_leakage_check": causal.detail,
        "protected_file_count": len(after), "protected_files_byte_equal": True,
        "sources": stats,
    }
    write_json(ROOT / "reports" / "quality.json", summary)
    print(json.dumps({key: value for key, value in summary.items() if key not in ("sources", "common_daily_coverage_by_city")},
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
