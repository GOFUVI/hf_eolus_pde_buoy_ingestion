#!/usr/bin/env bash
# ingest_PdE_buoys.sh
# Script to create an Athena table from CSVs in S3,
# converting them to Parquet with embedded buoy geometry.

LOG_FILE="ingest_PdE_buoys.log"
rm -f "$LOG_FILE"

usage() {
    cat <<EOF
Usage: $0 --bucket BUCKET --source-prefix PREFIX --lon LON --lat LAT [options]
Options:
  --bucket BUCKET            S3 bucket containing buoy CSV files.
  --source-prefix PREFIX     S3 prefix under the bucket where CSV files are located.
  --database DATABASE        Athena database name (default: buoys_data).
  --csv-table NAME           Temporary CSV table name (default: buoys_csv).
  --parquet-table NAME       Output Parquet table name (default: buoys_parquet).
  --parquet-prefix PREFIX    S3 prefix for Parquet output (default: parquet/buoys).
  --profile PROFILE          AWS CLI profile (default: default).
  --region REGION            AWS region. If omitted, extracted from profile.
  --athena-output S3_URI     S3 URI for Athena query results
                             (default: s3://BUCKET/athena-query-results/).
  --lon LON                  Buoy longitude in decimal degrees.
  --lat LAT                  Buoy latitude in decimal degrees.
  --output-name NAME         Basename for the consolidated GeoParquet (no extension).
                             Final file will be 'NAME_0.parquet'. Defaults to the
                             last segment of --source-prefix.
  --stac-item-properties-json FILE
                            JSON file with extra STAC item properties to merge.
  --stac-collection-properties-json FILE
                            JSON file with extra STAC collection properties to merge.
  --help                     Display this help and exit.
EOF
}

log() {
    # Log to file and stderr (so stdout remains clean for command outputs)
    local msg
    msg="$(date '+%Y-%m-%d %H:%M:%S') $*"
    echo "$msg" >> "$LOG_FILE"
    echo "$msg" >&2
}

# Portable absolute path resolver (no external deps)
resolve_path_portable() {
    local in_path="$1"
    case "$in_path" in
        /*) printf '%s\n' "$in_path" ;;
        ~*) printf '%s\n' "${in_path/#\~/$HOME}" ;;
        *)  printf '%s\n' "${PWD}/$in_path" ;;
    esac
}

# Run an AWS CLI command and log output (stdout clean, stderr logged)
run_aws() {
    # Log the AWS CLI command
    log "aws $*"
    # Execute AWS CLI: capture stdout in 'out', stderr in log
    local out
    out=$(aws "$@" 2> >(while read -r line; do log "$line"; done))
    local status=$?
    # Log stdout output
    log "$out"
    # If the command failed, surface the error and exit to avoid undefined states
    if [ $status -ne 0 ]; then
        log "Command failed with exit code $status"
        echo "$out" >&2
        exit $status
    fi
    # Return stdout for subshell assignment
    echo "$out"
}

# Wait for Athena query to complete
wait_for_query() {
    local qid="$1"
    log "Waiting for Athena query $qid to complete..."
    while true; do
        out=$(run_aws athena get-query-execution --query-execution-id "$qid" --region "$REGION" "${PROFILE_OPT[@]}")
        status=$(echo "$out" | jq -r '.QueryExecution.Status.State')
        if [ "$status" = "SUCCEEDED" ]; then
            log "Query $qid succeeded."
            break
        elif [ "$status" = "FAILED" ] || [ "$status" = "CANCELLED" ]; then
            log "Query $qid failed with status $status."
            exit 1
        else
            log "Query $qid status: $status. Waiting..."
            sleep 5
        fi
    done
}

# Default configuration values
PROFILE="default"
REGION=""
DATABASE="buoys_data"
BUCKET=""
SOURCE_PREFIX=""
CSV_TABLE="buoys_csv"
PARQUET_TABLE="buoys_parquet"
PARQUET_PREFIX="parquet/buoys"
ATHENA_OUTPUT=""
LON=""
LAT=""
OUTPUT_NAME=""
STAC_ITEM_PROPS_JSON=""
STAC_COLLECTION_PROPS_JSON=""

# Parse arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --bucket)
            BUCKET="$2"; shift 2 ;;
        --source-prefix)
            SOURCE_PREFIX="$2"; shift 2 ;;
        --database)
            DATABASE="$2"; shift 2 ;;
        --csv-table)
            CSV_TABLE="$2"; shift 2 ;;
        --parquet-table)
            PARQUET_TABLE="$2"; shift 2 ;;
        --parquet-prefix)
            PARQUET_PREFIX="$2"; shift 2 ;;
        --profile)
            PROFILE="$2"; shift 2 ;;
        --region)
            REGION="$2"; shift 2 ;;
        --athena-output)
            ATHENA_OUTPUT="$2"; shift 2 ;;
        --lon)
            LON="$2"; shift 2 ;;
        --lat)
            LAT="$2"; shift 2 ;;
        --output-name)
            OUTPUT_NAME="$2"; shift 2 ;;
        --stac-item-properties-json)
            STAC_ITEM_PROPS_JSON="$2"; shift 2 ;;
        --stac-collection-properties-json)
            STAC_COLLECTION_PROPS_JSON="$2"; shift 2 ;;
        --help)
            usage; exit 0 ;;
        *)
            echo "Unknown option: $1" >&2
            usage
            exit 1 ;;
    esac
done

if [ -z "$BUCKET" ] || [ -z "$SOURCE_PREFIX" ] || [ -z "$LON" ] || [ -z "$LAT" ]; then
    echo "Error: --bucket, --source-prefix, --lon and --lat are required." >&2
    usage
    exit 1
fi

if [ -z "$REGION" ]; then
    REGION=$(run_aws configure get region --profile "$PROFILE")
    if [ -z "$REGION" ]; then
        echo "Error: --region not provided and no region found for profile $PROFILE." >&2
        exit 1
    fi
fi

if [ -z "$ATHENA_OUTPUT" ]; then
    ATHENA_OUTPUT="s3://$BUCKET/athena-query-results/"
fi

PROFILE_OPT=(--profile "$PROFILE")

# Per-run staging and stable assets locations
RUN_ID=$(date +%s)
ASSETS_PREFIX="${PARQUET_PREFIX%/}/assets"
STAGING_PREFIX="${PARQUET_PREFIX%/}/_staging/${RUN_ID}"

log "Starting ingestion for s3://$BUCKET/$SOURCE_PREFIX"
# List source files for ingestion
log "Listing files in s3://$BUCKET/$SOURCE_PREFIX/"
run_aws s3 ls "s3://$BUCKET/$SOURCE_PREFIX/" --recursive --profile "$PROFILE"

# 1. Create database if it does not exist
SQL_DB="CREATE DATABASE IF NOT EXISTS ${DATABASE};"
res=$(run_aws athena start-query-execution \
    --query-string "$SQL_DB" \
    --result-configuration "OutputLocation=$ATHENA_OUTPUT" \
    --region "$REGION" "${PROFILE_OPT[@]}")
qid=$(echo "$res" | jq -r '.QueryExecutionId')
wait_for_query "$qid"

 

# 2. (Re)create external CSV table
#   First drop the existing table if it exists to update the schema
log "Dropping existing table ${DATABASE}.${CSV_TABLE} if exists"
SQL_DROP="DROP TABLE IF EXISTS ${DATABASE}.${CSV_TABLE};"
res=$(run_aws athena start-query-execution \
    --query-string "$SQL_DROP" \
    --result-configuration "OutputLocation=$ATHENA_OUTPUT" \
    --region "$REGION" "${PROFILE_OPT[@]}")
qid=$(echo "$res" | jq -r '.QueryExecutionId')
wait_for_query "$qid"


# Create external CSV table
SQL_CSV=$(cat <<EOF
CREATE EXTERNAL TABLE IF NOT EXISTS ${DATABASE}.${CSV_TABLE} (
  timestamp_str string,
  wind_speed_str string,
  wind_direction_str string
)
ROW FORMAT DELIMITED
FIELDS TERMINATED BY '\t'
LINES TERMINATED BY '\n'
STORED AS TEXTFILE
LOCATION 's3://${BUCKET}/${SOURCE_PREFIX}/'
TBLPROPERTIES ('skip.header.line.count'='2');
EOF
)
res=$(run_aws athena start-query-execution \
    --query-string "$SQL_CSV" \
    --result-configuration "OutputLocation=$ATHENA_OUTPUT" \
    --region "$REGION" "${PROFILE_OPT[@]}")
qid=$(echo "$res" | jq -r '.QueryExecutionId')
wait_for_query "$qid"

# 3. Drop Parquet table if it exists (rerun-safe) before CTAS
log "Dropping existing table ${DATABASE}.${PARQUET_TABLE} if exists"
SQL_DROP_PARQUET="DROP TABLE IF EXISTS ${DATABASE}.${PARQUET_TABLE};"
res=$(run_aws athena start-query-execution \
    --query-string "$SQL_DROP_PARQUET" \
    --result-configuration "OutputLocation=$ATHENA_OUTPUT" \
    --region "$REGION" "${PROFILE_OPT[@]}")
qid=$(echo "$res" | jq -r '.QueryExecutionId')
wait_for_query "$qid"

# 4. Create Parquet table in Athena (CTAS) with buoy geometry
CTAS_FILE="ctas.sql"
cat > "$CTAS_FILE" <<EOF
CREATE TABLE ${DATABASE}.${PARQUET_TABLE}
WITH (
  format='PARQUET',
  parquet_compression='SNAPPY',
  external_location='s3://${BUCKET}/${STAGING_PREFIX}/'
) AS
SELECT
  date_parse(timestamp_str, '%Y %m %d %H') AS timestamp,
  CAST(wind_speed_str AS double) AS wind_speed,
  CAST(CAST(wind_direction_str AS double) AS int) AS wind_dir,
  ST_AsBinary(ST_Point(${LON}, ${LAT})) AS geometry
FROM ${DATABASE}.${CSV_TABLE};
EOF
res=$(run_aws athena start-query-execution \
    --query-string file://$CTAS_FILE \
    --result-configuration "OutputLocation=$ATHENA_OUTPUT" \
    --region "$REGION" "${PROFILE_OPT[@]}")
qid=$(echo "$res" | jq -r '.QueryExecutionId')
wait_for_query "$qid"

# Capture CTAS manifest of created files to avoid S3 List permissions in metadata step
CTAS_DETAILS=$(run_aws athena get-query-execution --query-execution-id "$qid" --region "$REGION" "${PROFILE_OPT[@]}")
MANIFEST_URI=$(echo "$CTAS_DETAILS" | jq -r '.QueryExecution.Statistics.DataManifestLocation // empty')
if [ -n "$MANIFEST_URI" ] && [ "$MANIFEST_URI" != "null" ]; then
    log "CTAS manifest reported by Athena: $MANIFEST_URI (will not read from container)"
else
    log "No CTAS manifest reported by Athena"
fi

########## 5. Rename CTAS single output to stable name in S3 (no local consolidation) ##########
# Determine created object from CTAS manifest
SINGLE_NAME_BASENAME=${OUTPUT_NAME:-$(basename "$SOURCE_PREFIX")}
SINGLE_NAME="${SINGLE_NAME_BASENAME}_0.parquet"
CTAS_FILE_S3=""
if [ -n "$MANIFEST_URI" ] && [ "$MANIFEST_URI" != "null" ]; then
  log "Downloading CTAS manifest to parse created object"
  manifest_csv=$(run_aws s3 cp "$MANIFEST_URI" - --region "$REGION" "${PROFILE_OPT[@]}")
  # Extract first s3://... token from second line; fallback to first column
  CTAS_FILE_S3=$(echo "$manifest_csv" | tail -n +2 | head -n 1 | awk -F, '{
    for (i=1;i<=NF;i++){ if ($i ~ /^s3:\/\//){ gsub(/\"/,"",$i); print $i; exit } }
    gsub(/\"/,"",$1); print $1
  }')
fi

if [ -z "$CTAS_FILE_S3" ] || [ "$CTAS_FILE_S3" = "null" ]; then
  log "CTAS manifest unavailable or unparsable; falling back to s3 listing"
  listing=$(run_aws s3 ls "s3://${BUCKET}/${STAGING_PREFIX}/" --recursive --region "$REGION" "${PROFILE_OPT[@]}")
  first_key=$(echo "$listing" | awk '{print $4}' | head -n 1)
  if [ -n "$first_key" ]; then
    CTAS_FILE_S3="s3://$BUCKET/$first_key"
  fi
fi

if [ -z "$CTAS_FILE_S3" ]; then
  log "Failed to locate CTAS output object in s3://${BUCKET}/${PARQUET_PREFIX%/}/"
  exit 1
fi

log "Moving CTAS object $CTAS_FILE_S3 to s3://${BUCKET}/${ASSETS_PREFIX}/$SINGLE_NAME"
run_aws s3 mv "$CTAS_FILE_S3" "s3://${BUCKET}/${ASSETS_PREFIX}/$SINGLE_NAME" --region "$REGION" "${PROFILE_OPT[@]}"

# 6. Add GeoParquet metadata to the single Parquet file in-place
log "Annotating GeoParquet metadata on $SINGLE_NAME"
LOCAL_GP_DIR="${PWD}/.geoparquet_tmp_$(date +%s)_$$"
mkdir -p "$LOCAL_GP_DIR"
run_aws s3 cp "s3://${BUCKET}/${ASSETS_PREFIX}/$SINGLE_NAME" "$LOCAL_GP_DIR/$SINGLE_NAME" --region "$REGION" "${PROFILE_OPT[@]}"
if ! docker run --rm \
  -v "${PWD}":/work \
  -v "$LOCAL_GP_DIR":/data \
  -w /work python:3.11-slim bash -lc \
  "set -euo pipefail; pip install --no-cache-dir pyarrow shapely >/dev/null && \
   python scripts/add_geoparquet_metadata.py /data"; then
  log "GeoParquet annotation failed"
  exit 1
fi

# Verify GeoParquet metadata locally before uploading
log "Verifying GeoParquet metadata on $SINGLE_NAME locally"
if ! docker run --rm \
  -v "${PWD}":/work \
  -v "$LOCAL_GP_DIR":/data \
  -w /work python:3.11-slim bash -lc \
  "set -euo pipefail; pip install --no-cache-dir pyarrow >/dev/null && python scripts/verify_geoparquet_metadata.py /data/$SINGLE_NAME"; then
  log "GeoParquet verification failed"
  exit 1
fi
run_aws s3 cp "$LOCAL_GP_DIR/$SINGLE_NAME" "s3://${BUCKET}/${ASSETS_PREFIX}/$SINGLE_NAME" --region "$REGION" "${PROFILE_OPT[@]}"
log "Cleaning staging prefix s3://${BUCKET}/${STAGING_PREFIX}/"
run_aws s3 rm "s3://${BUCKET}/${STAGING_PREFIX}/" --recursive --region "$REGION" "${PROFILE_OPT[@]}"

# Ensure Athena table location points to assets/ to avoid scanning non-Parquet JSON
log "Updating Athena table location to s3://${BUCKET}/${ASSETS_PREFIX}/"
SQL_ALTER_LOC="ALTER TABLE ${DATABASE}.${PARQUET_TABLE} SET LOCATION 's3://${BUCKET}/${ASSETS_PREFIX}/';"
res=$(run_aws athena start-query-execution \
    --query-string "$SQL_ALTER_LOC" \
    --result-configuration "OutputLocation=$ATHENA_OUTPUT" \
    --region "$REGION" "${PROFILE_OPT[@]}")
qid=$(echo "$res" | jq -r '.QueryExecutionId')
wait_for_query "$qid"
rm -rf "$LOCAL_GP_DIR"

log "Athena ingestion completed successfully."

# 6. Show first 10 rows of the Parquet table
log "Showing the first 10 rows of ${DATABASE}.${PARQUET_TABLE}"
SQL_SAMPLE="SELECT * FROM ${DATABASE}.${PARQUET_TABLE} LIMIT 10;"
res=$(run_aws athena start-query-execution \
    --query-string "$SQL_SAMPLE" \
    --result-configuration "OutputLocation=$ATHENA_OUTPUT" \
    --region "$REGION" "${PROFILE_OPT[@]}")
qid=$(echo "$res" | jq -r '.QueryExecutionId')
wait_for_query "$qid"
# Fetch results in JSON
raw_json=$(aws athena get-query-results \
    --query-execution-id "$qid" \
    --region "$REGION" "${PROFILE_OPT[@]}")
# Convert JSON to CSV using jq
csv=$(echo "$raw_json" | jq -r '.ResultSet.Rows[] | [.Data[].VarCharValue] | @csv')
# Append CSV to log without timestamps
echo "$csv" >> "$LOG_FILE"
# Print CSV to console
echo "$csv"

# 7. Cleanup: drop temporary CSV external table now that CTAS is done
log "Dropping temporary CSV external table ${DATABASE}.${CSV_TABLE}"
SQL_DROP_CSV_FINAL="DROP TABLE IF EXISTS ${DATABASE}.${CSV_TABLE};"
res=$(run_aws athena start-query-execution \
    --query-string "$SQL_DROP_CSV_FINAL" \
    --result-configuration "OutputLocation=$ATHENA_OUTPUT" \
    --region "$REGION" "${PROFILE_OPT[@]}")
qid=$(echo "$res" | jq -r '.QueryExecutionId')
wait_for_query "$qid"

########## 8. Prepare local STAC workspace and sync assets ##########

########## 9. Sync assets locally y generar STAC en una carpeta dedicada ##########
# Derive a collection id from the parquet prefix (replace slashes with dashes)
COLLECTION_ID=$(echo "${PARQUET_PREFIX%/}" | tr '/' '-')
LOCAL_STAC_DIR=".stac/${COLLECTION_ID}"
LOCAL_ASSETS_DIR="${LOCAL_STAC_DIR}/assets"
LOCAL_ITEMS_DIR="${LOCAL_STAC_DIR}/items"
LOCAL_COLLECTION_JSON="${LOCAL_STAC_DIR}/collection.json"

mkdir -p "$LOCAL_ASSETS_DIR" "$LOCAL_ITEMS_DIR"
log "Syncing assets from s3://${BUCKET}/${ASSETS_PREFIX}/ to ${LOCAL_ASSETS_DIR}"
run_aws s3 sync "s3://${BUCKET}/${ASSETS_PREFIX}/" "$LOCAL_ASSETS_DIR/" --region "$REGION" "${PROFILE_OPT[@]}"

COLLECTION_TITLE="PdE Buoys: ${PARQUET_TABLE}"
COLLECTION_DESC="GeoParquet time-series for PdE buoys."

log "Generating STAC locally under ${LOCAL_STAC_DIR}"

# Optional mounts and args for extra STAC properties
EXTRA_DOCKER_MOUNTS=()
STAC_ARGS_STR=""
if [ -n "$STAC_ITEM_PROPS_JSON" ]; then
  ABS_ITEM_PROPS=$(resolve_path_portable "$STAC_ITEM_PROPS_JSON")
  EXTRA_DOCKER_MOUNTS+=( -v "$ABS_ITEM_PROPS":/tmp/item_props.json:ro )
  STAC_ARGS_STR+=" --item-properties /tmp/item_props.json"
fi
if [ -n "$STAC_COLLECTION_PROPS_JSON" ]; then
  ABS_COLL_PROPS=$(resolve_path_portable "$STAC_COLLECTION_PROPS_JSON")
  EXTRA_DOCKER_MOUNTS+=( -v "$ABS_COLL_PROPS":/tmp/collection_props.json:ro )
  STAC_ARGS_STR+=" --collection-properties /tmp/collection_props.json"
fi

if ! docker run --rm \
  -v "${PWD}":/work \
  "${EXTRA_DOCKER_MOUNTS[@]}" \
  -w /work python:3.11-slim bash -lc \
  "set -euo pipefail; pip install --no-cache-dir pyarrow shapely >/dev/null && \
   mkdir -p '${LOCAL_STAC_DIR}' '${LOCAL_ASSETS_DIR}' '${LOCAL_ITEMS_DIR}' && \
   cd '${LOCAL_STAC_DIR}' && \
   python /work/scripts/generate_stac_catalog.py \
     --assets-dir 'assets' \
     --items-dir 'items' \
     --collection-id '${COLLECTION_ID}' \
     --title '${COLLECTION_TITLE}' \
     --description '${COLLECTION_DESC}' \
     --lon ${LON} \
     --lat ${LAT}${STAC_ARGS_STR}"; then
  log "STAC generation failed"
  exit 1
fi

########## 10. Sync STAC catalog y assets de vuelta a S3 ##########
log "Syncing ${LOCAL_ITEMS_DIR}/ to s3://${BUCKET}/${PARQUET_PREFIX%/}/items/"
run_aws s3 sync "$LOCAL_ITEMS_DIR/" "s3://${BUCKET}/${PARQUET_PREFIX%/}/items/" --region "$REGION" "${PROFILE_OPT[@]}"
log "Uploading ${LOCAL_COLLECTION_JSON} to s3://${BUCKET}/${PARQUET_PREFIX%/}/collection.json"
run_aws s3 cp "$LOCAL_COLLECTION_JSON" "s3://${BUCKET}/${PARQUET_PREFIX%/}/collection.json" --region "$REGION" "${PROFILE_OPT[@]}"
log "Syncing Parquet assets back to s3://${BUCKET}/${ASSETS_PREFIX}/"
# Only upload Parquet assets to avoid non-Parquet artifacts in Athena location
run_aws s3 sync "$LOCAL_ASSETS_DIR/" "s3://${BUCKET}/${ASSETS_PREFIX}/" \
  --exclude "*" --include "*.parquet" --region "$REGION" "${PROFILE_OPT[@]}"

log "STAC catalog generation and sync completed."
