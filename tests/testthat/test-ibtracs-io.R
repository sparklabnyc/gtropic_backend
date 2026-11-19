source(here::here("src", "helpers", "wind", "ibtracs_io.R"))

testthat::test_that("IBTrACS North Atlantic codes are not parsed as missing", {
  path <- tempfile(fileext = ".csv")
  writeLines(c(
    "SID,BASIN,SUBBASIN",
    ",,",
    "storm-1,NA,NA",
    "storm-2,,",
    "storm-3, ,SP",
    "storm-4,SP,NA"
  ), path)

  tracks <- read_ibtracs(path, show_col_types = FALSE)

  testthat::expect_identical(
    tracks$BASIN,
    c("NA", NA_character_, NA_character_, "SP")
  )
  testthat::expect_identical(
    tracks$SUBBASIN,
    c("NA", NA_character_, "SP", "NA")
  )
})
