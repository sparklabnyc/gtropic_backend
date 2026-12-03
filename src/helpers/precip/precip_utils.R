# Shared ERA5-Land precipitation raster helpers.
#
# Used by f_extract_precip_by_adm2.R (data) and i_derive_era5land_mask.R
# (static land-sea mask) so both build the raster the exact same way: if one
# changes, the mask and the data change together.

precip_nc_dir <- here("data", "raw", "era5_precip")

nc_path <- function(current_date) {
  file.path(
    precip_nc_dir,
    format(current_date, "%Y"),
    sprintf("era5_p_daily_%s.nc", format(current_date, "%Y-%m-%d"))
  )
}

#' Raster extent from NetCDF cell-centre coordinates.
#'
#' The lon/lat values in the ERA5 files are cell centres, but terra's extent
#' is the outer cell edges: pad each side by half the grid step. Using the
#' centres as edges squeezes the grid and misplaces cells by up to half a cell.
#'
#' @param lon,lat Numeric. Cell-centre coordinates from the NetCDF dimensions.
#'
#' @return A SpatExtent.
grid_extent <- function(lon, lat) {
  dx <- abs(lon[2] - lon[1]) / 2
  dy <- abs(lat[2] - lat[1]) / 2
  ext(min(lon) - dx, max(lon) + dx, min(lat) - dy, max(lat) + dy)
}

#' Read every time step of an ERA5-Land `tp` NetCDF into a SpatRaster stack
#' (lon -180..180).
#'
#' @param nc_file Character. Path to the NetCDF.
#'
#' @return A SpatRaster with one layer per time step.
load_nc_stack <- function(nc_file) {
  nc <- nc_open(nc_file)
  dat <- ncvar_get(nc, "tp", collapse_degen = FALSE)
  lon <- nc$dim[["longitude"]]$vals
  lat <- nc$dim[["latitude"]]$vals
  nc_close(nc)

  r_list <- lapply(seq_len(dim(dat)[3]), function(i) {
    rast(t(dat[, , i]),
      extent = grid_extent(lon, lat),
      crs = "EPSG:4326"
    )
  })

  r_stack <- rast(r_list)
  if (xmax(r_stack) > 180) r_stack <- rotate(r_stack)
  r_stack
}

load_precip_raster <- function(current_date) {
  nc_file <- nc_path(current_date)
  if (!file.exists(nc_file)) {
    return(NULL)
  }

  r_stack <- load_nc_stack(nc_file)
  names(r_stack) <- sprintf(
    "era5_p_daily_%s_%d", format(current_date, "%Y-%m-%d"), seq_len(nlyr(r_stack))
  )
  r_stack
}
