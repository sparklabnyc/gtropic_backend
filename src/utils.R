suppressPackageStartupMessages({
  library(here)
  library(logger)
  library(progressr)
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

# -------- Setup progressbars --------
# Pick a progress handler based on whether stdout is a real terminal or has
# been redirected to a file/pipe.
#   Rscript script.R            -> stdout is a TTY -> ASCII bar on stderr
#   Rscript script.R > log.txt 2>&1 -> same plain lines, captured in log
handler_stdout_log <- function(...) {
  reporter <- local({
    n <- NULL
    list(
      initiate = function(config, state, progression, ...) {
        n <<- config$max_steps
        log_info("     [start] {n} files to write")
        flush(stdout())
      },
      update = function(config, state, progression, ...) {
        log_info("     [{state$step}/{n}] {progression$message}")
        flush(stdout())
      },
      finish = function(config, state, progression, ...) {
        log_info("     [done]  {state$step}/{n} files written")
      }
    )
  })
  progressr::make_progression_handler("stdout_log", reporter, ...)
}

# progressr is disabled by default in non-interactive (Rscript) sessions.
# This must be set before any handlers() call.
options(progressr.enable = TRUE)
handlers(global = TRUE)
if (isatty(stdout())) {
  handlers("txtprogressbar")
} else {
  handlers(handler_stdout_log)
}
