# Package imports --------------------------------------------------------------
suppressPackageStartupMessages({
  library(here)
  library(argparse)
  library(future)
  library(furrr)
})
source(here("src", "helpers", "utils.R"))
init_logging("1a")
terra::terraOptions(progress = 0)

# Argument parsing -------------------------------------------------------------
parser <- ArgumentParser(
  description = paste(
    "Interpolate population data."
  )
)

parser$add_argument(
  "--num_workers",
  type = "integer",
  default = parallelly::availableCores() %/% 4L,
  metavar = "N",
  help = paste(
    "Number of parallel workers for processing storms in a given year",
    "1 runs sequentially. Values > 1 use a multisession plan.",
    "Automatically capped at floor(availableCores() / 2) to prevent",
    "memory exhaustion and speed degradation."
  )
)

args <- parser$parse_args()

max_workers <- parallelly::availableCores() %/% 2L

if (args$num_workers > max_workers) {
  log_warn(paste(
    "num_workers={args$num_workers} exceeds {max_workers}",
    "(half of the {parallelly::availableCores()} cores available).",
    "Lowering to {max_workers} to prevent speed degradation and memory issues."
  ))
  args$num_workers <- max_workers
}

num_workers <- args$num_workers

# Data directories -------------------------------------------------------------
output_dir <- here(
  int_dir,
  "01_pop",
  "a_interpolated_pop_rasters"
)
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)

current_year <- as.integer(
  format(Sys.time(), "%Y", tz = log_config[["time_zone"]])
)

# Helper fns -------------------------------------------------------------------
# Builds a flat list of all jobs (copies + interpolations) for one file pair.
# Each job is a named list with enough info to execute independently so that
# individual jobs can be dispatched to parallel workers without shared state.
build_jobs_for_pair <- function(start_path, end_path) {
  start_year <- get_year_from_path(start_path)
  end_year <- get_year_from_path(end_path)
  year_step <- end_year - start_year

  jobs <- vector("list", year_step + 1)

  # Copy the start file
  jobs[[1]] <- list(
    type = "copy",
    src = start_path,
    dst = here(output_dir, paste0(start_year, ".tif")),
    label = paste0(start_year, ".tif")
  )

  # Interpolate the gap years
  for (t in seq_len(year_step - 1)) {
    jobs[[t + 1]] <- list(
      type = "interpolate",
      start_path = start_path,
      end_path = end_path,
      start_year = start_year,
      year_step = year_step,
      t = t,
      dst = here(output_dir, paste0(start_year + t, ".tif")),
      label = paste0(start_year + t, ".tif")
    )
  }

  # Copy the end file
  jobs[[year_step + 1]] <- list(
    type = "copy",
    src = end_path,
    dst = here(output_dir, paste0(end_year, ".tif")),
    label = paste0(end_year, ".tif")
  )

  jobs
}

# Executes a single job. Returns invisibly; all side effects are file writes.
process_job <- function(job) {
  terra::terraOptions(progress = 0)
  if (job$type == "copy") {
    file.copy(job$src, job$dst, overwrite = FALSE)
  } else {
    start_pop <- terra::rast(job$start_path)
    end_pop <- terra::rast(job$end_path)
    interpolate <- start_pop + (((end_pop - start_pop) / job$year_step) * job$t)
    terra::writeRaster(interpolate, job$dst)
  }
  invisible(NULL)
}

# Build & filter jobs ----------------------------------------------------------
ghsl_files <- sort(list.files(ghsl_dir, pattern = "\\.tif$", full.names = TRUE))
n_pairs <- length(ghsl_files) - 1

# Flatten all pair job lists into one list
all_jobs <- unlist(
  lapply(seq_len(n_pairs), function(i) {
    build_jobs_for_pair(ghsl_files[i], ghsl_files[i + 1])
  }),
  recursive = FALSE
)

# Consecutive pairs share a boundary file (end of pair N == start of pair N+1),
# so deduplicate by output path to avoid redundant writes.
all_jobs <- all_jobs[!duplicated(vapply(all_jobs, `[[`, character(1), "dst"))]

# Don't generate outputs beyond current year.
all_jobs <- all_jobs[vapply(all_jobs, function(j) {
  get_year_from_path(j$dst) <= current_year
}, logical(1))]

# Separate into jobs that still need to be run vs. those already on disk
already_done <- vapply(all_jobs, function(j) file.exists(j$dst), logical(1))
pending_jobs <- all_jobs[!already_done]

log_info("{sum(already_done)} / {length(all_jobs)} output files already exist")
log_info("{length(pending_jobs)} files to generate")

# Run in parallel --------------------------------------------------------------
# Switch to plan(sequential) for debugging.
if (num_workers > 1L) {
  plan(multisession, workers = num_workers)
  log_info("using {num_workers} workers (multisession)")
} else {
  plan(sequential)
  log_info("using 1 worker (sequential)")
}

future_walk(pending_jobs, function(job) {
  process_job(job)
}, .options = furrr_options(seed = TRUE), .progress = FALSE)

plan(sequential)
log_info("interpolation complete.")
