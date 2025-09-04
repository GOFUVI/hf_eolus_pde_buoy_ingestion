#!/usr/bin/env python3
import argparse
import json
import os
from datetime import datetime, timezone
from typing import List, Tuple

try:
    import pyarrow.parquet as pq
    import pyarrow.compute as pc
except Exception as e:
    raise SystemExit("pyarrow is required. Install with: pip install pyarrow")
try:
    from shapely import wkb as shapely_wkb  # type: ignore
except Exception:
    shapely_wkb = None


def isoformat(dt: datetime) -> str:
    return dt.replace(tzinfo=timezone.utc).isoformat().replace("+00:00", "Z")


def get_time_bounds(parquet_path: str, timestamp_col: str = "timestamp") -> Tuple[datetime, datetime]:
    table = pq.read_table(parquet_path, columns=[timestamp_col])
    # Convert to timestamp[ns] if needed and compute min/max
    col = table[timestamp_col]
    # If string timestamps, try to parse via pc.strptime
    if pc.field("dummy"):  # just to keep linter quiet; won't execute
        pass
    if pc.is_string(col).as_py():
        col = pc.strptime(col, format="%Y-%m-%d %H:%M:%S", unit="s")
    arr = col.cast("timestamp[ns]")
    tmin = pc.min(arr).as_py()
    tmax = pc.max(arr).as_py()
    # pyarrow returns pandas-like Timestamps; convert to python datetime
    if hasattr(tmin, "to_pydatetime"):
        tmin = tmin.to_pydatetime()
    if hasattr(tmax, "to_pydatetime"):
        tmax = tmax.to_pydatetime()
    return tmin, tmax


def get_point_from_geometry(parquet_path: str, geom_col: str = "geometry") -> Tuple[float, float] | None:
    try:
        table = pq.read_table(parquet_path, columns=[geom_col])
    except Exception:
        return None
    if table.num_rows == 0:
        return None
    arr = table[geom_col]
    # Expect WKB bytes; take first non-null row
    for i in range(len(arr)):
        val = arr[i].as_py()
        if val is None:
            continue
        if shapely_wkb is None:
            return None
        try:
            geom = shapely_wkb.loads(val)
            if geom.geom_type == "Point":
                return float(geom.x), float(geom.y)
        except Exception:
            return None
    return None


def build_collection(
    collection_id: str,
    title: str,
    description: str,
    bbox: List[float],
    start: datetime,
    end: datetime,
    item_ids: List[str] | None = None,
    extra_props: dict | None = None,
) -> dict:
    links = [
        {"rel": "root", "href": "./collection.json", "type": "application/json"},
    ]
    if item_ids:
        for iid in item_ids:
            links.append({
                "rel": "item",
                "href": f"./items/{iid}.json",
                "type": "application/geo+json"
            })

    collection = {
        "type": "Collection",
        "stac_version": "1.0.0",
        "stac_extensions": [],
        "id": collection_id,
        "title": title,
        "description": description,
        "license": "proprietary",
        "extent": {
            "spatial": {"bbox": [bbox]},
            "temporal": {"interval": [[isoformat(start), isoformat(end)]]}
        },
        "links": links,
    }

    # Add table extension with schema describing the GeoParquet columns
    # See: https://stac-extensions.github.io/table/
    table_ext = "https://stac-extensions.github.io/table/v1.2.0/schema.json"
    collection.setdefault("stac_extensions", [])
    if table_ext not in collection["stac_extensions"]:
        collection["stac_extensions"].append(table_ext)
    collection["table:columns"] = [
        {
            "name": "timestamp",
            "type": "datetime",
            "description": "UTC instant (Z); observation timestamp",
        },
        {
            "name": "wind_speed",
            "type": "number",
            "description": "Mean wind speed (m/s); may be null",
        },
        {
            "name": "wind_dir",
            "type": "integer",
            "description": "Wind direction of origin (degrees; 0=N, 90=E); may be null",
        },
        {
            "name": "geometry",
            "type": "binary",
            "description": "Buoy position as WKB Point; may be null",
        },
    ]

    # Merge any extra collection-level properties (top-level merge)
    if extra_props:
        # Allow extending stac_extensions if provided
        if isinstance(extra_props, dict):
            ex_ext = extra_props.get("stac_extensions")
            if isinstance(ex_ext, list):
                for url in ex_ext:
                    if url not in collection["stac_extensions"]:
                        collection["stac_extensions"].append(url)
            # Shallow merge for other keys (caller can provide summaries/keywords/etc.)
            for k, v in extra_props.items():
                if k == "stac_extensions":
                    continue
                collection[k] = v

    return collection


def build_item(item_id: str, lon: float, lat: float,
               start: datetime, end: datetime, asset_href: str,
               collection_id: str,
               extra_properties: dict | None = None,
               ) -> dict:
    item = {
        "type": "Feature",
        "stac_version": "1.0.0",
        "id": item_id,
        "geometry": {"type": "Point", "coordinates": [lon, lat]},
        "bbox": [lon, lat, lon, lat],
        "properties": {
            "start_datetime": isoformat(start),
            "end_datetime": isoformat(end),
            # For compliance, set datetime to end
            "datetime": isoformat(end)
        },
        "assets": {
            "data": {
                "href": asset_href,
                "type": "application/vnd.apache.parquet",
                "roles": ["data"]
            }
        },
        "collection": collection_id,
        "links": [
            {"rel": "parent", "href": "./../collection.json", "type": "application/json"},
            {"rel": "collection", "href": "./../collection.json", "type": "application/json"}
        ]
    }

    # Merge extra item properties into properties
    if extra_properties and isinstance(extra_properties, dict):
        item["properties"].update(extra_properties)

    return item


