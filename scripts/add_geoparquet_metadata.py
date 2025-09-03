#!/usr/bin/env python3
"""Add GeoParquet metadata to a dataset of buoy measurements.

This script can operate in three modes:
- In-place: updates GeoParquet metadata on each Parquet fragment.
- Consolidate by buoy: groups all fragments per buoy partition and writes a
  single file per partition named '<buoy>_0.parquet', embedding GeoParquet metadata.
- Single-file output: concatenates all fragments under a root and writes a
  single file with a user-provided filename embedding GeoParquet metadata.
"""
import json
import sys
import re

import pyarrow as pa
import pyarrow.dataset as ds
import pyarrow.fs as pafs
import pyarrow.parquet as pq
from shapely import wkb
from typing import Iterator

CRS84 = {
    "type": "name",
    "properties": {"name": "EPSG:4326"},
}

def compute_bbox(geoms):
    minx = miny = float("inf")
    maxx = maxy = float("-inf")
    for geom in geoms:
        pt = wkb.loads(geom)
        x, y = pt.x, pt.y
        minx = min(minx, x)
        miny = min(miny, y)
        maxx = max(maxx, x)
        maxy = max(maxy, y)
    return [minx, miny, maxx, maxy]

def _get_fs_and_root(uri: str):
    """Return a PyArrow filesystem and a root path for the given URI/path.

    Supports local paths and S3 URIs (s3://bucket/prefix).
    """
    if uri.startswith("s3://"):
        fs = pafs.S3FileSystem()
        root = uri[len("s3://"):].rstrip("/")
    else:
        fs = pafs.LocalFileSystem()
        root = uri.rstrip("/")
    return fs, root


def _join_paths(root: str, leaf: str) -> str:
    # If fragment path is already absolute under root, keep it; otherwise join
    if leaf.startswith(root):
        return leaf
    if root:
        if root.endswith("/") or leaf.startswith("/"):
            return f"{root}{leaf}"
        return f"{root}/{leaf}"
    return leaf


def _iter_manifest_lines(manifest_path: str) -> Iterator[str]:
    """Yield lines from a local or S3 manifest file.

    The manifest may be an S3 URI (s3://bucket/key.csv) or a local path.
    """
    if manifest_path.startswith("s3://"):
        mfs, mroot = _get_fs_and_root(manifest_path)
        # Read full content; NativeFile does not support iteration
        with mfs.open_input_file(mroot) as f:
            data = f.read()
        text = data.decode("utf-8") if isinstance(data, (bytes, bytearray)) else str(data)
        for line in text.splitlines():
            yield line
    else:
        with open(manifest_path, "r") as f:
            for line in f:
                yield line


def process_dataset(uri: str, manifest_file: str | None = None) -> None:
    fs, root = _get_fs_and_root(uri)
    if manifest_file:
        # Read list of S3 URIs/paths from manifest file (local or S3)
        files: list[str] = []
        for line in _iter_manifest_lines(manifest_file):
            line = line.strip().strip('"')
            if not line:
                continue
            # Heuristics: take the first token that looks like a Parquet path
            parts = [p.strip() for p in line.split(",")]
            candidates = [p for p in parts if p.endswith(".parquet")]
            p = candidates[0] if candidates else parts[0]
            if p.startswith("s3://"):
                p = p[len("s3://"):]
            files.append(p)
        parquet_files = files
    else:
        # Avoid S3 List if permissions may be restricted; require a manifest in that case
        if uri.startswith("s3://"):
            print("GeoParquet metadata: skipping because no manifest was provided and S3 List may be restricted.", file=sys.stderr)
            return
        # Local filesystem: list files
        selector = pafs.FileSelector(base_dir=f"{root}/", recursive=True)
        infos = fs.get_file_info(selector)
        parquet_files = [fi.path for fi in infos if fi.type == pafs.FileType.File and fi.path.endswith(".parquet")]
    if not parquet_files:
        # Nothing to do
        return
    for path in parquet_files:
        table = pq.read_table(path, filesystem=fs)
        geoms = table.column("geometry").to_pylist()
        # Filter out nulls safely
        geoms = [g for g in geoms if g is not None]
        if not geoms:
            # Nothing to annotate for this fragment
            continue
        bbox = compute_bbox(geoms)
        meta = dict(table.schema.metadata or {})
        geo_meta = {
            "version": "1.1.0",
            "primary_column": "geometry",
            "columns": {
                "geometry": {
                    "encoding": "WKB",
                    "geometry_types": ["Point"],
                    "crs": CRS84,
                    "bbox": bbox,
                    "orientation": "counterclockwise",
                    "edges": "spherical",
                }
            },
        }
        meta[b"geo"] = json.dumps(geo_meta).encode("utf-8")
        table = table.replace_schema_metadata(meta)
        pq.write_table(table, path, filesystem=fs)


def _is_parquet_file(fs: pafs.FileSystem, path: str) -> bool:
    """Best-effort detection of Parquet file by magic bytes.

    Returns True if the file begins with 'PAR1'.
    """
    try:
        with fs.open_input_file(path) as f:
            magic = f.read(4)
        return isinstance(magic, (bytes, bytearray)) and magic == b"PAR1"
    except Exception:
        return False


