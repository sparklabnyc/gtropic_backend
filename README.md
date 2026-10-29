# gtropic backend <img src="man/figures/draft_symbol.jpeg" align="right" width="170" alt="" />
![Docker](https://img.shields.io/badge/docker-29.4.0-blue?logo=docker&logoColor=white)
![R](https://img.shields.io/badge/R-4.5.3-blue?logo=r&logoColor=white)
![Python](https://img.shields.io/badge/python-3.12.3-blue?logo=python&logoColor=white)

This code repository automatically & continuously maintains the G-TROPIC dataset: global tropical storm exposure data at ADM2-level resolution for all storms from 1980 to the present, published to the Harvard Dataverse.

## Installation and setup

In order to run the G-TROPIC backend pipeline locally, follow the below steps:

### 1. Set up Docker Desktop

Download the [Docker Desktop](https://www.docker.com) application if you don't already have it.[^1]

[^1]: When downloading Docker Desktop for the first time: open the application, accept the defaults, and skip signing in if prompted (there is no need to make an account). This pipeline is run using Docker version 29.4.0, build 9d7ad9f.

Launch the Docker Desktop application, open Settings, click on the "Resources" tab, and set "CPU limit" to 16, and "Memory Limit" to 64GB. Leave all other settings at their defaults. Click the "Apply & restart" button. Quit and re-open the Docker Desktop app.

### 2. Clone the gtropic backend repository

Open a new terminal (it's important that it's new so it has the updated Docker settings from the above step). Clone this repository and `cd` into it with:
```bash
git clone https://github.com/sparklabnyc/gtropic_backend
cd gtropic_backend
```

### 3. Set up needed API secrets

The gtropic pipeline currently relies on three "secret" files containing private API keys and credentials:
- `dataverse_config.json`: which will contain the [Harvard Dataverse](https://dataverse.harvard.edu) API key needed to upload gtropic generated data to the Harvard Dataverse repository;
- `.cdsapirc`: which will contain the [Climate Data Store](https://cds.climate.copernicus.eu/how-to-api) API key needed to download era5 precipitation data; and
- `smtp_config.json`: which will contain SMTP credentials and a list of maintainer email addresses used to send a notification email when a pipeline run succeeds or fails.

> [!CAUTION]
> Files containing private API keys such as these must never be committed to the public GitHub repo, nor should they be naively copied into Docker images.

In order to protect these secrets, create a local gtropic secrets directory by running:
```bash
mkdir -p "$HOME/.config/gtropic/secrets/"
```
We provide templates for the three needed files that can be copied into the secrets directory with:
```bash
cp dataverse_config_template.json "$HOME/.config/gtropic/secrets/dataverse_config.json"
cp .cdsapirc_template "$HOME/.config/gtropic/secrets/.cdsapirc"
cp smtp_config_template.json "$HOME/.config/gtropic/secrets/smtp_config.json"
```
The copies living in the secrets directory can then be manually edited to include their respective API keys and credentials. For `smtp_config.json`, set `smtp_host`/`smtp_port` to your SMTP relay (e.g. Gmail's `smtp.gmail.com:587` with an [app password](https://myaccount.google.com/apppasswords)), `smtp_username`/`smtp_password` to the sending account's credentials, `from_address` to the sending address, and `recipients` to the list of maintainer emails that should receive run notifications. These runtime secret files are mounted into the Docker container at run time.[^2]

[^2]: The container entrypoint copies secret files to the locations expected by the pipeline: `/root/.cdsapirc` for `cdsapi`, `/project/dataverse_config.json` for Dataverse uploads, and `/project/smtp_config.json` for email notifications. If a secret is missing, the container exits immediately before the pipeline starts.

### 4. Accept ERA5 licenses

In order for your CDS API key to work downloading the ERA5 data, the required licenses must be accepted at this link: https://cds.climate.copernicus.eu/datasets/reanalysis-era5-land?tab=download#manage-licences

### 5. Build the production-ready docker image

Build a production-ready docker image the pipeline will run on with:[^3]
```bash
docker build --target prod -t \
    gtropic:"$(git rev-parse --short HEAD)" .
```

[^3]: Note that building the Docker image may take a while the first time (~23min on 2024 MacBook Pro with M4 Max chip). Subsequent builds are much faster due to Docker's layer caching, but there is also no need to rebuild the image unless changes have been made to any of the following files since your last build: `renv.lock`, `.Rprofile`, `.stormwindmodel_sha`, `renv/activate.R`, `renv/settings.json`, `Dockerfile`, `.dockerignore`, `run_gtropic_pipeline.sh`, or any of the `src/` files.

### 6. (For developers only) Download the historical precipitation data

For developers, so you don't need to redownload gigabytes and gigabytes of raw hourly precipitation data, you should download the intermediate yearly precipitation parquet files. First, create and move into the directory those files will reside in with:
```bash
mkdir -p data/intermediate/04_precip/g_hourly_precip_data_per_year
cd data/intermediate/04_precip/g_hourly_precip_data_per_year
```
Next, use `rclone` (setup if needed) to download the data from Google Drive:
```bash
rclone copy -P google_drive:"world_summaries_precip_compressed" . --drive-shared-with-me
```
At this point, remove the unnecessary shapefiles dir with:
```bash
rm -rf shapefiles
```
Rename the files to remove their redundant prefixes:
```bash
find . -maxdepth 2 -type f -name '*.parquet' -path './[0-9][0-9][0-9][0-9]/*.parquet' -exec sh -c '
for f do
  d=${f%/*}
  y=${d##*/}
  mv -- "$f" "$d/$y.parquet"
done
' sh {} +
```
And finally, move the files up to the current dir from their sub dirs:
```bash
find . -mindepth 2 -maxdepth 2 -type f -name '*.parquet' -exec mv -n {} . \; && find . -mindepth 1 -maxdepth 1 -type d -regex './[0-9]{4}' -empty -delete
```
And delete the leftover sub dirs:
```bash
rm -rf */
```

### 7. Run the pipeline
Run the pipeline with:[^4]
```bash
docker run --dns=1.1.1.1 --dns=8.8.8.8 --rm \
    -v "$HOME/.config/gtropic/secrets:/run/secrets:ro" \
    -v "$(pwd)/data:/project/data" \
    -v "$(pwd)/logs:/project/logs" \
    gtropic:"$(git rev-parse --short HEAD)"
```
[^4]: If the pipeline crashes, check to see if it is an out-of-memory (OOM) error. If so, the easiest fix will be to reduce the number of CPUs you allow Docker to 8 rather than 16. If the OOM error persists, then increase the available RAM to e.g. 128GB.

> [!CAUTION]
> Note that the `-v` flags mount local `secrets/`, `data/` and `logs/` folders into the container so that 1) the secrets are present in the Docker container; and 2) data and log outputs persist after the container exits. Without the `secrets` flag, the pipeline would be unable to run, and without the `data` and `logs` flags, any files written inside the container would disappear once the run finishes.

As the pipeline runs, a logfile should capture the pipeline's output in the `logs/` directory. The current run's logfile will be named using the New York date and time that the `docker run` command was executed. Data products are written in the `data/` directory. From scratch, the pipeline takes ~3 hours to run from start to finish on a 2024 MacBook Pro with M4 Max chip. Subsequent runs will need to process less data and will be on the order of minutes.

### 8. Clean up

There shouldn't be any clean up required, but periodically it may be a good idea to run `docker system df` to inspect the overall disk space Docker is taking up with images/containers, and then `docker system prune` to remove anything unused — stopped containers, dangling images no longer needed, unused networks, etc. Use `docker rmi <image_name:version>` to remove old, no longer needed images. Read the gtropic [Docker cheatsheet](man/help_pages/docker_cheatsheet.md) for more helpful Docker commands. Cleanup can also be done via the UI provided by the Docker Desktop app.

## Developer tools

For maintainers of this repository, or for folks interested in contributing, below are tools used in this project and accompanying commands to set them up quickly:

### The development Docker image

Besides the production-ready Docker image, we also provide a development image for maintainers to use to quickly iterate on code. Build the dev image with:[^5]

[^5]: There is no need to rebuild the dev image unless changes have been made to any of the following files since your last build: `renv.lock`, `.Rprofile`, `.stormwindmodel_sha`, `renv/activate.R`, `renv/settings.json`, `Dockerfile`, `.dockerignore`.

```bash
docker build --target dev -t gtropic:dev .
```
And run the dev pipeline with:
```bash
docker run --dns=1.1.1.1 --dns=8.8.8.8 --rm \
    -v "$HOME/.config/gtropic/secrets:/run/secrets:ro" \
    -v "$(pwd)/src:/project/src" \
    -v "$(pwd)/run_gtropic_pipeline.sh:/project/run_gtropic_pipeline.sh" \
    -v "$(pwd)/data:/project/data" \
    -v "$(pwd)/logs:/project/logs" \
    gtropic:dev
```
Alternatively, spin up an interactive container running from the dev image with:
```bash
docker run --name debug -it \
    --dns=1.1.1.1 --dns=8.8.8.8 \
    -v "$HOME/.config/gtropic/secrets:/run/secrets:ro" \
    -v "$(pwd)/src:/project/src" \
    -v "$(pwd)/run_gtropic_pipeline.sh:/project/run_gtropic_pipeline.sh" \
    -v "$(pwd)/data:/project/data" \
    -v "$(pwd)/logs:/project/logs" \
    gtropic:dev --no-run
```
The `--no-run` flag tells the entrypoint to stage the secrets and then drop you into a shell instead of launching the pipeline.

Checkout the [Docker cheatsheet](man/help_pages/docker_cheatsheet.md) for a list of useful Docker commands.

### R

When running code locally and not using the Docker images, for maximum reproducibility, we maintain a virtual R environment using the [renv](https://rstudio.github.io/renv/articles/renv.html) package.[^6] As such, when [choosing a version of R to install](https://cran.r-project.org), ensure you match the version found in our [renv.lock](renv.lock) file.

[^6]: With [renv](https://rstudio.github.io/renv/index.html), anytime you add or remove package dependencies for the gtropic project, you can call `renv::snapshot()` inside R to update the `renv.lock` file that contains the information needed for other users to reconstruct the exact R environment. Then stage and commit `renv.lock` along with your code changes. The pre-commit hooks & GHA workflows used in this repository will block your commit if you forget. You can call `renv::status()` occassionally to confirm nothing is out of sync with your environment and the one captured in the lock file. If you are pulling in changes to the `renv.lock` file, simply re-run `renv::restore()` to sync your virtual R environment back up with the lock file.

To set up the R virtual environment `renv` for the first time, run:[^7]
```bash
# Sets up entire renv except for the stormwindmodel package
# since this requires special attention to install correctly
R -e "install.packages('renv'); renv::restore()"

# Installs the stormwindmodel package seperately to ensure correctness
R -s -e " \
    lib <- .libPaths()[1]; \
    writeLines(lib, '/tmp/renv_lib') \
  " \
  && sha=$(cat .stormwindmodel_sha) \
  && lib=$(cat /tmp/renv_lib) \
  && curl -fsSL -o /tmp/stormwindmodel.tar.gz \
      "https://github.com/geanders/stormwindmodel/archive/${sha}.tar.gz" \
  && R CMD INSTALL --library="${lib}" /tmp/stormwindmodel.tar.gz \
  && rm /tmp/stormwindmodel.tar.gz /tmp/renv_lib
```

[^7]: This may take a few minutes the first time you do this. Also note that the `stormwindmodel` package is downloaded from source. The version of the package used is pinned in the [.stormwindmodel_sha](.stormwindmodel_sha) file. To use a different version of the stormwindmodel package, simply paste the corresponding SHA into the file. For a list of SHAs, visit the [stormwindmodel repo](https://github.com/geanders/stormwindmodel/commits/master/).

### Python

We recommend using [mamba](https://mamba.readthedocs.io/en/latest/installation/mamba-installation.html) to set up a local `gtropic` specific Python virtual environment, to mirror the Python environment the Docker container will use. To install mamba on macOS/Linux and set up a `gtropic` environment, run:
```bash
# install mamba via miniforge
curl -L -O "https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-$(uname)-$(uname -m).sh"
bash Miniforge3-$(uname)-$(uname -m).sh

# after install, restart terminal and verify
mamba --version

# create gtropic env
mamba create -n gtropic python=3.12.3

# activate the environment
mamba activate gtropic

# now we can install Python packages to gtropic w/pip install
```

Python packages in the Docker container are managed using the [requirements.in](requirements.in) file, which can be edited by hand to enumerate all Python package dependencies.[^8] Using `pip-compile` from the `pip-tools` package then converts the `requirements.in` file into a pip-readable `requirements.txt` file (which should never be edited by hand). It is this `.txt` file that will be used to install all Python dependencies. To set this all up in your `gtropic` mamba environment for the first time, run:

```bash
# Activate the gtropic virtual environment
mamba activate gtropic

# Install pip-tools
pip install pip-tools

# Convert requirements.in -> requirements.txt
pip-compile --generate-hashes requirements.in

# Have pip install all Python dependencies
pip install --no-cache-dir --require-hashes -r requirements.txt
```

[^8]: For future maintenance of Python dependencies, some useful commands:
      ```{bash}
      # First time, or when you add/change a dependency
      pip-compile --generate-hashes requirements.in

      # Commit both files to git
      git add requirements.in requirements.txt

      # To update all deps to latest allowed versions
      $ pip-compile --upgrade --generate-hashes requirements.in

      # Inside Docker (or any machine), install from the lockfile
      $ pip install --require-hashes -r requirements.txt
      ```

It is also highly recommended to set up [pre-commit](https://pre-commit.com) hooks with:[^9]
```bash
mamba activate gtropic
pip install pre-commit
pre-commit install
```

[^9]: The `pre-commit` Python package manages/maintains pre-commit hooks used to keep our repo clean and tidy. Pre-commit hooks run locally, before a commit is finalized, and are often used to warn or block bad-form git commits. You can see the [.pre-commit-config.yaml](.pre-commit-config.yaml) file for the template hooks we employ, as well as the [hooks/](hooks/) directory for our custom local hooks. To run manually, use: `pre-commit run --all-files`. To bypass pre-commit hooks, use `git commit -m "your commit message here" --no-verify`. However, the `--no-verify` option is not recommended: many of the pre-commit hooks run are also ran as [GitHub Actions](https://docs.github.com/en/actions) workflows. This means if you fail a pre-commit hook locally, it is likely the GHA workflow will fail remotely.

## Directory structure

```bash
gtropic_backend/
# Climate Data Store config:
├── .cdsapirc_template                # local-only template; runtime secret is mounted from /run/secrets
# Harvard Dataverse config:
├── dataverse_config_template.json    # local-only template; runtime secret is mounted from /run/secrets
# Email notification config:
├── smtp_config_template.json         # local-only template; runtime secret is mounted from /run/secrets
# Docker config:
├── .dockerignore                     # Files excluded from Docker build context
├── Dockerfile                        # Instructions to build the project’s Docker image
# Renv config:
├── gtropic_backend.Rproj             # RStudio project configuration file
├── renv/                             # Directory determining R environment management
│   ├── .gitignore                    # Ignore local renv artifacts
│   ├── activate.R                    # Script to activate the renv environment
│   └── settings.json                 # renv configuration settings
├── renv.lock                         # Locked R package versions for reproducibility
├── .Rbuildignore                     # Files/directories excluded from R package builds
├── .Rprofile                         # Project-specific R startup configuration
├── .stormwindmodel_sha               # Pinned commit SHA ref for stormwindmodel dependency
# Python config:
├── requirements.in                   # Enumerates Python dependencies (edit by hand)
├── requirements.txt                  # pip-readable Python deps (edited by pip-compile)
# Pipeline code:
├── src/                              # Directory with core gtropic pipeline scripts
│   ├── helpers/                      # Shared utilities and step-specific helper scripts
│   │   ├── download/                  # Helper scripts used by script 00
│   │   ├── pop_and_adm2/             # Helper scripts used by script 01
│   │   ├── wind/                     # Helper scripts used by script 02
│   │   ├── precip/                   # Helper scripts used by script 04
│   │   ├── DataverseClient.py        # Python class to communicate w/Dataverse API
│   │   ├── files_differ.py           # Helper fns checking updates to raw data files
│   │   ├── stormwindmodel_dependencies.R # Lists stormwindmodel dependencies for renv
│   │   ├── utils.py                  # Shared helper fns used across Python scripts
│   │   └── utils.R                   # Shared helper fns used across R scripts
│   ├── 00_download_raw_data.sh       # Downloads raw input datasets
│   ├── 01_process_pop_adm2_data.sh   # Orchestrates population and ADM2 data processing
│   ├── 02_process_wind_data.sh       # Orchestrates wind exposure data processing
│   ├── 03_process_flood_data.py      # Collates flooding exposure data
│   ├── 04_process_precip_data.sh     # Orchestrates precipitation download, parquet generation, and cleanup
│   ├── 05_validate_dataset.py        # Runs full-dataset QA checks before upload
│   ├── 06_write_codebook.py          # Writes the finalized data codebook
│   ├── 07_publish_to_hdv.py          # Publishes gtropic data to harvard dataverse
│   └── 08_notify.py                  # Emails maintainers pipeline run status
├── docker_entrypoint.sh              # Stages mounted secrets and launches the container command
├── run_gtropic_pipeline.sh           # Script to orchestrate & execute full pipeline, called by entrypoint
# GitHub Actions config:
├── .github/                          # Directory containing GitHub Actions workflow definitions
├── .gitignore                        # Files ignored by Git version control
# Pre-commit hooks config:
├── hooks/                            # Directory containing custom hook scripts
├── .lintr.R                          # Linting rules and style configuration for R code
├── .pre-commit-config.yaml           # Configuration for pre-commit hooks, automating code checks
# Logging config:
├── logging_config.json               # Logging config file for Python and R scripts
# Documentation:
├── man/                              # Documentation directory with figures and help resources
└── README.md                         # Project overview and usage documentation
```

## Acknowledgements

Work in progress by Lawrence G. Chillrud, Lingke Jiang, Majd Abid, Balaganesh Manikandan, G. Brooke Anderson, Robbie M. Parks

## Development timeline

- [x] 6/22: [LGC] Timeline updated
- [x] 6/22: [LGC] Temporal inconsistency fix integrated into backend
- [x] 6/22: [LGC] Wind radii metrics integrated into backend
- [x] 6/22: [LGC] Flood metrics integrated into backend
- [x] 6/24: [LGC] Precipitation metrics integrated into backend
- [x] 6/24: [LGC] Population data by adm2 integrated into backend
- [x] 6/24: [LGC] File diff scripting finished
- [x] 6/25: [G-TROPIC MTG]
- [x] 6/26: [ALL] Backend & frontend filter values determined per exposure metric (e.g. wind 0, flood 0, precip some reasonable value to use, and then exposure distance from storm)
- [x] 6/29: [ALL] Variable names standardized (provenance clear)
- [ ] 6/29: [LGC] Draft of `get_data()` finished for frontend (dates, geography (continent, WHO region, etc), list columns to handle windows)
- [ ] 6/29: [LGC] Draft of `plot_data()` started for frontend
- [ ] 6/29: [LGC] Frontend package vignettes outlined (`get_data()`, `plot_data()`, versioning)
- [x] 6/29: [MA] Spring 2026 P30 presentation
- [ ] 7/01: [LGC] Harvard Dataverse has data uploaded privately
- [x] 7/01: [MA] Raw data source URLs compiled for licensing research
- [ ] 7/01: [LJ, MA] Sanity checks for unrealistic values for exposures outlined (to be implemented as unit tests that email maintainers flagging unusual values, edge-case testing, etc.)
- [x] 7/02: [G-TROPIC MTG]
- [x] 7/08: [MA, LGC] Backend email functionality implemented
- [ ] 7/08: [MA, LGC] LGC given remote ssh access to SPARKY
- [x] 7/08: [SPARK lab member] Licensing checks for raw data sources completed
- [ ] 7/08: [SPARK lab member] Second SPARKY lab computer test of backend complete
- [x] 7/09: [G-TROPIC MTG]
- [ ] 7/15: [MA, LGC] Cron scheduler implemented for backend to run on SPARKY computer 3x/wk
- [ ] 7/15: [MA, LJ, LGC] Draft of `plot_data()` finished for frontend
- [ ] 7/15: [LGC] Harvard Dataverse repo goes public
- [x] 7/16: [G-TROPIC MTG]
- [x] 7/23: [G-TROPIC MTG] (LGC away)
- [ ] 7/30: [G-TROPIC MTG]
- [ ] 8/05: [LGC] Frontend package vignette drafts completed
- [ ] 8/05: [LGC] Frontend package documentation website completed
- [ ] 8/05: [SPARK lab member] Vignette feedback solicited from SPARK lab
- [ ] 8/06: [G-TROPIC MTG]
- [ ] 8/12: [SPARK lab member] Vignette feedback from SPARK lab provided
- [ ] 8/13: [G-TROPIC MTG]
- [ ] 8/14: [MA, LJ] Vignette feedback from SPARK lab incorporated
- [ ] 8/17: [LGC] Frontend package submitted to CRAN
- [ ] 8/17: [???] Frontend package submitted to rOpenSci
- [ ] 8/20: [G-TROPIC MTG]
- [ ] 8/26: [LGC, ALL] ISEE slides drafted
- [ ] 8/27: [G-TROPIC MTG]
- [ ] 9/01: [LGC] ISEE 2026 Munich presentation
- [ ] 9/03: [G-TROPIC MTG] (LGC away)
- [ ] 9/10: [G-TROPIC MTG] (LGC away)
- [ ] 9/17: [G-TROPIC MTG] (LGC away)
- [ ] X/XX: [LJ] data paper draft finished
- [ ] X/XX: [ALL] data paper comments provided
- [ ] X/XX: [LJ] data paper comments incorporated, paper submitted
- [ ] 10/01: [LGC] package paper draft finished
- [ ] 10/15: [ALL] package paper comments provided
- [ ] 10/30: [LGC] package paper comments incorporated, paper submitted

## Development notes

- advertise principles: usability, efficiency, timeliness, reproducibility, coverage, granularity, verifiability, validity, FAIR data principles, open-source, well-documented
- one col for modeled wind, and one for radii based category (for the storm, one factor with 4 levels)
