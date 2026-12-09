"""Fetch the approved extension with ForeSeeMe's existing source adapters."""

import argparse
import hashlib
import json
import os
from dataclasses import asdict, replace
from pathlib import Path

ROOT = Path(__file__).resolve().parent
BACKEND = ROOT.parents[1] / "backend"
os.environ["FORESEEME_ML_DATA_DIR"] = str(ROOT)
os.environ["FORESEEME_ML_REPORTS_DIR"] = str(ROOT / "reports")
os.environ["FORESEEME_ML_CONFIG_DIR"] = str(BACKEND / "ml" / "config")

import httpx

from ml.pipelines import acquire_aqi, acquire_weather
from ml.pipelines.acquisition_base import AcquisitionBase, AcquisitionError, Window, load_pipeline_config

WINDOW = Window("2026-06-29", "2026-12-03")
PROTECTED = (
    "backend/ml/data", "backend/ml/artifacts", "backend/ml/reports", "backend/ml/config",
    "backend/app", ".github/workflows", "lib", "firestore.rules", "firestore.indexes.json",
    "firebase.json", "render.yaml",
)


def sha256(path):
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def protected_hashes():
    repo = BACKEND.parent
    result = {}
    for name in PROTECTED:
        path = repo / name
        files = [path] if path.is_file() else sorted(path.rglob("*"))
        for item in files:
            if item.is_file() and "__pycache__" not in item.parts:
                result[item.relative_to(repo).as_posix()] = sha256(item)
    return result


def write_json(path, document):
    path.parent.mkdir(parents=True, exist_ok=True)
    stage = path.with_name(path.name + ".tmp")
    stage.write_text(json.dumps(document, indent=2, sort_keys=True, allow_nan=False) + "\n", encoding="utf-8")
    stage.replace(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipt", choices=("initial", "resume", "verify_cache"))
    args = parser.parse_args()
    receipt = ROOT / "reports" / f"acquisition_{args.receipt}.json"
    if receipt.exists():
        parser.error(f"Receipt already exists: {receipt}")
    baseline = ROOT / "reports" / "protected_before.json"
    if not baseline.exists():
        write_json(baseline, protected_hashes())

    config = replace(load_pipeline_config(), window=WINDOW)
    cities = acquire_weather.load_cities()
    requests = []
    outcomes = []
    with httpx.Client(timeout=config.retry.timeout_seconds) as http:
        def get(url, params):
            requests.append({"url": url, "params": params})
            return http.get(url, params=params)

        client = AcquisitionBase(config=config, get=get, data_dir=ROOT)
        for adapter, source in (
            (acquire_weather, acquire_weather.load_weather_source()),
            (acquire_aqi, acquire_aqi.load_aqi_source()),
        ):
            # The saved upper coverage bound describes the June audit. The
            # approved request end is checked against the new responses below.
            source["coverage"].pop("latest_confirmed", None)
            for city in cities:
                try:
                    result = adapter.acquire_city(client, source, city, WINDOW)
                except (AcquisitionError, ValueError) as error:
                    result = {"city": city["name"], "error": str(error)}
                else:
                    result = asdict(result)
                report = {"source": adapter.SOURCE_KEY, **result}
                outcomes.append(report)
                print(adapter.SOURCE_KEY, city["name"],
                      report.get("error") or ("cache hit" if report["from_cache"] else "downloaded"),
                      flush=True)
    write_json(receipt, {"window": asdict(WINDOW), "requests": requests, "outcomes": outcomes})
    print(f"{len(requests)} HTTP requests, {len(outcomes)} city/source outcomes", flush=True)
    return int(any("error" in result for result in outcomes))


if __name__ == "__main__":
    raise SystemExit(main())