def main():
    p = argparse.ArgumentParser(description="Generate a simple STAC collection and items for Parquet assets")
    p.add_argument("--assets-dir", default="assets", help="Directory containing Parquet files")
    p.add_argument("--items-dir", default="items", help="Directory to write STAC items")
    p.add_argument("--collection-id", default="buoy-collection", help="STAC collection id")
    p.add_argument("--title", default="Buoy GeoParquet Collection", help="Collection title")
    p.add_argument("--description", default="GeoParquet time-series for buoys", help="Collection description")
    p.add_argument("--lon", type=float, required=False, help="Fallback buoy longitude (if not inferable from Parquet)")
    p.add_argument("--lat", type=float, required=False, help="Fallback buoy latitude (if not inferable from Parquet)")
    p.add_argument("--timestamp-col", default="timestamp", help="Timestamp column name in Parquet")
    p.add_argument("--item-properties", help="Path to JSON with extra STAC item properties to merge")
    p.add_argument("--collection-properties", help="Path to JSON with extra STAC collection properties to merge (top-level)")
    args = p.parse_args()

    # Load optional extra properties EARLY so they are available below
    item_props: dict | None = None
    coll_props: dict | None = None
    if args.item_properties:
        with open(args.item_properties, "r", encoding="utf-8") as f:
            item_props = json.load(f)
            if not isinstance(item_props, dict):
                raise SystemExit("--item-properties JSON must be an object")
    if args.collection_properties:
        with open(args.collection_properties, "r", encoding="utf-8") as f:
            coll_props = json.load(f)
            if not isinstance(coll_props, dict):
                raise SystemExit("--collection-properties JSON must be an object")

    os.makedirs(args.items_dir, exist_ok=True)

    assets = [f for f in os.listdir(args.assets_dir) if f.lower().endswith(".parquet")]
    if not assets:
        raise SystemExit(f"No Parquet assets found in {args.assets_dir}")

    overall_start: datetime | None = None
    overall_end: datetime | None = None
    overall_bbox: List[float] | None = None

    item_ids: List[str] = []
    for fname in sorted(assets):
        path = os.path.join(args.assets_dir, fname)
        try:
            start, end = get_time_bounds(path, args.timestamp_col)
        except Exception:
            # Fallback: use file mtime if timestamps cannot be read
            mt = datetime.fromtimestamp(os.path.getmtime(path), tz=timezone.utc)
            start = end = mt

        overall_start = start if overall_start is None else min(overall_start, start)
        overall_end = end if overall_end is None else max(overall_end, end)

        # Try to infer lon/lat from geometry column; else use fallbacks
        inferred = get_point_from_geometry(path)
        if inferred is not None:
            lon, lat = inferred
        else:
            if args.lon is None or args.lat is None:
                raise SystemExit(
                    f"Could not infer lon/lat from {fname} and no fallback --lon/--lat provided"
                )
            lon, lat = args.lon, args.lat

        if overall_bbox is None:
            overall_bbox = [lon, lat, lon, lat]
        else:
            overall_bbox = [
                min(overall_bbox[0], lon),
                min(overall_bbox[1], lat),
                max(overall_bbox[2], lon),
                max(overall_bbox[3], lat),
            ]

        item_id = os.path.splitext(fname)[0]
        item = build_item(
            item_id=item_id,
            lon=lon,
            lat=lat,
            start=start,
            end=end,
            # Item JSON lives in items/, so asset href must be relative to that location
            asset_href=f"./../assets/{fname}",
            collection_id=args.collection_id,
            extra_properties=item_props,
        )
        with open(os.path.join(args.items_dir, f"{item_id}.json"), "w", encoding="utf-8") as f:
            json.dump(item, f, ensure_ascii=False, indent=2)
        item_ids.append(item_id)

    # Build collection with overall extent
    assert overall_start is not None and overall_end is not None
    # Spatial bbox across all items; if not computed (no items), fallback to 0s
    if overall_bbox is None:
        if args.lon is None or args.lat is None:
            overall_bbox = [0.0, 0.0, 0.0, 0.0]
        else:
            overall_bbox = [args.lon, args.lat, args.lon, args.lat]

    collection = build_collection(
        collection_id=args.collection_id,
        title=args.title,
        description=args.description,
        bbox=overall_bbox,
        start=overall_start,
        end=overall_end,
        item_ids=item_ids,
        extra_props=coll_props,
    )
    with open("collection.json", "w", encoding="utf-8") as f:
        json.dump(collection, f, ensure_ascii=False, indent=2)

    print(f"Generated collection.json and {len(assets)} items in '{args.items_dir}'.")
    
if __name__ == "__main__":
    main()
