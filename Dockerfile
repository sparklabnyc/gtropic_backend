# =============================================================================
# BASE IMAGE
# Use a specific rocker image pinned to an exact R version.
# Never use "latest" — that would break reproducibility if rocker updates.
# rocker/r-ver gives you a clean Ubuntu base + R, nothing else.
# Find available versions at: https://hub.docker.com/r/rocker/r-ver/tags
# =============================================================================
FROM rocker/r-ver:4.5.3 AS base

# =============================================================================
# WORKING DIRECTORY
# All subsequent commands run relative to this path inside the container.
# This is also where your project files will live at runtime.
# =============================================================================
WORKDIR /project
RUN mkdir -p renv

# =============================================================================
# COPY RENV FILES BEFORE THE REST OF THE PROJECT
# Docker builds images in layers. By copying renv.lock and activate.R first
# (before copying your actual code), Docker can cache the expensive
# renv::restore() step. As long as renv.lock doesn't change, Docker reuses
# the cached layer even if your R scripts change — making rebuilds much faster.
# =============================================================================
COPY renv.lock renv.lock
COPY .Rprofile .Rprofile
COPY renv/activate.R renv/activate.R
COPY renv/settings.json renv/settings.json

# =============================================================================
# SYSTEM LIBRARIES
# These are OS-level C/C++ libraries that R and Python packages compile against.
# They must be installed before R/Python packages, because those packages
# link to them at install time.
#
# apt-get clean and rm -rf /var/lib/apt/lists/* discard the apt cache
# afterwards, keeping the image size smaller.
# =============================================================================
RUN apt-get update && apt-get install -y --no-install-recommends \
    cmake \
    curl \
    libcurl4-openssl-dev \
    libssl-dev \
    gdal-bin \
    libgdal-dev \
    libgeos-dev \
    libproj-dev \
    libsqlite3-dev \
    libudunits2-dev \
    libicu-dev \
    libxml2-dev \
    libfontconfig1-dev \
    pkg-config \
    python3 \
    && rm -rf /var/lib/apt/lists/*

# =============================================================================
# GITHUB CREDENTIALS
# stormwindmodel (and any other GitHub-sourced packages in renv.lock) require
# a personal access token to authenticate with the GitHub API during install.
#
# Pass your token at build time — never hard-code it here:
#
#   docker build --build-arg GITHUB_PAT=ghp_yourtoken -t gtropic-pipeline .
#
# The ARG is only available during the build; it is not baked into the final
# image or exposed at runtime, so it is safe to pass this way.
# =============================================================================
# ARG GITHUB_PAT
# ENV GITHUB_PAT=${GITHUB_PAT}

# =============================================================================
# RESTORE R PACKAGES
# renv::restore() reads renv.lock and installs every R package at the exact
# pinned version and source recorded there.
# =============================================================================
RUN R -s -e "renv::restore(exclude = 'stormwindmodel')"

# Install stormwindmodel at the exact SHA pinned in renv.lock
# This must be done separately from the rest of the restoration since
# The stormwindmodel package is finnicky to install
RUN R -s -e " \
      sha <- renv::lockfile_read('renv.lock')[['Packages']][['stormwindmodel']][['RemoteSha']]; \
      lib <- .libPaths()[1]; \
      writeLines(sha, '/tmp/stormwindmodel_sha'); \
      writeLines(lib, '/tmp/renv_lib') \
    " \
    && sha=$(cat /tmp/stormwindmodel_sha) \
    && lib=$(cat /tmp/renv_lib) \
    && curl -fsSL -o /tmp/stormwindmodel.tar.gz \
       "https://github.com/geanders/stormwindmodel/archive/${sha}.tar.gz" \
    && R CMD INSTALL --library="${lib}" /tmp/stormwindmodel.tar.gz \
    && rm /tmp/stormwindmodel.tar.gz /tmp/stormwindmodel_sha /tmp/renv_lib

# =============================================================================
# PYTHON DEPENDENCIES
# Copy requirements.txt and install Python packages via pip.
# Like renv.lock for R, requirements.txt should pin exact versions:
#   pandas==2.2.1
#   numpy==1.26.4
# Generate it with: pip freeze > requirements.txt
# If you have no Python dependencies yet, you can comment this block out.
# =============================================================================
# COPY requirements.txt requirements.txt
# RUN pip3 install --no-cache-dir -r requirements.txt

# =============================================================================
# PERSISTENT OUTPUT DIRECTORIES
# Declare data/ and logs/ as Docker volumes. This signals that these
# directories are meant to be mounted from the host, ensuring that files
# written during a container run persist after the container exits.
#
# To actually persist the outputs, mount host directories at runtime:
#
#   docker run \
#     -v "$(pwd)/data:/project/data" \
#     -v "$(pwd)/logs:/project/logs" \
#     gtropic-pipeline:latest
#
# Without -v flags, data and logs are written inside the container only
# and are lost when the container is removed.
# =============================================================================
VOLUME ["/project/data", "/project/logs"]

# =============================================================================
# Development target:
# No code baked in, src/ comes from a bind mount at runtime.
# This avoids the need to rebuild the image each time code changes, allowing
# for much faster development of the pipeline, but is not as reproducible.
#
# Full pipeline then runs as:
# docker build --target dev -t gtropic-pipeline:dev . && \
# docker run --dns=1.1.1.1 --dns=8.8.8.8 --rm \
#     -v "$(pwd)/src:/project/src" \
#     -v "$(pwd)/run_gtropic_pipeline.sh:/project/run_gtropic_pipeline.sh" \
#     -v "$(pwd)/data:/project/data" \
#     -v "$(pwd)/logs:/project/logs" \
#     gtropic-pipeline:dev
# =============================================================================
FROM base AS dev
# This is the command that runs when someone does `docker run <image>`.
# Can be overridden with a `docker run --entrypoint bash <image>`.
ENTRYPOINT ["bash", "run_gtropic_pipeline.sh"]

# =============================================================================
# Production-ready target:
# The resulting image will be a complete, hermetic artifact and the exact code
# that produced the results stay frozen.
#
# Full pipeline then runs as:
# docker build --target prod -t \
# gtropic-pipeline:"$(git rev-parse --short HEAD)" . && \
# docker run --dns=1.1.1.1 --dns=8.8.8.8 --rm \
#     -v "$(pwd)/data:/project/data" \
#     -v "$(pwd)/logs:/project/logs" \
#     gtropic-pipeline:"$(git rev-parse --short HEAD)"
# =============================================================================
FROM base AS prod
COPY . .
# This is the command that runs when someone does `docker run <image>`.
# Can be overridden with a `docker run --entrypoint bash <image>`.
ENTRYPOINT ["bash", "run_gtropic_pipeline.sh"]