def consolidate_to_single_file(uri: str, output_filename: str, manifest_file: str | None = None) -> None:
    """Concatenate all Parquet fragments under ``uri`` and write a single file.

    The resulting file is written alongside the fragments using ``output_filename``.
    GeoParquet metadata is computed from non-null geometry values.
    """
    fs, root = _get_fs_and_root(uri)
    if manifest_file:
        parquet_files = _parse_manifest_files(manifest_file)
    else:
        # Prefer local listing to avoid S3 List permissions if using s3://
        if uri.startswith("s3://"):
            print("Single-file mode: skipping because no manifest was provided and S3 List may be restricted.", file=sys.stderr)
            return
        selector = pafs.FileSelector(base_dir=f"{root}/", recursive=True)
        infos = fs.get_file_info(selector)
        parquet_files = [fi.path for fi in infos if fi.type == pafs.FileType.File and _is_parquet_file(fs, fi.path)]

    if not parquet_files:
        print(f"No local Parquet fragments found under {root}", file=sys.stderr)
        sys.exit(3)

    tables: list[pa.Table] = []
    for p in parquet_files:
        t = pq.read_table(p, filesystem=fs)
        tables.append(t)
    table = pa.concat_tables(tables, promote=True) if len(tables) > 1 else tables[0]

    geoms = table.column("geometry").to_pylist()
    geoms = [g for g in geoms if g is not None]
    if geoms:
        bbox = compute_bbox(geoms)
        meta = dict(table.schema.metadata or {})
        geo_meta = {
            "version": "1.1.0",
            "primary_column": "geometry",
            "columns": {
                "geometry": {
                    "encoding": "WKB",
                    "geometry_types": ["Point"],
                    "crs": CRS84,
                    "bbox": bbox,
                    "orientation": "counterclockwise",
                    "edges": "spherical",
                }
            },
        }
        meta[b"geo"] = json.dumps(geo_meta).encode("utf-8")
        table = table.replace_schema_metadata(meta)

    target = f"{root}/{output_filename}"
    pq.write_table(table, target, filesystem=fs)


def _parse_manifest_files(manifest_file: str) -> list[str]:
    files: list[str] = []
    for line in _iter_manifest_lines(manifest_file):
        line = line.strip().strip('"')
        if not line:
            continue
        parts = [p.strip() for p in line.split(",")]
        candidates = [p for p in parts if p.endswith(".parquet")]
        p = candidates[0] if candidates else parts[0]
        if p.startswith("s3://"):
            p = p[len("s3://"):]
        files.append(p)
    return files


def consolidate_dataset(uri: str, manifest_file: str | None = None) -> None:
    fs, root = _get_fs_and_root(uri)
    if not manifest_file:
        if uri.startswith("s3://"):
            print("Consolidate mode requires a manifest when using S3", file=sys.stderr)
            sys.exit(2)
        # Local filesystem: list files
        selector = pafs.FileSelector(base_dir=f"{root}/", recursive=True)
        infos = fs.get_file_info(selector)
        parquet_files = [fi.path for fi in infos if fi.type == pafs.FileType.File and fi.path.endswith(".parquet")]
    else:
        parquet_files = _parse_manifest_files(manifest_file)

    if not parquet_files:
        print(f"No Parquet fragments found under {root}", file=sys.stderr)
        sys.exit(3)

    # Group fragment paths by buoy value (extracted from hive-style 'buoy=.../')
    by_buoy: dict[str, list[str]] = {}
    for full in parquet_files:
        # full is 'bucket/key'
        try:
            _, key = full.split("/", 1)
        except ValueError:
            key = full
        m = re.search(r"buoy=([^/]+)/", key)
        if not m:
            # Skip files not under buoy partitions
            continue
        buoy = m.group(1)
        by_buoy.setdefault(buoy, []).append(full)

    for buoy, files in by_buoy.items():
        # Read and concatenate all fragments for this buoy
        tables: list[pa.Table] = []
        for p in files:
            t = pq.read_table(p, filesystem=fs)
            tables.append(t)
        if not tables:
            continue
        table = pa.concat_tables(tables, promote=True)
        geoms = table.column("geometry").to_pylist()
        geoms = [g for g in geoms if g is not None]
        if geoms:
            bbox = compute_bbox(geoms)
            meta = dict(table.schema.metadata or {})
            geo_meta = {
                "version": "1.1.0",
                "primary_column": "geometry",
                "columns": {
                    "geometry": {
                        "encoding": "WKB",
                        "geometry_types": ["Point"],
                        "crs": CRS84,
                        "bbox": bbox,
                        "orientation": "counterclockwise",
                        "edges": "spherical",
                    }
                },
            }
            meta[b"geo"] = json.dumps(geo_meta).encode("utf-8")
            table = table.replace_schema_metadata(meta)

        target = f"{root}/buoy={buoy}/{buoy}_0.parquet"
        pq.write_table(table, target, filesystem=fs)

        # Remove old fragments except the new target
        for p in files:
            if p != target:
                try:
                    fs.delete_file(p)
                except Exception:
                    # Ignore deletion failures (permissions/races)
                    pass

def main() -> None:
    if len(sys.argv) < 2:
        print(
            "Usage: add_geoparquet_metadata.py <s3_uri_or_path> [manifest_csv] [--consolidate] [--single-file <filename>]",
            file=sys.stderr,
        )
        sys.exit(1)

    uri = sys.argv[1]
    manifest = None
    consolidate = False
    single_file: str | None = None

    # Parse simple argv format preserving backward compatibility
    i = 2
    while i < len(sys.argv):
        arg = sys.argv[i]
        if arg == "--consolidate":
            consolidate = True
            i += 1
        elif arg == "--single-file":
            if i + 1 >= len(sys.argv):
                print("--single-file requires a filename", file=sys.stderr)
                sys.exit(2)
            single_file = sys.argv[i + 1]
            i += 2
        else:
            # First non-flag after URI is treated as manifest path
            manifest = arg
            i += 1

    if single_file:
        consolidate_to_single_file(uri, single_file, manifest)
    elif consolidate:
        consolidate_dataset(uri, manifest)
    else:
        process_dataset(uri, manifest)

if __name__ == "__main__":
    main()
