#!/usr/bin/env python3
"""Fetch the pinned public JMA/DMDATA EEW test fixtures, checking SHA-256.
No API keys or live subscriptions are used. Cached verified files are reused.
"""
import concurrent.futures
import hashlib
import io
import json
from pathlib import Path
import sys
import time
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[3] / "test/fixtures/jma_eew_official_20261201"
DM_BASE = "https://sample.dmdata.jp/eew/"
JMA_ZIP = "https://xml.kishou.go.jp/jmaxml_20261118_Samples.zip"


def verified(path, expected):
    return path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest() == expected


def get(url):
    for attempt in range(3):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "RhythmQuake fixture verification"})
            with urllib.request.urlopen(req, timeout=45) as response:
                return response.read()
        except (OSError, TimeoutError):
            if attempt == 2:
                raise
            time.sleep(2 ** attempt)


def save(record, data):
    path = ROOT / record["path"]
    if hashlib.sha256(data).hexdigest() != record["sha256"]:
        raise ValueError(f"SHA-256 mismatch: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".part")
    tmp.write_bytes(data)
    tmp.replace(path)


def fetch_dm(record):
    path = ROOT / record["path"]
    if not verified(path, record["sha256"]):
        parts = Path(record["path"]).parts
        if len(parts) != 4 or parts[0] != "dm" or parts[2] not in ("xml", "json"):
            raise ValueError(f"Unexpected path: {record['path']}")
        save(record, get(f"{DM_BASE}{parts[1]}/vxse45/{parts[2]}/{parts[3]}"))


def main():
    manifest = json.loads((ROOT / "manifest.json").read_text(encoding="utf-8"))
    dm = [r[k] for r in manifest["paired"] for k in ("xml", "reference")]
    jma = [r["xml"] for r in manifest["jma"]]
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        list(pool.map(fetch_dm, dm))
    missing = [r for r in jma if not verified(ROOT / r["path"], r["sha256"])]
    if missing:
        with zipfile.ZipFile(io.BytesIO(get(JMA_ZIP))) as archive:
            for r in missing:
                name = Path(r["path"]).name
                matches = [p for p in archive.namelist() if Path(p).name == name]
                if len(matches) != 1:
                    raise ValueError(f"Expected one archive entry for {name}")
                save(r, archive.read(matches[0]))
    records = dm + jma
    assert len(records) == 197
    if not all(verified(ROOT / r["path"], r["sha256"]) for r in records):
        raise ValueError("Fixture verification incomplete")
    print(f"Verified {len(records)} official source files (SHA-256)")


if __name__ == "__main__":
    main()
