# %% Package imports
from DataverseClient import DataverseClient
from utils import ROOT_DIR, get_current_year, init_logging
import logging

# %% Logging
init_logging("05")

# %% Smoke test
client = DataverseClient(ROOT_DIR / "dataverse_config.json")

logging.info("=== Current year (NY time) ===")
logging.info(get_current_year())

logging.info("=== All DOIs under Dataverse ===")
for title, doi in client.get_all_dois().items():
    logging.info("  %r  →  %s", title, doi)

logging.info("=== Current year DOI ===")
logging.info(client.get_year_doi())

# %%
data_dir = ROOT_DIR / "data" / "final"
excluded_dirs = {
    "metadata",
    "04_wind_exposure_data",
    "05_wr_wind_exposure_data",
    "08_wind_exposure_data_local_time",
    "08_wr_wind_exposure_data_local_time",
    "flood",
}
exposures = [
    d for d in data_dir.iterdir() if d.is_dir() and d.name not in excluded_dirs
]


# %%
def upload_dir(d, doi, ext=".txt"):
    files_in_dir = [f for f in d.rglob(f"*{ext}") if f.is_file()]
    for f in files_in_dir:
        client.push_file_to_doi(
            doi=doi,
            local_path=f,
            description="testing",
            categories=["Data", "Test"],
            directory_label=f.parent.name,
        )


# %%
for d in exposures:
    upload_dir(d, doi=client.primary_doi)
# %%
