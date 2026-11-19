# IBTrACS CSV import -----------------------------------------------------------

#' Read the column names from an IBTrACS CSV file
#'
#' IBTrACS files include a header row followed by a units row. Read only the
#' header here so the data reader can skip both rows while retaining the
#' published column names.
#'
#' @param path Path to an IBTrACS CSV file.
#'
#' @return A character vector of column names.
#' @keywords internal
read_ibtracs_column_names <- function(path) {
  names(readr::read_csv(path, n_max = 0, show_col_types = FALSE))
}

#' Read an IBTrACS CSV file without conflating basin codes and missing values
#'
#' IBTrACS uses the literal code `"NA"` for the North Atlantic basin. The
#' default `readr::read_csv()` missing-value set also contains `"NA"`, so it
#' must be overridden. Empty fields (including whitespace-only fields) remain
#' missing.
#'
#' @param path Path to an IBTrACS CSV file.
#' @param col_names Published column names.
#' @param col_types Column specification passed to [readr::read_csv()].
#' @param ... Additional arguments passed to [readr::read_csv()].
#'
#' @return A tibble of IBTrACS observations.
#' @keywords internal
read_ibtracs <- function(path, col_names = read_ibtracs_column_names(path),
                         col_types = readr::cols(), ...) {
  readr::read_csv(
    path,
    skip = 2,
    col_names = col_names,
    na = c("", " "),
    col_types = col_types,
    ...
  )
}
