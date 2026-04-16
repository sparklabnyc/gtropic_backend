# Package imports --------------------------------------------------------------
library(here)
source(here("src", "utils.R"))
init_logging("02")
library(dplyr)
library(readr)

# Data directories -------------------------------------------------------------
output_dir <- here(int_dir, "02_pop_data_by_adm2")
dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)

# Load data and set file paths -------------------------------------------------
# 0b.Load data and set file paths
all_adm_borders <- sf::st_read(here(raw_dir, "geoBoundariesCGAZ_ADM2.geojson"))
pop_raster <- terra::rast(here(int_dir, "01_interpolated_pop_data", "2020.tif"))
countries <- c(unique(all_adm_borders$shapeGroup))

# 1.Run process global population by ADM2
for (raster_country in countries) {
  cat(raster_country)

  # Create raster of administrative unit boundaries
  admin_borders <- all_adm_borders |> filter(shapeGroup == raster_country)

  vector_admin_borders <- terra::vect(admin_borders)

  adm_template <- terra::rast(vector_admin_borders, res = 0.008333333)
  rast_adm_data <- terra::rasterize( # 1-km resolution raster of ADM2 ID
    vector_admin_borders,
    adm_template,
    field = "shapeID"
  )

  # Clip population raster (1-km raster of population)
  clipped_pop <- terra::crop(
    pop_raster,
    terra::vect(admin_borders),
    snap = "in",
    mask = TRUE, touches = TRUE
  )

  # Calculate pop per ADM2 and convert to df (Match pop & ADM2 ID rasters)
  resample_adm_data <- terra::resample(rast_adm_data, clipped_pop)

  adm_data_df <- c(clipped_pop, resample_adm_data) |>
    as.data.frame() |>
    rename(pop = 1) |>
    zoo::na.locf() |>
    group_by(shapeID) |>
    summarize(adm_pop = sum(pop))

  if (exists("results_df")) {
    results_df <- bind_rows(results_df, adm_data_df)
  } else {
    results_df <- adm_data_df
  }
}

# save data
write_csv(results_df, here(output_dir, "2020.csv"))

# 2. Total population and amount lost
1 - sum(results_df$adm_pop) / terra::global(pop_raster, fun = "sum") # 0.4# lost

#-------------------------------------------------------------------------------
# 3. Use terra::extract and iterate over country
for (raster_country in countries) {
  print(raster_country)

  # Create raster of administrative unit boundaries
  admin_borders <- all_adm_borders |> filter(shapeGroup == raster_country)

  pop <- terra::extract(pop_raster, admin_borders, weights = TRUE) |>
    group_by(ID) |>
    summarise(pop_sum = sum(GHS_POP_E2020_GLOBE_R2023A_4326_30ss_V1_0 * weight))
  pop_adm2_data <- data.frame(
    shapeID = admin_borders$shapeID,
    pop = pop$pop_sum,
    country = admin_borders$shapeGroup,
    adm2 = admin_borders$shapeName
  )

  if (exists("results_df")) {
    results_df <- bind_rows(results_df, pop_adm2_data)
  } else {
    results_df <- pop_adm2_data
  }
}

# compute percentage of lost data
1 - (sum(results_df$pop) / terra::global(pop_raster, fun = "sum")) # 0.01362118
