FROM rocker/r-ver:4.5.3

# initialize application project directory
WORKDIR /project
RUN mkdir -p renv

# copy renv infrastructure
COPY renv.lock renv.lock
COPY .Rprofile .Rprofile
COPY renv/activate.R renv/activate.R
COPY renv/settings.json renv/settings.json

RUN apt-get update && apt-get install -y --no-install-recommends \
    cmake \
    gdal-bin \
    libgdal-dev \
    libgeos-dev \
    python3 \
    && rm -rf /var/lib/apt/lists/*

# set path to the renv package cache
ENV RENV_PATHS_CACHE=/renv/cache

# ensure packages are copied, not symlinked
ENV RENV_CONFIG_CACHE_SYMLINKS=FALSE

# restore with mounted cache
RUN --mount=type=cache,target=/renv/cache \
    R -s -e "renv::restore()"

# copy application files into image
COPY . .