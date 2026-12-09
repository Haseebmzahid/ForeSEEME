"""Record output-to-input lineage and verify the isolated refresh package."""

import json
import platform

import httpx
import pandas as pd
import pyarrow

from acquire import BACKEND, ROOT, protected_hashes, sha256, write_json


def main():
    reports = ROOT / "reports"
    quality = json.loads((reports / "quality.json").read_bytes())
    before = json.loads((reports / "protected_before.json").read_bytes())
    after = json.loads((reports / "protected_after.json").read_bytes())
    assert before == after == protected_hashes()
    fresh = json.loads((reports / "acquisition_initial.json").read_bytes())
    resumed = json.loads((reports / "acquisition_verify_cache.json").read_bytes())
    assert len(fresh["outcomes"]) == len(resumed["outcomes"]) == 10
    assert not resumed["requests"] and all(row.get("from_cache") for row in resumed["outcomes"])
    for name in ("pipeline_tests.txt", "refresh_tests.txt"):
        assert " passed" in (reports / name).read_text(), name

    raw = json.loads((ROOT / "raw" / "manifest.json").read_bytes())["entries"]
    source = "backend/ml/data/interim"
    outputs = {}
    for kind, cities in quality["sources"].items():
        for city, evidence in cities.items():
            path = f"daily/{kind}/{city}.parquet"
            baseline = f"{source}/{kind}/{city}.parquet"
            raw_path = f"raw/{kind}/{city}.json"
            assert sha256(ROOT / raw_path) == raw[raw_path]["sha256"]
            assert sha256(ROOT / path) == evidence["extended_sha256"]
            table = pd.read_parquet(ROOT / path)
            assert len(table) == evidence["extended_rows"]
            old = pd.read_parquet(BACKEND.parent / baseline).set_index(["city", "date"])
            pd.testing.assert_frame_equal(table.set_index(["city", "date"]).loc[old.index], old, check_exact=True)
            outputs[path] = {"rows": len(table), "inputs": [baseline, raw_path],
                             "sha256": evidence["extended_sha256"], "baseline_sha256": before[baseline]}

    daily_inputs = sorted(outputs)
    transformation_inputs = {
        "weekly/new_complete_weeks.parquet": daily_inputs + ["reports/weekly_coverage.csv"],
        "weekly/weekly_base_extended.parquet": [f"{source}/weekly_base.parquet", "weekly/new_complete_weeks.parquet"],
        "features/weekly_features_extension.parquet": [f"{source}/weekly_features.parquet",
                                                       "weekly/new_complete_weeks.parquet", "reports/weekly_coverage.csv"],
        "features/weekly_features_extended.parquet": [f"{source}/weekly_features.parquet",
                                                      "features/weekly_features_extension.parquet"],
    }
    for path, inputs in transformation_inputs.items():
        table = pd.read_parquet(ROOT / path)
        if path.endswith("_extended.parquet"):
            old = pd.read_parquet(BACKEND.parent / inputs[0]).set_index(["city", "iso_year", "week_of_year"])
            pd.testing.assert_frame_equal(table.set_index(old.index.names).loc[old.index], old, check_exact=True)
        outputs[path] = {"rows": len(table), "inputs": inputs, "sha256": sha256(ROOT / path)}

    modules = ("acquire_weather.py", "acquire_aqi.py", "acquisition_base.py", "clean.py", "merge.py",
               "features.py", "validate.py")
    transforms = [BACKEND / "ml" / "pipelines" / module for module in modules]
    transforms += [BACKEND / "ml" / "config" / name for name in ("cities.yaml", "pipeline.yaml", "sources.yaml")]
    write_json(reports / "lineage.json", {
        "requested_date_window": quality["window"], "verified_through": quality["common_consecutive_verified_through"],
        "raw_manifest": "raw/manifest.json", "raw_manifest_sha256": sha256(ROOT / "raw" / "manifest.json"),
        "raw_inputs": raw, "outputs": outputs,
        "protected_input_sha256": "reports/protected_before.json", "protected_output_sha256": "reports/protected_after.json",
        "repository_transform_sha256": {path.relative_to(BACKEND.parent).as_posix(): sha256(path) for path in transforms},
        "versions": {"python": platform.python_version(), "pandas": pd.__version__, "pyarrow": pyarrow.__version__,
                     "httpx": httpx.__version__},
    })

    checksum_file = ROOT / "SHA256SUMS"
    members = sorted(p for p in ROOT.rglob("*") if p.is_file() and p != checksum_file and "__pycache__" not in p.parts)
    checksum_file.write_text("\n".join(f"{sha256(p)}  {p.relative_to(ROOT).as_posix()}" for p in members) + "\n",
                             encoding="utf-8")
    for line in checksum_file.read_text().splitlines():
        digest, relative = line.split("  ", 1)
        assert sha256(ROOT / relative) == digest
    print(f"{len(outputs)} dataset outputs, {len(raw)} raw inputs, {len(members)} package checksums verified.")
    print(f"{len(before)} protected files byte-for-byte unchanged; historical output rows value-for-value equal.")


if __name__ == "__main__":
    main()
