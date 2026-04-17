suppressPackageStartupMessages({
  library(here)
  library(logger)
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

# -------- Setup logger --------
level_emoji <- c(
  TRACE = "🔍",
  DEBUG = "🐛",
  INFO  = "ℹ️",
  WARN  = "⚠️",
  ERROR = "❌",
  FATAL = "💀"
)

init_logging <- function(script_id) {
  log_layout(layout_glue_generator(
    format = paste0(
      "{format(time, '%Y-%m-%d %H:%M:%S', tz = 'America/New_York')} ",
      "{level_emoji[level]} [",
      script_id,
      "] {msg}"
    )
  ))
  log_threshold(INFO)

  globalCallingHandlers(
    message = function(m) {
      log_info(trimws(conditionMessage(m)))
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
