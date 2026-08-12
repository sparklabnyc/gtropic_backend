suppressPackageStartupMessages({
  library(here)
  library(logger)
  library(jsonlite)
})

# -------- Setup filepaths --------
raw_dir <- here("data", "raw")
ghsl_dir <- here("data", "raw", "GHSL_POP")
int_dir <- here("data", "intermediate")
final_dir <- here("data", "final")

# -------- Helper fns --------
# Parses year info from filepath string
get_year_from_path <- function(path) {
  path_name <- tail(strsplit(path, "/")[[1]], 1)
  year <- as.integer(regmatches(path_name, regexpr("\\d{4}", path_name)))
  year
}

# Longitude is an angle that wraps at +/-180, so interpolating or averaging it
# in raw degrees is wrong for anything crossing the antimeridian.

# Turns a time-ordered longitude series into a continuous one by adding or
# subtracting 360 at each crossing, so it can be splined. Input MUST be sorted
# by time. The result may fall outside [-180, 180); wrap_lon() brings it back.
unwrap_lon <- function(lon) {
  if (length(lon) < 2L) {
    return(lon)
  }
  d <- diff(lon)
  adj <- cumsum(ifelse(d > 180, -360, ifelse(d < -180, 360, 0)))
  c(lon[1], lon[-1] + adj)
}

# Wraps longitudes back into [-180, 180).
wrap_lon <- function(lon) {
  ((lon + 180) %% 360) - 180
}

read_json <- function(file_path, required_fields = c()) {
  config <- fromJSON(file_path)
  if (length(required_fields) > 0) {
    missing <- setdiff(required_fields, names(config))
    if (length(missing) > 0) {
      stop(paste(
        "Missing required config fields:",
        paste(missing, collapse = ", ")
      ))
    }
  }
  config
}

log_config <- read_json(
  here("logging_config.json"),
  required_fields = c("level_emojis", "time_format", "time_zone")
)

level_emoji <- c(
  TRACE = log_config[["level_emojis"]][["trace"]],
  DEBUG = log_config[["level_emojis"]][["debug"]],
  INFO = log_config[["level_emojis"]][["info"]],
  WARN = log_config[["level_emojis"]][["warning"]],
  ERROR = log_config[["level_emojis"]][["error"]],
  FATAL = log_config[["level_emojis"]][["fatal"]]
)
# -------- Setup logger --------
init_logging <- function(script_id) {
  time_format <- log_config[["time_format"]]
  time_zone <- log_config[["time_zone"]]

  log_layout(layout_glue_generator(
    format = paste0(
      "{format(time, '", time_format, "', tz = '", time_zone, "')} ",
      "{level_emoji[level]} [",
      script_id,
      "] {msg}"
    )
  ))
  log_threshold(INFO)

  globalCallingHandlers(
    message = function(m) {
      msg <- trimws(conditionMessage(m))

      if (startsWith(msg, "Cannot preload entire working area")) {
        invokeRestart("muffleMessage")
      }

      log_info(msg)
      invokeRestart("muffleMessage")
    },
    warning = function(w) {
      log_warn(trimws(conditionMessage(w)))
      invokeRestart("muffleWarning")
    },
    error = function(e) {
      log_error(trimws(conditionMessage(e)))
      # No muffling here — error propagates and halts execution as normal
    }
  )
}
