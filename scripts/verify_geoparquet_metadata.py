#!/usr/bin/env python3
"""Verify basic GeoParquet metadata on a Parquet file.

Checks:
- Schema metadata contains key 'geo'
- JSON is valid and has primary_column == 'geometry'
- columns.geometry exists and encoding == 'WKB'

Exit codes:
- 0 on success
- 1 on usage errors
- 2 on missing file
- 3 on missing/invalid metadata
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

import pyarrow.parquet as pq


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("Usage: verify_geoparquet_metadata.py <parquet_path>", file=sys.stderr)
        return 1
    path = Path(argv[1])
    if not path.is_file():
        print(f"File not found: {path}", file=sys.stderr)
        return 2

    schema = pq.read_schema(str(path))
    meta = schema.metadata or {}
    geo = meta.get(b"geo")
    if not geo:
        print("Missing GeoParquet metadata key 'geo'", file=sys.stderr)
        return 3
    try:
        j = json.loads(geo.decode("utf-8"))
    except Exception as e:
        print(f"Invalid geo JSON: {e}", file=sys.stderr)
        return 3
    if j.get("primary_column") != "geometry":
        print("primary_column is not 'geometry'", file=sys.stderr)
        return 3
    cols = j.get("columns") or {}
    geom = cols.get("geometry") if isinstance(cols, dict) else None
    if not geom:
        print("columns.geometry missing", file=sys.stderr)
        return 3
    if geom.get("encoding") != "WKB":
        print("encoding is not WKB", file=sys.stderr)
        return 3
    print("GeoParquet metadata OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))

