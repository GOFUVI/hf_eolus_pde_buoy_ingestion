# HF-EOLUS Puertos del Estado Buoy Ingestion Pipeline

## Overview

This repository provides a **pipeline for ingesting ocean buoy observations** from the Puertos del Estado (PdE) network into a cloud-optimized, analysis-ready format. The pipeline converts the raw buoy data (downloaded via the PdE **Portus** portal) into a consolidated per-buoy **GeoParquet** file (one Parquet per buoy, even if multiple CSV source files exist for that buoy), and generates a corresponding **STAC** (SpatioTemporal Asset Catalog) to describe the data. By leveraging open standards, the output is easy to query (e.g. with SQL or Pandas) and simple to discover and share across platforms [1][] [2][].

This repository focuses on **wind observations** from PdE buoys (wind speed and wind direction). These time-series are stored in an **OGC GeoParquet v1.1** file — an Apache Parquet file with embedded geospatial metadata. GeoParquet extends Parquet to handle vector geospatial data, storing geometry columns (here, each buoy's fixed location as a point) and coordinate reference system info within the file's metadata [1][]. This ensures the Parquet files are **self-describing**: any tool that supports Parquet can read the data and understand the spatial context (latitude/longitude coordinates) without custom parsing. Additionally, using Parquet yields high compression and fast scanning of large time-series — only needed columns are read, and queries can be vectorized for speed [1][]. In short, the buoy wind data are encoded in a **compact binary format** that is efficient for big-data analytics and cloud storage.

Alongside the data, the pipeline creates a **STAC static catalog** for metadata. STAC provides a standard, machine-readable catalog structure for geospatial assets, making the dataset searchable and interoperable [2][]. In this pipeline, each buoy's dataset is described by a STAC **Collection** (with appropriate metadata like spatial extent — the buoy location — and temporal range) and one or more STAC **Items** representing the data files. Each STAC Item references the GeoParquet asset for that buoy and includes the necessary metadata (asset geometry, time span, data schema, etc.). The STAC metadata adheres to the core STAC specification and uses the STAC **Table Extension** to describe the columns of the Parquet file (so consumers know the schema and data types). This combination of **GeoParquet + STAC** means the buoy observations are **FAIR-compliant** — easy to Find, Access, Interoperate, and Reuse using common geospatial tools [3][].

In summary, the pipeline automates the transformation of raw PdE buoy measurements into an **analysis-ready data lake** format. Scientists can load decades of buoy data in seconds using Python/GeoPandas, R, or SQL engines (e.g. AWS Athena, DuckDB), and can discover or subset the data via the STAC catalog. The approach avoids proprietary or ad-hoc formats by using **open standards**: GeoParquet for efficient storage, and STAC for rich metadata. This makes it straightforward to integrate PdE buoy data into cloud workflows or multi-source analyses alongside other HF-EOLUS datasets.

## Requirements

Before using the pipeline, ensure you have the following:

-   **Operating System:** A Unix-like environment is required (the main script is a Bash shell script using UNIX utilities). Linux is recommended. macOS should work if Bash, Docker, and required tools are installed (on macOS, consider using Homebrew to install GNU coreutils if needed). Windows users can run the pipeline via WSL2 (Windows Subsystem for Linux) or another POSIX-compatible environment.

-   **Docker:** The pipeline uses Docker to run helper tools in isolated environments. Make sure Docker is installed and the daemon is running. The ingestion script will automatically pull and run lightweight Python Docker images (e.g. `python:3.11-slim`) to perform certain tasks (such as adding metadata and generating STAC). No manual Docker commands are needed by the user, but having Docker set up is mandatory.

-   **AWS CLI:** You need the Amazon Web Services CLI installed and configured. The pipeline uses AWS services (S3 and Athena) to process the data. Install the AWS CLI and configure a profile with your AWS credentials (access key, secret, region) that has permission to read/write S3 and to run Athena queries. Test that `aws s3 ls` and `aws athena` commands work for your setup. By default the script uses the AWS CLI **default** profile, but you can specify a profile name with `--profile` (see Usage below).

-   **AWS S3 Bucket & Athena Access:** An S3 bucket is required to host the data during processing. You will upload the raw buoy data (CSV files) to a bucket, and the pipeline will write the Parquet and STAC outputs to that bucket as well. You should also have access to AWS Athena (with an output results location, either in the same bucket or another) to run SQL queries. Athena will be used under the hood to convert CSVs to Parquet in a scalable way. Ensure your AWS account has permissions for S3 and Athena, and that you know or can create an Athena workgroup/output location (the script can default to using `<your-bucket>/athena-query-results/` for query scratch data).

-   **Data from Puertos del Estado:** The pipeline does not directly download the buoy data from the Portus portal; you must obtain the data yourself first. You can go to [Portus (Puertos del Estado Oceanography)] and download the historical data for the buoy(s) of interest (for example, CSV files containing time-series wind measurements). The data may be organized by buoy and by year or month. Collect all the CSV files for the buoy you want to ingest. **Upload the CSV files to your S3 bucket**, under a common prefix (directory path). For instance, you might create `s3://<your-bucket>/pdedata/SILLEIRO/csv/` and put all CSV files for the *Cabo Silleiro* buoy in that folder. Take note of the S3 bucket name and prefix where you placed the files.

-   **Utilities:** The Bash script relies on a few standard command-line tools. Besides Docker and AWS CLI, it uses `jq` (a JSON processor) to handle Athena query outputs. Install **jq** (available via apt, brew, etc.) on your system. Standard Unix tools like `grep`, `awk`, `date`, `sleep` are assumed to be available (which is true on typical Linux distributions).

-   **Python or R libraries:** No direct installation of Python or R libraries is required on your host. All data processing is done via AWS Athena or within Docker containers. The containers will install Python packages (e.g. PyArrow, Shapely, PySTAC) as needed. However, if you prefer to interact with the output data on your local machine, you should have tools like Python (with pandas/pyarrow/geopandas) or R (with sf/arrow) to read the resulting Parquet files. This is optional for using the pipeline but useful for analysis afterwards.

*(Note: Internet access is needed to download Docker images on first run and for the AWS CLI to communicate with AWS. Ensure your machine can access Docker Hub and AWS endpoints.)*

## Installation

**1. Obtain the Code:** Download or clone this repository to your local system. If using Git:

    git clone https://github.com/GOFUVI/hf_eolus_pde_buoy_ingestion.git

If you are using a Zenodo archive (e.g., `hf_eolus_pde_buoy_ingestion-v1.0.zip`), download and extract it. You should end up with a directory (e.g. `hf_eolus_pde_buoy_ingestion/`) containing a `scripts/` folder with the pipeline scripts. The main script of interest is `ingest_PdE_buoys.sh` under `scripts/`.

**2. Prepare Your Environment:** Install the prerequisites listed above (Docker, AWS CLI, jq, etc.). Verify Docker is running (`docker info`), and that you can use AWS CLI (`aws sts get-caller-identity` to confirm credentials). Ensure your AWS profile is set up with the correct region (the script will use the profile's default region unless you specify `--region`). Place your AWS credentials in `~/.aws/credentials` and set the desired default region in `~/.aws/config`. Also, double-check that your S3 bucket is accessible and that the buoy CSV files are uploaded there.

**3. (Optional) Set Execution Permissions:** If needed, make the shell script executable. From the repository root directory:

    chmod +x scripts/*.sh

This step may not be necessary since you can always invoke the script with `bash scripts/ingest_PdE_buoys.sh`, but setting the execute bit allows you to run it directly as well.

You're now ready to run the ingestion pipeline on your buoy dataset.

## Usage

The ingestion workflow for PdE buoy data is essentially **one main step** (assuming you have already obtained and uploaded the raw data to S3). You will run the `ingest_PdE_buoys.sh` script to convert the CSVs to GeoParquet and generate the STAC catalog. This script will orchestrate Athena queries and Dockerized tools to produce the final outputs.

**General Command Structure:**

    bash scripts/ingest_PdE_buoys.sh --bucket <BUCKET> --source-prefix <PREFIX> --lon <LON> --lat <LAT> [options]

At minimum, you **must** provide four arguments: the S3 bucket name, the S3 prefix path, and the buoy's longitude and latitude. The script will exit with an error if these required options are missing [4][]. The `--bucket` and `--source-prefix` tell the pipeline where your input CSV files are stored. The `--lon` and `--lat` specify the buoy's geographic coordinates (in decimal degrees, WGS84). These coordinates will be used to embed the buoy's location into the Parquet file and STAC metadata.

Additional optional parameters let you customize the process (all have sensible defaults). For example, you can set `--database` to choose an Athena database name for the temporary and final tables (default is `buoys_data`), or use `--parquet-prefix` to control where the Parquet and STAC outputs will be written (default is `parquet/buoys` under the same bucket). If you are ingesting multiple different buoys, it's recommended to use distinct output prefixes or output names for each to avoid overlap in the S3 results. By default, the output Parquet file will be named after the last component of your source prefix (unless you override with `--output-name`). You can also supply `--profile` if your AWS CLI uses a profile name other than `default`, and `--region` if you need to override the AWS region. For advanced metadata, `--stac-item-properties-json` and `--stac-collection-properties-json` allow merging additional fields into the STAC Item and Collection (e.g., sensor details or buoy name), but these are optional. Run the script with `--help` to see a full list of options and defaults [4][].

**Input Data Expectations:** The script assumes that all CSV files in the `--source-prefix` correspond to **one buoy** (i.e., one location). Typically, you would organize your S3 folder by buoy. For example, if you have a buoy named "Cabo Silleiro", you might have all its yearly CSV files in `s3://my-bucket/pde_data/SILLEIRO/csv/`. Then you would run the ingestion for that buoy by pointing `--source-prefix` to `pde_data/SILLEIRO/csv/` and providing that buoy's coordinates. Repeat the process for other buoys as needed (changing the lon/lat and prefix each time).

**Example:** Suppose we want to ingest data for the **Cabo Silleiro** buoy (just an example buoy off the coast of Galicia). We have uploaded its CSV files to `s3://marine-data-bucket/pde_buoys/SILLEIRO/csv/`, and we know the buoy's location is roughly 42.12° N, 9.43° W. Using the AWS default profile and wanting to use the default output locations, we can run:

    bash scripts/ingest_PdE_buoys.sh \
      --bucket marine-data-bucket \
      --source-prefix pde_buoys/SILLEIRO/csv/ \
      --lon -9.43 \
      --lat 42.12

This command will launch the ingestion. Behind the scenes, the script will: create an Athena database (if not already), define an external table for the CSV data, and then run an Athena **CTAS (Create Table As Select)** query to convert all the CSV records into a new Parquet table. The longitude and latitude we provided are used to add a geometry column (point) for each record. The resulting Parquet file(s) are stored in S3 (under `s3://marine-data-bucket/parquet/buoys/` by default, or under your custom `--parquet-prefix` if provided). The script then downloads the Parquet file locally (temporarily) to embed the required GeoParquet metadata (such as the coordinate reference system and geometry encoding) and to verify it complies with the GeoParquet spec [4][]. The updated Parquet is uploaded back to S3 to a final "assets" location. Next, the Athena table is pointed to the Parquet data, and the temporary CSV table is dropped to clean up. At this stage, the **buoy data has been ingested into a Parquet dataset** on S3, and an Athena table (named `buoys_parquet` by default) is available for querying the data via SQL.

After the data conversion, the script proceeds to generate the **STAC catalog**. It syncs all Parquet assets under the `assets/` folder for the chosen `--parquet-prefix` and produces a single STAC Collection JSON plus one STAC Item per Parquet asset (i.e., typically one Item per buoy). This is done by running a Python routine (in a Docker container) that scans each Parquet file and creates the catalog structure [4][]. Each STAC Item includes the buoy's geo-location (the same lon/lat embedded in the file, as a geometry point) and temporal extent (covering the first to last timestamp in that file). Items link to their Parquet file as an asset and use the STAC Table Extension to describe the columns. The STAC Collection provides an overview of the entire set of assets under the prefix (spatial extent across items, temporal range, description, license, etc., which you can augment via the `--stac-collection-properties-json` if needed). By default, the collection ID and title are derived from your Parquet prefix or table name (e.g., "PdE Buoys: buoys_parquet"). The script writes the STAC catalog to a local folder (`.stac/<collection-id>/`) and then syncs it to S3 as well [4][]. On S3, you will find a `collection.json` and an `items/` folder next to your Parquet `assets/` folder. This constitutes a self-contained static STAC catalog for all buoys ingested under that prefix.

**Output:** Once the script completes, you will see a message indicating success. It will also print out a few sample rows from the new Parquet/Athena table (by default it selects 10 rows to show in the console, so you can visually verify the data format). The final data and metadata are organized in your S3 bucket as follows (assuming defaults):

-   **Parquet data files:** `s3://marine-data-bucket/parquet/buoys/assets/` -- This contains the consolidated Parquet file(s), typically one `<buoyname>.parquet` per buoy ingested (the script renames the Athena CTAS output to a stable name under `assets/`).

-   **STAC Catalog:** `s3://marine-data-bucket/parquet/buoys/collection.json` and `.../items/` -- The STAC Collection JSON at this path describes the full set of Parquet assets under the prefix, and the `items/` directory contains one STAC Item per Parquet (typically, one per buoy). Re-running the ingestion for additional buoys using the same `--parquet-prefix` adds new Parquet files under `assets/` and regenerates the catalog so that previously processed buoys remain included alongside the new ones. Each item's `assets` entry points to its Parquet file in the assets folder. The STAC metadata includes the buoy's coordinates and the time range of the data, enabling spatial/temporal search.

-   **Athena table:** The script creates (or uses) an Athena database (default `buoys_data`) and within it a table (default `buoys_parquet`) that is an external table pointing to the Parquet data. You can go to the AWS Athena console, switch to the specified database, and run queries like `SELECT * FROM buoys_parquet LIMIT 20;` to see the data. You can also integrate this table with AWS QuickSight or other analytics tools, or query it using Python libraries (e.g., via `boto3` or AWS Athena ODBC/JDBC drivers).

-   **Local copy of STAC:** In the repository directory, the script leaves a copy of the generated STAC catalog under `.stac/<collection-id>/`. This is convenient for quickly examining the catalog or for using tools like [stac-browser] by pointing it to the local files. It contains the same `collection.json`, `items/`, and asset files (note: the Parquet asset file was not kept locally by default, it's in S3; the local `assets/` folder may be empty or only contain metadata files, since the Parquet was synced then removed to save space).

You can now use **PySTAC or other STAC clients** to read the catalog. For example, using PySTAC in Python, you could load the collection and items from the S3 URLs or local files and inspect the metadata. The Parquet file can be read with any Parquet/Arrow reader (Python's pandas or pyarrow, R's arrow package, etc.) and will come with proper geospatial metadata. If using `geopandas`, you can read it and it will recognize the geometry column automatically (thanks to the embedded CRS and geometry encoding). Alternatively, since the pipeline registered the data in Athena, you can perform SQL queries serverlessly. For instance, you might calculate long-term wind speed statistics, or extract a date range of interest using Athena, without having to download the entire dataset.

## Note on Athena CTAS Producing Multiple Files

-   **CTAS may emit many files:** Athena’s CTAS does not guarantee a single output file; it can produce multiple Parquet objects in the staging location depending on data size and execution.
-   **Current behavior in this pipeline:** The script picks a single produced object (via the Athena manifest when available, or by listing) and moves it to `assets/<output-name>.parquet`, then cleans up the staging folder. If CTAS produced multiple files, only the first one is kept; the rest are removed with the staging cleanup.
-   **Implications:** Data contained in additional CTAS files would be discarded by the current script. For small-to-moderate single-buoy datasets this typically results in a single Parquet. If you hit multiple outputs, consider reducing the input size per run, or we can extend the script to consolidate multiple Parquet parts (e.g., merge locally or register all parts under `assets/`).

## Workflow Example

To illustrate a typical workflow for a scientist using this pipeline:

1.  **Data Acquisition:** The researcher visits the Puertos del Estado **Portus** site and downloads historical wind data for a particular station (say, a deep-water buoy). They obtain CSV files for each month or year of measurements. For example, files like `SILLEIRO_2020.csv`, `SILLEIRO_2021.csv`, etc., containing columns such as timestamp, wind speed, wind direction, and wind gust, along with other metadata measured by that buoy.

2.  **Uploading to S3:** The researcher uploads these CSV files to their S3 bucket (using AWS CLI `aws s3 cp` or AWS Console). All files go into a directory corresponding to that buoy. For instance: `s3://marine-data-bucket/pde_buoys/SILLEIRO/csv/` now contains all the CSV files for Cabo Silleiro buoy.

3.  **Running the Ingestion:** The researcher runs the pipeline script for that buoy:

<!-- -->

    cd hf_eolus_pde_buoy_ingestion/
    bash scripts/ingest_PdE_buoys.sh \
         --bucket marine-data-bucket \
         --source-prefix pde_buoys/SILLEIRO/csv/ \
         --lon -9.43 --lat 42.12 \
         --profile default

They monitor the console output. The script creates Athena tables, runs the conversion query (this might take a couple of minutes depending on data size), and prints progress logs. They see logs indicating that Parquet metadata was added and verified, then that STAC generation succeeded. Finally, they see a few CSV lines of sample output (with columns like `timestamp, wind_speed, wind_direction, wind_gust, ..., geometry` in WKT or similar) printed to confirm the content.

1.  **Verifying Outputs:** The researcher goes to S3 (via AWS CLI or console) and checks `s3://marine-data-bucket/parquet/buoys/`. They find a new folder `assets/` containing `SILLEIRO.parquet` (for example) and the STAC files (`collection.json` and an `items/` folder with `SILLEIRO_item.json`). If they open the STAC collection JSON, they see metadata such as the geographic extent (which should be the buoy's coordinates repeated as a point), the temporal range (e.g., 2020-2021), and links to the item. The item JSON contains a link to the Parquet file and a geometry (Point) for the buoy location, plus properties like the start and end datetime of the data and perhaps some properties derived from the data (e.g., station name if provided via extra properties).

2.  **Using the Data:** Now the buoy data is ready for analysis. The researcher can query it in Athena, for instance:

<!-- -->

    SELECT date_trunc('month', timestamp) AS month,
           avg(hs) AS avg_hs, max(hs) AS max_hs
    FROM buoys_data.buoys_parquet
    WHERE timestamp >= date '2020-01-01' AND timestamp < date '2022-01-01'
    GROUP BY 1;

This might return the monthly average and max wind speed for 2020–2021. They could also load the Parquet file into a Pandas DataFrame using S3 links (with `s3fs` and pyarrow) or into a GeoDataFrame with GeoPandas. The data being in Parquet means it's fairly efficient to work with even if the dataset has millions of records.

On the metadata side, the researcher could load the STAC catalog in a STAC browser or via code to integrate with other datasets. For example, they might have a STAC catalog of model data or satellite data and now can include the buoy catalog, enabling cross-discovery of data by space and time.

1.  **Repeat as Needed:** If the project involves multiple buoys, the researcher can run the script for each buoy. It's wise to change the `--parquet-table` or output prefix for each run so each buoy's data is isolated (otherwise, using the same defaults will overwrite or mix data). For example, they might run with `--parquet-prefix parquet/buoys/silleiro` for the Silleiro buoy and `--parquet-prefix parquet/buoys/vizcaya` for another buoy, so that each buoy gets its own sub-catalog and Parquet folder. They could also combine data, but typically one catalog per buoy is logical. All these catalogs could be merged under a top-level catalog if desired (that is beyond the scope here but straightforward with STAC).

Through this pipeline, **PdE buoy data becomes readily accessible for analysis**. Rather than dealing with dozens of CSV files per buoy, the scientist now has a single optimized Parquet file (with ~75–90% size reduction and much faster IO) [1][] and a rich metadata record. This aligns with the HF-EOLUS project's goals of standardizing data handling: using columnar storage and cloud-native formats for scalability, and describing datasets with community standards (OGC & STAC) for interoperability. Future users can retrieve these Zenodo-published Parquet files or STAC catalogs and immediately plug them into their workflows (e.g., open in QGIS, run statistical analysis in Python, or integrate into a web map), without worrying about format conversion or ambiguous metadata.

## Additional Notes

-   **GeoParquet Compliance:** The Parquet files produced include a top-level `geo` metadata object conforming to the GeoParquet v1.1.0 spec. This metadata records the primary geometry column name (in this case, likely `"geometry"`), the geometry type (`Point` for buoys), the CRS (EPSG:4326 WGS84 lat/lon), bounding box, and other details as per the spec [1][]. The script uses a helper (`add_geoparquet_metadata.py`) to ensure this is correctly set. A verification step (`verify_geoparquet_metadata.py`) checks that the metadata is present and correct. This means the Parquet can be read by any GeoParquet-aware system, and geometry will be recognized. If you open the Parquet with `pyarrow` or `pandas`, you'll see regular columns for each variable and likely a binary column for geometry (WKB format). Geo-enabled libraries will interpret that binary as a geometry if they check the metadata. (For convenience, the pipeline also keeps the explicit `lon` and `lat` columns in the Parquet schema, so you can use those directly too.)

-   **STAC Details:** The STAC Collection and Items follow STAC **1.0.0/1.1.0** structure. The Collection JSON contains top-level metadata like title, description, provider (you can edit these by supplying a JSON with `--stac-collection-properties-json` if you want to add citations or attribution). By default, the collection description is a generic "GeoParquet time-series for PdE buoys." --- you may want to customize it. The spatial extent is a `[minLon, minLat, maxLon, maxLat]` of the buoy location (which will be identical min=max for a single point). The temporal extent covers the range of timestamps in the data. Each Item represents a subset of data; in this pipeline, typically one item represents the entire buoy dataset (since it's all one Parquet file). The Item's geometry and bbox are the buoy point as well. The Item properties include `start_datetime` and `end_datetime` (for the time range). The asset is the Parquet file with keys `href` (the S3 path or relative path) and `type` (e.g. `"application/x-parquet"`), and has fields from the Table Extension (listing column names, types, etc.). If you included any additional JSON properties (e.g., buoy name, deployment info) via `--stac-item-properties-json`, those will appear in the Item's properties. The resulting STAC catalog can be used with static catalog viewers or indexed by STAC search engines, allowing others to find the buoy data by querying for location or date.

-   **Error Handling and Logs:** The script writes a log file (`ingest_PdE_buoys.log`) capturing all steps. If something goes wrong (e.g., Athena query fails, Docker issues, etc.), the script will attempt to log an error and exit. Common issues might be misconfigured AWS credentials, incorrect bucket/prefix (no files found), or forgetting to install Docker. Check the log for details if it fails. The Athena queries have a timeout loop but usually they complete within a minute for moderately sized data. Very large datasets (many millions of rows) might take longer or produce multiple Parquet output files; Athena will handle it, but you should have enough AWS resource limits and monitor the cost (Athena charges by data scanned -- converting CSV to Parquet will scan the entire CSV data, which is typically a few GB at most for buoy archives, but be aware).

-   **Performance:** Using Athena for conversion is quite fast and scalable. The heavy lifting of parsing CSV is done by Athena in the cloud. The intermediate data scanned is logged; e.g., if your CSV total 500 MB, Athena might scan that to produce a Parquet of, say, 100 MB. The subsequent Docker steps (adding metadata) involve downloading that Parquet (100 MB) to local, modifying it, and re-uploading -- this is I/O you should account for but it's usually quick on a decent connection. The STAC generation is very lightweight (writing a couple of small JSON files). Overall, the end-to-end run for one buoy might take on the order of a few minutes.

-   **Extensibility:** Although designed for Puertos del Estado buoy data, this pipeline could ingest any similar time-series point data with minimal changes. If your CSV schema is different, you might need to adjust how Athena creates the table (currently the script targets PdE wind variables) and update the STAC/column metadata accordingly. The script could be extended to loop over multiple buoys automatically or to handle real-time incremental updates (for instance, ingest latest data regularly). However, the current version is focused on static bulk ingestion for archival data and on wind observations; supporting other variables (e.g., waves) would require adapting the schema and STAC properties.

## Column Requirements (PdE) and Subset Utility

For `scripts/ingest_PdE_buoys.sh` to work correctly in Athena, the files under `--source-prefix` must meet these format and column requirements:

- Delimiter: tab (`\t`). The external table is created with `FIELDS TERMINATED BY '\t'`.
- Headers: the first 2 lines are skipped (`skip.header.line.count=2`).
  - Line 1: may be an informational line without separators (e.g., `Valor nulo: -9999.9`).
  - Line 2: column header line (or a second line to skip).
- Required columns and order (exactly 3):
  1. `timestamp_str`: datetime in the format `YYYY MM DD HH` (e.g., `2021 02 01 03`).
  2. `wind_speed_str`: average wind speed in m/s.
  3. `wind_direction_str`: wind direction in degrees (0=N, 90=E).

For full PdE CSV exports (Portus), the typical mapping is:

- Column 1 → `Fecha (GMT)` → `timestamp_str`
- Column 19 → `Velocidad media del viento(m/s)` → `wind_speed_str`
- Column 20 → `Direc. de proced. del Viento(0=N,90=E)` → `wind_direction_str`

`Canal de obtención de los datos` is not required for ingestion; use only the 3 columns above. To avoid parsing ambiguities, we recommend the final file contain only those 3 columns in that order, separated by tabs.

### Prepare the file with `scripts/subset_buoy_columns.sh`

If your original CSV does not meet these requirements (column order or count), create a subset from the PdE CSV while preserving the source format:

```bash
scripts/subset_buoy_columns.sh <input.csv> "1,19,20" <output.csv>
```

Notes:

- The utility preserves the original separator. Ingestion requires tabs: if your subset is not `\t`-separated, convert it to TSV before uploading to S3. For example, if the subset uses `;`:

  ```bash
  # Keep the first line intact and replace ';' with tabs from the second line onward
  sed -E '1p;2,$s/;/\t/g' <output.csv> > <output.tsv>
  ```

- Ensure there are two initial lines to skip (informational + header). If your source has only one header line, either change `skip.header.line.count` to `1` in `scripts/ingest_PdE_buoys.sh` or prepend an informational first line.

## Conclusion

The HF-EOLUS PdE Buoy Ingestion Pipeline allows oceanographers and other scientists to convert raw buoy observations into a modern data format with **one command**. By packaging decades of wind measurements into a single geospatial Parquet file and a STAC metadata catalog, it becomes much easier to perform large-scale analyses and to integrate buoy data with other datasets (like model outputs, satellite data, or HF radar readings). This pipeline is part of a broader effort in HF-EOLUS to adopt cloud-native geospatial practices for marine data. We encourage users to refer to the accompanying **HF-EOLUS GeoParquet & STAC specification repository** for detailed documentation of the data standards [3][], and to use these tools to advance collaborative research.

## Acknowledgements

This work has been funded by the HF-EOLUS project (TED2021-129551B-I00), financed by MICIU/AEI /10.13039/501100011033 and by the European Union NextGenerationEU/PRTR - BDNS 598843 - Component 17 - Investment I3. Members of the Marine Research Centre (CIM) of the University of Vigo have participated in the development of this repository. We thank Puertos del Estado for making the buoy data publicly available, and the open-source community for tools like Parquet, STAC, AWS Athena, and Docker that enable workflows like this.



## Disclaimer

This software is provided "as is", without warranty of any kind, express or implied, including but not limited to the warranties of merchantability, fitness for a particular purpose, and noninfringement. In no event shall the authors or copyright holders be liable for any claim, damages, or other liability, whether in an action of contract, tort, or otherwise, arising from, out of, or in connection with the software or the use or other dealings in the software. Users should verify outputs for their specific use cases.

# References


[1]: https://github.com/GOFUVI/hf_eouls_geoparquet_stac_specs/blob/HEAD/geoparquet_specs.md
[2]: https://stacspec.org/
[3]: https://github.com/GOFUVI/hf_eouls_geoparquet_stac_specs/blob/HEAD/README.md
[4]: https://github.com/GOFUVI/hf_eolus_pde_buoy_ingestion/blob/HEAD/scripts/ingest_PdE_buoys.sh

[Portus (Puertos del Estado Oceanography)]: https://portus.puertos.es
[stac-browser]: https://github.com/radiantearth/stac-browser

---
<p align="center">
  <a href="https://next-generation-eu.europa.eu/">
    <img src="logos/EN_Funded_by_the_European_Union_RGB_POS.png" alt="Funded by the European Union" height="80"/>
  </a>
  <a href="https://planderecuperacion.gob.es/">
    <img src="logos/LOGO%20COLOR.png" alt="Logo Color" height="80"/>
  </a>
  <a href="https://www.aei.gob.es/">
    <img src="logos/logo_aei.png" alt="AEI Logo" height="80"/>
  </a>
  <a href="https://www.ciencia.gob.es/">
    <img src="logos/MCIU_header.svg" alt="MCIU Header" height="80"/>
  </a>
  <a href="https://cim.uvigo.gal">
    <img src="logos/Logotipo_CIM_original.png" alt="CIM logo" height="80"/>
  </a>
  <a href="https://www.iim.csic.es/">
    <img src="logos/IIM.svg" alt="IIM logo" height="80"/>
  </a>

  
</p>
