"""
Client class for automatically publishing and updating data files on Harvard
Dataverse, calling the native REST API directly via requests.

Workflow overview
-----------------
Two DOIs are actively maintained at any time:
  * Primary DOI: all finalized historical year files (1980 through last year)
  * Current-year DOI: only the current year's file, updated up to 3x/week

At year-end, the finalized current-year file is promoted to the primary DOI,
the current-year DOI is deaccessioned (or frozen), and a fresh DOI is opened
for the new year.

On construction, DataverseClient:
  1. Loads configuration from a JSON file.
  2. Fetches and caches the full DOI registry for the Dataverse collection.
  3. Fetches and caches the file listings for every known DOI.
  4. Ensures a DOI exists for the current calendar year, creating one if needed.

All network operations use exponential-backoff retry logic. Both the
inter-attempt delay and the per-call timeout are doubled on each retry.
"""

import json
import logging
import mimetypes
import time
import tempfile
import requests
from pathlib import Path
from typing import Any, Callable, Optional

from helpers.files_differ import files_differ
from helpers.utils import ROOT_DIR, get_current_year, read_json


DEFAULT_LICENSE_NAME = "CC0 1.0"
DEFAULT_LICENSE_URI = "http://creativecommons.org/publicdomain/zero/1.0"


class DataverseClient:
    """
    Client for interacting with a Harvard Dataverse collection via the native
    REST API.

    On construction the client builds a DOI registry and a per-DOI file
    listing cache so that subsequent push operations do not need to re-query
    the server for information that rarely changes. Caches are updated in-place
    after every successful upload, replace, or dataset creation.

    All network operations are routed through _with_retry(), which applies
    exponential backoff: on each retry both the inter-attempt delay and the
    per-call timeout are doubled.

    Parameters
    ----------
    config_path : path-like
        Path to the JSON configuration file. Required fields:
        api_token, base_url, contact_affiliation, contact_email,
        contact_name, dataverse_alias, primary_doi,
        year_dataset_title_template.
    publish_enabled : bool
        If False (default), publish calls are skipped and changes remain in
        draft. Set to True when ready to release publicly.
    default_timeout : float
        Default per-request timeout in seconds (default: 30).
    retries : int
        Number of retry attempts after the first failure (default: 3).
    retry_delay : float
        Initial delay in seconds between retries; doubles on each attempt
        alongside the timeout (default: 15.0).
    ensure_current_year : bool
        If True (default), guarantee that the current-year DOI exists during
        initialization. Set False for read-only planning/dry-run operations.
    """

    def __init__(
        self,
        config_path: str | Path,
        publish_enabled: bool = False,
        default_timeout: float = 30.0,
        retries: int = 3,
        retry_delay: float = 15.0,
        ensure_current_year: bool = True,
    ) -> None:
        config = read_json(
            file_path=Path(config_path),
            required_fields=[
                "api_token",
                "base_url",
                "contact_affiliation",
                "contact_email",
                "contact_name",
                "dataverse_alias",
                "primary_doi",
                "year_dataset_title_template",
            ],
        )
        self.base_url: str = config["base_url"].rstrip("/")
        self.dataverse_alias: str = config["dataverse_alias"]
        self.primary_doi: str = config["primary_doi"]
        self.year_title_template: str = config["year_dataset_title_template"]
        self.contact_name: str = config["contact_name"]
        self.contact_email: str = config["contact_email"]
        self.contact_affiliation: str = config["contact_affiliation"]

        self.publish_enabled: bool = publish_enabled
        self.default_timeout: float = default_timeout
        self._retries: int = retries
        self._retry_delay: float = retry_delay

        # Auth header reused by every request
        self._headers: dict[str, str] = {"X-Dataverse-key": config["api_token"]}

        # Build DOI registry: { dataset title → persistent DOI }
        logging.info("Building DOI registry for alias '%s'...", self.dataverse_alias)
        self.doi_map: dict[str, str] = self._with_retry(self._load_doi_map)

        # Build file listing cache: { doi → { relative_path → file_info } }
        logging.info("Caching file listings for %d DOI(s)...", len(self.doi_map))
        self._files_cache: dict[str, dict[str, dict]] = {}
        for _title, doi in self.doi_map.items():
            self._files_cache[doi] = self._with_retry(self._load_doi_files, doi)

        # Ensure the current year has a DOI, creating one if needed.
        if ensure_current_year:
            self.ensure_current_year_doi()

    # ── Public interface ───────────────────────────────────────────────────────

    def get_all_dois(self) -> dict[str, str]:
        """
        Return the cached DOI registry: { dataset title → persistent DOI }.

        This reflects the state at construction time plus any datasets created
        during this session. To force a full refresh from the server call
        refresh_doi_map() instead.
        """
        return self.doi_map

    def refresh_doi_map(self, timeout: Optional[float] = None) -> dict[str, str]:
        """
        Re-fetch the DOI registry from the server and update the local cache.

        Returns the refreshed mapping.
        """
        self.doi_map = self._with_retry(self._load_doi_map, timeout=timeout)
        logging.info("DOI registry refreshed (%d entries).", len(self.doi_map))
        return self.doi_map

    def get_year_doi(self, year: Optional[str] = None) -> Optional[str]:
        """
        Look up the DOI for a specific year from the cached registry.

        Parameters
        ----------
        year : str, optional
            4-digit year string; defaults to get_current_year().

        Returns
        -------
        str or None
            The DOI string if found, else None.
        """
        year = year or get_current_year()
        expected_title = self.year_title_template.format(year=year)
        return self.doi_map.get(expected_title)

    def ensure_current_year_doi(self, timeout: Optional[float] = None) -> str:
        """
        Guarantee that a dataset DOI exists for the current calendar year.

        If one already exists in the registry, this is a fast no-op. Otherwise
        a new draft dataset is created, the DOI registry and file cache are
        updated, and the new DOI is returned.

        Returns
        -------
        str
            The persistent DOI (existing or newly created) for this year.
        """
        return self.ensure_year_doi(get_current_year(), timeout=timeout)

    def ensure_year_doi(self, year: str, timeout: Optional[float] = None) -> str:
        """
        Guarantee that a dataset DOI exists for a specific calendar year.

        If one already exists in the registry, this is a fast no-op. Otherwise
        a new draft dataset is created, the DOI registry and file cache are
        updated, and the new DOI is returned.

        Parameters
        ----------
        year : str
            4-digit year string for the dataset to ensure.
        timeout : float, optional

        Returns
        -------
        str
            The persistent DOI (existing or newly created) for this year.
        """
        year = str(year)
        if len(year) != 4 or not year.isdigit():
            raise ValueError(f"Expected a 4-digit year, got {year!r}")

        existing = self.get_year_doi(year)
        if existing:
            logging.info("DOI already exists for %s: %s", year, existing)
            return existing

        title = self.year_title_template.format(year=year)
        description = (
            f"Near-real-time data for the calendar year {year}. "
            f"Updated automatically up to 3x per week. "
            f"At year-end this dataset will be frozen and its contents "
            f"promoted to the primary historical dataset. "
            f"Shared metadata files, including the codebook and ADM2 lookup "
            f"tables/geometries, are published only in the historical metadata "
            f"dataset: {self.primary_doi}."
        )
        new_doi = self._with_retry(
            self._create_dataset,
            title,
            description,
            timeout=timeout,
        )

        # Update both caches so subsequent calls within this session work
        self.doi_map[title] = new_doi
        self._files_cache[new_doi] = {}
        logging.info("Created new DOI for %s: %s", year, new_doi)
        return new_doi

    def push_file_to_doi(
        self,
        doi: str,
        local_path: str | Path,
        description: str = "",
        directory_label: str = "",
        categories: Optional[list[str]] = None,
        restrict: bool = False,
        publish_after: bool = False,
        publish_type: str = "major",
        timeout: Optional[float] = None,
    ) -> dict:
        """
        Intelligently push a local file to a Dataverse dataset identified by DOI.

        Behaviour
        ---------
        * If the file does not yet exist in the dataset then upload as new.
        * If the file already exists and content differs then replace it.
        * If the file already exists and content is identical then skip (no-op).

        The file listing cache for the target DOI is refreshed from the server
        after every successful upload or replace.

        Parameters
        ----------
        doi : str
            Persistent identifier of the target dataset, e.g. "doi:10.7910/DVN/..."
        local_path : path-like
            Path to the local file to upload.
        description : str
            Free-text description stored with the file in Dataverse.
        directory_label : str
            Optional subfolder path inside the dataset, e.g. "wind".
        categories : list[str], optional
            Dataverse file tags/categories, e.g. ["Data"].
        restrict : bool
            True = restricted access; False = open access (default).
        publish_after : bool
            If True, publish the dataset after a successful upload so the
            change is immediately visible. Set False (default) to batch
            several file updates before a single publish call. Has no effect
            when publish_enabled is False.
        publish_type : str
            Must be one of "major" (default), "minor", or "updatecurrent".
            Only used when publish_after=True and publish_enabled=True.
            "major" increments the major version (1.1 → 2.0). In Harvard
            Dataverse, any change to the physical file contents requires
            a major version update. "minor" increments the minor version
            (1.0 → 1.1). You can only use the "minor" parameter if your
            changes were strictly limited to metadata. "updatecurrent"
            keeps same version (1.0 → 1.0), and pushes metadata changes.
            The "updatecurrent" option is restricted to superusers.

        timeout : float, optional
            Per-request timeout override; defaults to self.default_timeout.

        Returns
        -------
        dict
            Summary: "action" ("uploaded"|"replaced"|"skipped"), "filename",
            "doi", "file_id" (None for new uploads before publish).
        """
        local_path = Path(local_path)
        categories = categories or ["Data"]
        lookup_key = self._file_key(directory_label, local_path.name)

        # Ensure this DOI has an entry in the cache
        if doi not in self._files_cache:
            self._files_cache[doi] = self._with_retry(
                self._load_doi_files, doi, timeout=timeout
            )
        existing_files = self._files_cache[doi]

        if lookup_key not in existing_files:
            # ── Brand-new file ────────────────────────────────────────────────
            uploaded_info = self._upload_new_file_with_reconciliation(
                doi,
                local_path,
                lookup_key,
                description,
                directory_label,
                categories,
                restrict,
                timeout=timeout,
            )
            action = "uploaded"
            file_id = (
                uploaded_info["dataFile"]["id"] if uploaded_info is not None else None
            )
            logging.info("Uploaded new file '%s' → %s", lookup_key, doi)

        else:
            # ── File already exists - compare content ─────────────────────────
            existing_info = existing_files[lookup_key]
            cached_local = self._with_retry(
                self._fetch_file_for_comparison,
                existing_info,
                timeout=timeout,
            )
            if not files_differ(cached_local, local_path):
                logging.info("'%s' is unchanged - skipping.", lookup_key)
                cached_local.unlink(missing_ok=True)
                return {
                    "action": "skipped",
                    "filename": lookup_key,
                    "doi": doi,
                    "file_id": existing_info["dataFile"]["id"],
                }

            # Content has changed, therefore replace
            file_id = existing_info["dataFile"]["id"]
            self._replace_existing_file_with_reconciliation(
                doi,
                file_id,
                local_path,
                description,
                directory_label,
                categories,
                restrict,
                lookup_key=lookup_key,
                timeout=timeout,
            )
            action = "replaced"
            cached_local.unlink(missing_ok=True)
            logging.info("Replaced '%s' (file_id=%s) → %s", lookup_key, file_id, doi)

        # Refresh the file listing cache for this DOI after any mutation
        self._files_cache[doi] = self._with_retry(
            self._load_doi_files, doi, timeout=timeout
        )

        if publish_after:
            self.publish_dataset(doi, release_type=publish_type, timeout=timeout)

        return {
            "action": action,
            "filename": lookup_key,
            "doi": doi,
            "file_id": file_id,
        }

    def plan_file_to_doi(
        self,
        doi: str,
        local_path: str | Path,
        directory_label: str = "",
        timeout: Optional[float] = None,
    ) -> dict:
        """Return the action that push_file_to_doi() would take, without mutation."""
        local_path = Path(local_path)
        lookup_key = self._file_key(directory_label, local_path.name)

        if doi not in self._files_cache:
            self._files_cache[doi] = self._with_retry(
                self._load_doi_files, doi, timeout=timeout
            )

        existing_info = self._files_cache[doi].get(lookup_key)
        if existing_info is None:
            return {
                "action": "uploaded",
                "filename": lookup_key,
                "doi": doi,
                "file_id": None,
            }

        action = (
            "replaced"
            if self._remote_file_differs(existing_info, local_path, timeout)
            else "skipped"
        )
        return {
            "action": action,
            "filename": lookup_key,
            "doi": doi,
            "file_id": existing_info["dataFile"]["id"],
        }

    def plan_stale_remote_files(
        self,
        doi: str,
        local_keys: set[str],
        delete: bool = False,
        timeout: Optional[float] = None,
    ) -> list[dict]:
        """Return remote files with no local counterpart, without mutation."""
        if doi not in self._files_cache:
            self._files_cache[doi] = self._with_retry(
                self._load_doi_files, doi, timeout=timeout
            )

        action = "delete" if delete else "stale"
        return [
            {
                "action": action,
                "filename": key,
                "doi": doi,
                "file_id": info["dataFile"]["id"],
            }
            for key, info in sorted(self._files_cache[doi].items())
            if key not in local_keys
        ]

    def delete_file_from_doi(
        self,
        doi: str,
        remote_path: str,
        timeout: Optional[float] = None,
    ) -> dict:
        """Delete a remote Dataverse file by dataset DOI and relative path."""
        if doi not in self._files_cache:
            self._files_cache[doi] = self._with_retry(
                self._load_doi_files, doi, timeout=timeout
            )

        existing_info = self._files_cache[doi].get(remote_path)
        if existing_info is None:
            logging.info(
                "Remote file '%s' is already absent from %s.", remote_path, doi
            )
            return {
                "action": "skipped",
                "filename": remote_path,
                "doi": doi,
                "file_id": None,
            }

        file_id = existing_info["dataFile"]["id"]
        self._with_retry(self._delete_file, file_id, timeout=timeout)
        self._files_cache[doi] = self._with_retry(
            self._load_doi_files, doi, timeout=timeout
        )
        logging.info(
            "Deleted remote file '%s' (file_id=%s) from %s",
            remote_path,
            file_id,
            doi,
        )
        return {
            "action": "deleted",
            "filename": remote_path,
            "doi": doi,
            "file_id": file_id,
        }

    def publish_dataset(
        self,
        doi: str,
        release_type: str = "major",
        timeout: Optional[float] = None,
    ) -> None:
        """
        Publish (release) a dataset so that draft changes become publicly visible.

        Call this after one or more push_file_to_doi() calls made with
        publish_after=False, or to perform an explicit major-version release.
        Skips entirely when publish_enabled is False, leaving changes in draft.

        Parameters
        ----------
        doi : str
        release_type : str
            "major" - increment major version (1.1 → 2.0). In Harvard Dataverse,
            any change to the physical file contents requires a major
            version update.
            "minor" - increment minor version (1.0 → 1.1). You can only use the
            minor parameter if your changes were strictly limited to metadata.
            "updatecurrent" - Keeps same version (1.0 → 1.0), pushes metadata
            changes. Option restricted to superusers.
        timeout : float, optional
        """
        if not self.publish_enabled:
            logging.info(
                "publish_enabled=False - skipping publish of %s. "
                "Changes are saved as a draft and visible in the Dataverse UI.",
                doi,
            )
            return
        self._with_retry(self._publish_dataset, doi, release_type, timeout=timeout)

    def has_draft_version(self, doi: str, timeout: Optional[float] = None) -> bool:
        """Return True if the dataset currently has an unpublished draft."""
        return self._with_retry(self._has_draft_version, doi, timeout=timeout)

    def deaccession_dataset(
        self,
        doi: str,
        reason: str,
        timeout: Optional[float] = None,
    ) -> None:
        """
        Deaccession all published versions of a dataset.

        Parameters
        ----------
        doi : str
            Persistent identifier of the dataset to deaccession.
        reason : str
            Reason string required by Dataverse.
        timeout : float, optional
        """
        self._with_retry(self._deaccession_dataset, doi, reason, timeout=timeout)

    def _upload_new_file_with_reconciliation(
        self,
        doi: str,
        local_path: Path,
        lookup_key: str,
        description: str,
        directory_label: str,
        categories: list[str],
        restrict: bool,
        timeout: Optional[float] = None,
    ) -> Optional[dict]:
        """Upload a new file without blindly retrying non-idempotent POSTs.

        Dataverse may accept an upload but the client can still see a read
        timeout before the response arrives. Retrying that POST creates a second
        file with an auto-renamed label like ``1985-1.parquet``. After each
        failed upload attempt, refresh the file listing and verify whether the
        intended Dataverse path appeared. If it does not appear, retry the
        upload POST with exponential backoff after the reconciliation window.
        """
        current_timeout = timeout if timeout is not None else self.default_timeout
        wait = self._retry_delay

        last_exc: Optional[Exception] = None
        for attempt in range(1 + self._retries):
            try:
                self._upload_new_file(
                    doi,
                    local_path,
                    description,
                    directory_label,
                    categories,
                    restrict,
                    timeout=current_timeout,
                )
                self._files_cache[doi] = self._with_retry(
                    self._load_doi_files, doi, timeout=current_timeout
                )
                return self._files_cache[doi].get(lookup_key)
            except Exception as exc:
                if not self._is_timeout_exception(exc):
                    raise
                last_exc = exc
                status, uploaded_info = self._reconcile_after_upload_failure(
                    doi,
                    lookup_key,
                    local_path,
                    timeout=current_timeout,
                )
                if status == "same" and uploaded_info is not None:
                    logging.info(
                        "Upload of '%s' appears to have succeeded after a failed "
                        "response; not retrying POST.",
                        lookup_key,
                    )
                    return uploaded_info
                if status == "different" and uploaded_info is not None:
                    file_id = uploaded_info["dataFile"]["id"]
                    logging.warning(
                        "Remote file '%s' appeared after a failed upload response "
                        "but differs from disk; replacing file_id=%s.",
                        lookup_key,
                        file_id,
                    )
                    return self._replace_existing_file_with_reconciliation(
                        doi,
                        file_id,
                        local_path,
                        description,
                        directory_label,
                        categories,
                        restrict,
                        lookup_key=lookup_key,
                        timeout=current_timeout,
                    )

                if attempt < self._retries:
                    next_timeout = current_timeout * 2
                    logging.warning(
                        "Upload attempt %d/%d failed (%s). "
                        "Retrying in %.0fs (next timeout: %.0fs)...",
                        attempt + 1,
                        self._retries,
                        exc,
                        wait,
                        next_timeout,
                    )
                    time.sleep(wait)
                    wait *= 2
                    current_timeout = next_timeout
                    continue

        raise RuntimeError(
            f"Upload of '{lookup_key}' failed after {self._retries + 1} attempts."
        ) from last_exc

    def _reconcile_after_upload_failure(
        self,
        doi: str,
        lookup_key: str,
        local_path: Path,
        timeout: float,
    ) -> tuple[str, Optional[dict]]:
        """Return whether a failed mutation is visible, changed, or missing."""
        poll_wait = self._retry_delay
        checks = self._retries + 1

        for check in range(checks):
            remote_files = self._with_retry(self._load_doi_files, doi, timeout=timeout)
            self._files_cache[doi] = remote_files

            uploaded_info = remote_files.get(lookup_key)
            if uploaded_info is not None:
                if self._remote_file_differs(uploaded_info, local_path, timeout):
                    return "different", uploaded_info
                return "same", uploaded_info

            if check < checks - 1:
                logging.info(
                    "'%s' not visible on Dataverse yet; checking again in %.0fs.",
                    lookup_key,
                    poll_wait,
                )
                time.sleep(poll_wait)
                poll_wait *= 2

        return "missing", None

    def _replace_existing_file_with_reconciliation(
        self,
        doi: str,
        file_id: int,
        local_path: Path,
        description: str,
        directory_label: str,
        categories: list[str],
        restrict: bool,
        lookup_key: str,
        timeout: Optional[float] = None,
    ) -> Optional[dict]:
        """Replace an existing file and reconcile a timeout before retrying."""
        current_timeout = timeout if timeout is not None else self.default_timeout
        wait = self._retry_delay
        last_exc: Optional[Exception] = None

        for attempt in range(1 + self._retries):
            try:
                self._replace_existing_file(
                    file_id,
                    local_path,
                    description,
                    directory_label,
                    categories,
                    restrict,
                    timeout=current_timeout,
                )
                self._files_cache[doi] = self._with_retry(
                    self._load_doi_files, doi, timeout=current_timeout
                )
                return self._files_cache[doi].get(lookup_key)
            except Exception as exc:
                if not self._is_timeout_exception(exc):
                    raise
                last_exc = exc
                status, remote_info = self._reconcile_after_upload_failure(
                    doi,
                    lookup_key,
                    local_path,
                    timeout=current_timeout,
                )
                if status == "same" and remote_info is not None:
                    logging.info(
                        "Replace of '%s' appears to have succeeded after a failed "
                        "response; not retrying POST.",
                        lookup_key,
                    )
                    return remote_info

                if attempt < self._retries:
                    next_timeout = current_timeout * 2
                    logging.warning(
                        "Replace attempt %d/%d failed (%s). "
                        "Retrying in %.0fs (next timeout: %.0fs)...",
                        attempt + 1,
                        self._retries,
                        exc,
                        wait,
                        next_timeout,
                    )
                    time.sleep(wait)
                    wait *= 2
                    current_timeout = next_timeout
                    continue

        raise RuntimeError(
            f"Replace of '{lookup_key}' failed after {self._retries + 1} attempts."
        ) from last_exc

    def _is_timeout_exception(self, exc: Exception) -> bool:
        """Return True when an exception chain contains a timeout condition."""
        timeout_types = (TimeoutError, requests.Timeout)
        stack: list[BaseException] = [exc]
        seen: set[int] = set()

        while stack:
            current = stack.pop()
            current_id = id(current)
            if current_id in seen:
                continue
            seen.add(current_id)

            if isinstance(current, timeout_types):
                return True

            args = getattr(current, "args", ())
            for arg in args:
                if isinstance(arg, BaseException):
                    stack.append(arg)

            cause = getattr(current, "__cause__", None)
            if cause is not None:
                stack.append(cause)

            context = getattr(current, "__context__", None)
            if context is not None:
                stack.append(context)

        return False

    def _remote_file_differs(
        self,
        file_info: dict,
        local_path: Path,
        timeout: float,
    ) -> bool:
        """Return True if a reconciled remote path is not this local file."""
        cached_local = self._with_retry(
            self._fetch_file_for_comparison,
            file_info,
            timeout=timeout,
        )
        try:
            return files_differ(cached_local, local_path)
        finally:
            cached_local.unlink(missing_ok=True)

    def year_end_transition(
        self,
        year: Optional[str] = None,
        deaccession_year_doi: bool = False,
        deaccession_reason: str = "Superseded by primary historical dataset.",
        timeout: Optional[float] = None,
    ) -> None:
        """
        Perform the annual handoff from the current-year DOI to the primary DOI.

        Steps
        -----
        1. Identify the year DOI and confirm it exists.
        2. Download all files from the year DOI to a temporary local directory.
        3. Push each file to the primary DOI (adding or replacing as needed).
        4. Publish the primary DOI with a major version bump.
        5. Optionally deaccession the year DOI (marks it as withdrawn).

        Parameters
        ----------
        year : str, optional
            4-digit year to transition; defaults to get_current_year().
        deaccession_year_doi : bool
            If True, formally deaccession the year DOI after promotion.
            If False (default), the year DOI is left published and frozen.
        deaccession_reason : str
            Reason string required by Dataverse when deaccessioning.
        timeout : float, optional
        """
        year = year or get_current_year()
        year_doi = self.get_year_doi(year)
        if not year_doi:
            logging.error("No DOI found for year %s. Nothing to transition.", year)
            raise ValueError(f"No DOI found for year {year}. Nothing to transition.")

        logging.info("Transitioning %s → %s", year_doi, self.primary_doi)

        year_files = self._files_cache.get(year_doi) or self._with_retry(
            self._load_doi_files, year_doi, timeout=timeout
        )
        with tempfile.TemporaryDirectory() as tmpdir:
            for rel_path, finfo in year_files.items():
                file_id = finfo["dataFile"]["id"]
                dir_label = finfo.get("directoryLabel", "")
                local_copy = Path(tmpdir) / rel_path
                local_copy.parent.mkdir(parents=True, exist_ok=True)
                self._with_retry(
                    self._download_file, file_id, local_copy, timeout=timeout
                )
                self.push_file_to_doi(
                    doi=self.primary_doi,
                    local_path=local_copy,
                    description=finfo["dataFile"].get("description", ""),
                    directory_label=dir_label,
                    publish_after=False,  # Batch; publish once at the end
                    timeout=timeout,
                )

        # Single major-version publish on primary
        self.publish_dataset(self.primary_doi, release_type="major", timeout=timeout)
        logging.info("Primary DOI updated and published.")

        if deaccession_year_doi:
            self._with_retry(
                self._deaccession_dataset, year_doi, deaccession_reason, timeout=timeout
            )

    # ── Private: retry wrapper ─────────────────────────────────────────────────

    def _with_retry(
        self,
        fn: Callable,
        *args: Any,
        timeout: Optional[float] = None,
        **kwargs: Any,
    ) -> Any:
        """
        Call fn(*args, timeout=current_timeout, **kwargs) with exponential backoff.

        On each retry both the inter-attempt delay and the per-call timeout are
        doubled, giving progressively more time for flaky or slow server responses.

        Parameters
        ----------
        fn : callable
            Must accept `timeout` as a keyword argument.
        *args
            Positional arguments forwarded to fn.
        timeout : float, optional
            Initial timeout; defaults to self.default_timeout.
        **kwargs
            Additional keyword arguments forwarded to fn (alongside timeout).
        """
        current_timeout = timeout if timeout is not None else self.default_timeout
        wait = self._retry_delay
        last_exc: Optional[Exception] = None

        for attempt in range(1 + self._retries):
            try:
                return fn(*args, timeout=current_timeout, **kwargs)
            except Exception as exc:
                last_exc = exc
                if attempt < self._retries:
                    next_timeout = current_timeout * 2
                    logging.warning(
                        "Attempt %d/%d failed (%s). "
                        "Retrying in %.0fs (next timeout: %.0fs)...",
                        attempt + 1,
                        self._retries,
                        exc,
                        wait,
                        next_timeout,
                    )
                    time.sleep(wait)
                    wait *= 2
                    current_timeout = next_timeout

        logging.error("All %d attempts failed for %s.", self._retries + 1, fn.__name__)
        raise last_exc

    # ── Private: low-level HTTP helpers ───────────────────────────────────────

    def _get(self, url: str, timeout: float, **kwargs: Any) -> requests.Response:
        """Authenticated GET request."""
        return requests.get(url, headers=self._headers, timeout=timeout, **kwargs)

    def _post_json(
        self, url: str, timeout: float, payload: dict, **kwargs: Any
    ) -> requests.Response:
        """Authenticated POST request with a JSON body."""
        headers = {**self._headers, "Content-Type": "application/json"}
        return requests.post(
            url, headers=headers, json=payload, timeout=timeout, **kwargs
        )

    def _put_json(
        self, url: str, timeout: float, payload: dict, **kwargs: Any
    ) -> requests.Response:
        """Authenticated PUT request with a JSON body."""
        headers = {**self._headers, "Content-Type": "application/json"}
        return requests.put(
            url, headers=headers, json=payload, timeout=timeout, **kwargs
        )

    def _post_multipart(
        self,
        url: str,
        timeout: float,
        data: dict,
        files: dict,
        **kwargs: Any,
    ) -> requests.Response:
        """Authenticated POST request with multipart/form-data (file uploads)."""
        return requests.post(
            url,
            headers=self._headers,
            data=data,
            files=files,
            timeout=timeout,
            **kwargs,
        )

    def _delete(self, url: str, timeout: float, **kwargs: Any) -> requests.Response:
        """Authenticated DELETE request."""
        return requests.delete(url, headers=self._headers, timeout=timeout, **kwargs)

    # ── Private: data-layer operations ────────────────────────────────────────

    def _load_doi_map(self, timeout: float) -> dict[str, str]:
        """
        Fetch the full DOI registry from the server.

        Calls GET /api/dataverses/{alias}/contents, then GET
        /api/datasets/:persistentId/ for each dataset entry to retrieve its
        title.
        """
        url = f"{self.base_url}/api/dataverses/{self.dataverse_alias}/contents"
        resp = self._get(url, timeout=timeout)
        if resp.status_code != 200:
            logging.error(
                "Failed to fetch Dataverse contents (HTTP %d): %s",
                resp.status_code,
                resp.text,
            )
            raise RuntimeError(
                f"Failed to fetch Dataverse contents "
                f"(HTTP {resp.status_code}): {resp.text}"
            )

        doi_map: dict[str, str] = {}
        for item in resp.json().get("data", []):
            if item.get("type") != "dataset":
                continue
            pid = self._extract_pid(item)
            ds_resp = self._get(
                f"{self.base_url}/api/datasets/:persistentId/",
                timeout=timeout,
                params={"persistentId": pid},
            )
            if ds_resp.status_code != 200:
                logging.warning(
                    "Could not fetch metadata for %s (HTTP %d) - skipping.",
                    pid,
                    ds_resp.status_code,
                )
                continue
            title = self._extract_title(ds_resp.json().get("data", {}))
            if title:
                doi_map[title] = pid

        return doi_map

    def _load_doi_files(self, doi: str, timeout: float) -> dict[str, dict]:
        """
        Fetch the file listing for a single DOI from the server.

        Calls GET /api/datasets/:persistentId/versions/:latest/files and, when
        present, GET /api/datasets/:persistentId/versions/:draft/files. Draft
        entries take precedence so unpublished uploads are treated as existing.

        Returns
        -------
        dict
            { relative_path → file-info dict }
        """
        files = self._load_doi_files_for_version(doi, ":latest", timeout)
        files.update(self._load_doi_files_for_version(doi, ":draft", timeout))
        return files

    def _load_doi_files_for_version(
        self, doi: str, version: str, timeout: float
    ) -> dict[str, dict]:
        """Fetch the file listing for one Dataverse dataset version."""
        url = f"{self.base_url}/api/datasets/:persistentId/versions/{version}/files"
        resp = self._get(url, timeout=timeout, params={"persistentId": doi})
        if version == ":draft" and resp.status_code == 404:
            return {}
        if resp.status_code != 200:
            logging.error(
                "Could not fetch %s files for %s (HTTP %d): %s",
                version,
                doi,
                resp.status_code,
                resp.text,
            )
            raise RuntimeError(
                f"Could not fetch {version} files for {doi} "
                f"(HTTP {resp.status_code}): {resp.text}"
            )
        files: dict[str, dict] = {}
        for item in resp.json().get("data", []):
            fname = item["dataFile"].get("filename", "")
            if not fname:
                continue
            key = self._file_key(item.get("directoryLabel", ""), fname)
            files[key] = item
        return files

    def _has_draft_version(self, doi: str, timeout: float) -> bool:
        """Check whether Dataverse reports a draft version for this DOI."""
        url = f"{self.base_url}/api/datasets/:persistentId/versions/:draft"
        resp = self._get(url, timeout=timeout, params={"persistentId": doi})
        if resp.status_code == 200:
            return True
        if resp.status_code == 404:
            return False
        logging.error(
            "Could not check draft version for %s (HTTP %d): %s",
            doi,
            resp.status_code,
            resp.text,
        )
        raise RuntimeError(
            f"Could not check draft version for {doi} "
            f"(HTTP {resp.status_code}): {resp.text}"
        )

    def _create_dataset(self, title: str, description: str, timeout: float) -> str:
        """
        Create a new draft dataset in the Dataverse collection and return its DOI.

        Calls POST /api/dataverses/{alias}/datasets with the Dataverse citation
        metadata JSON structure.
        """
        url = f"{self.base_url}/api/dataverses/{self.dataverse_alias}/datasets"
        payload = self._build_dataset_metadata(
            title=title,
            author_name=self.contact_name,
            author_affiliation=self.contact_affiliation,
            contact_name=self.contact_name,
            contact_email=self.contact_email,
            description=description,
            subject=["Earth and Environmental Sciences"],
        )
        resp = self._post_json(url, timeout=timeout, payload=payload)
        if resp.status_code != 201:
            logging.error(
                "Failed to create dataset '%s' (HTTP %d): %s",
                title,
                resp.status_code,
                resp.text,
            )
            raise RuntimeError(
                f"Failed to create dataset '{title}' "
                f"(HTTP {resp.status_code}): {resp.text}"
            )
        return resp.json()["data"]["persistentId"]

    def _get_dataset_id(self, doi: str, timeout: float) -> int:
        """Resolve a persistent DOI to Dataverse's numeric dataset id."""
        url = f"{self.base_url}/api/datasets/:persistentId/"
        resp = self._get(url, timeout=timeout, params={"persistentId": doi})
        if resp.status_code != 200:
            logging.error(
                "Failed to resolve dataset id for %s (HTTP %d): %s",
                doi,
                resp.status_code,
                resp.text,
            )
            raise RuntimeError(
                f"Failed to resolve dataset id for {doi} "
                f"(HTTP {resp.status_code}): {resp.text}"
            )
        return int(resp.json()["data"]["id"])

    def _set_dataset_license(self, doi: str, timeout: float) -> None:
        """Set the dataset draft license to CC0 Public Domain Dedication."""
        dataset_id = self._get_dataset_id(doi, timeout)
        url = f"{self.base_url}/api/datasets/{dataset_id}/license"
        resp = self._put_json(
            url,
            timeout=timeout,
            payload={"name": DEFAULT_LICENSE_NAME},
        )
        if resp.status_code != 200:
            logging.error(
                "Failed to set %s license on %s (HTTP %d): %s",
                DEFAULT_LICENSE_NAME,
                doi,
                resp.status_code,
                resp.text,
            )
            raise RuntimeError(
                f"Failed to set {DEFAULT_LICENSE_NAME} license on {doi} "
                f"(HTTP {resp.status_code}): {resp.text}"
            )
        logging.info("Set %s license on %s.", DEFAULT_LICENSE_NAME, doi)

    def _upload_new_file(
        self,
        doi: str,
        local_path: Path,
        description: str,
        directory_label: str,
        categories: list[str],
        restrict: bool,
        timeout: float,
    ) -> None:
        """
        Upload a brand-new file to a dataset.

        Calls POST /api/datasets/:persistentId/add?persistentId={doi} as
        multipart/form-data with the file and its JSON metadata.
        """
        url = f"{self.base_url}/api/datasets/:persistentId/add"
        metadata = json.dumps(
            {
                "label": local_path.name,
                "description": description,
                "directoryLabel": directory_label,
                "categories": categories,
                "restrict": restrict,
            }
        )
        with local_path.open("rb") as fh:
            resp = self._post_multipart(
                url,
                timeout=timeout,
                data={"jsonData": metadata},
                files={"file": self._multipart_file_tuple(local_path, fh)},
                params={"persistentId": doi},
            )
        if resp.status_code != 200:
            logging.error(
                "Upload of '%s' to %s failed (HTTP %d): %s",
                local_path.name,
                doi,
                resp.status_code,
                resp.text,
            )
            raise RuntimeError(
                f"Upload of '{local_path.name}' to {doi} failed "
                f"(HTTP {resp.status_code}): {resp.text}"
            )

    def _replace_existing_file(
        self,
        file_id: int,
        local_path: Path,
        description: str,
        directory_label: str,
        categories: list[str],
        restrict: bool,
        timeout: float,
    ) -> None:
        """
        Replace the content of an existing Dataverse file.

        Calls POST /api/files/{id}/replace as multipart/form-data.
        """
        url = f"{self.base_url}/api/files/{file_id}/replace"
        metadata = json.dumps(
            {
                "label": local_path.name,
                "description": description,
                "directoryLabel": directory_label,
                "categories": categories,
                "restrict": restrict,
            }
        )
        with local_path.open("rb") as fh:
            resp = self._post_multipart(
                url,
                timeout=timeout,
                data={"jsonData": metadata},
                files={"file": self._multipart_file_tuple(local_path, fh)},
            )
        if resp.status_code != 200:
            logging.error(
                "Replace of file_id=%s failed (HTTP %d): %s",
                file_id,
                resp.status_code,
                resp.text,
            )
            raise RuntimeError(
                f"Replace of file_id={file_id} failed "
                f"(HTTP {resp.status_code}): {resp.text}"
            )

    def _fetch_file_for_comparison(self, file_info: dict, timeout: float) -> Path:
        """
        Download an existing Dataverse file to a temp path so files_differ()
        can compare it against the new local file.

        Calls GET /api/access/datafile/{id}.
        """
        file_id = file_info["dataFile"]["id"]
        filename = file_info["dataFile"]["filename"]
        url = f"{self.base_url}/api/access/datafile/{file_id}"
        resp = self._get(url, timeout=timeout)
        resp.raise_for_status()
        tmp = Path(tempfile.mktemp(suffix=Path(filename).suffix))
        tmp.write_bytes(resp.content)
        return tmp

    def _download_file(self, file_id: int, dest: Path, timeout: float) -> None:
        """
        Download a Dataverse file by numeric ID to a local destination path.

        Calls GET /api/access/datafile/{id}.
        """
        url = f"{self.base_url}/api/access/datafile/{file_id}"
        resp = self._get(url, timeout=timeout)
        resp.raise_for_status()
        dest.write_bytes(resp.content)

    def _delete_file(self, file_id: int, timeout: float) -> None:
        """
        Delete a Dataverse file by numeric ID.

        Calls DELETE /api/files/{id}. For published datasets, Dataverse records
        the deletion in the draft version until the dataset is published.
        """
        url = f"{self.base_url}/api/files/{file_id}"
        resp = self._delete(url, timeout=timeout)
        if resp.status_code not in {200, 202, 204}:
            logging.error(
                "Delete of file_id=%s failed (HTTP %d): %s",
                file_id,
                resp.status_code,
                resp.text,
            )
            raise RuntimeError(
                f"Delete of file_id={file_id} failed "
                f"(HTTP {resp.status_code}): {resp.text}"
            )

    def _publish_dataset(self, doi: str, release_type: str, timeout: float) -> None:
        """
        Publish a dataset version, making it publicly visible.

        Calls POST /api/datasets/:persistentId/actions/:publish.
        """
        url = f"{self.base_url}/api/datasets/:persistentId/actions/:publish"
        self._set_dataset_license(doi, timeout)
        resp = self._post_json(
            url,
            timeout=timeout,
            payload={},
            params={"persistentId": doi, "type": release_type},
        )
        if resp.status_code not in {200, 202}:
            logging.error(
                "Failed to publish %s (HTTP %d): %s",
                doi,
                resp.status_code,
                resp.text,
            )
            raise RuntimeError(
                f"Failed to publish {doi} (HTTP {resp.status_code}): {resp.text}"
            )
        logging.info("Published %s (%s).", doi, release_type)

    def _deaccession_dataset(self, doi: str, reason: str, timeout: float) -> None:
        """
        Deaccession all published versions of a dataset, formally marking it
        as withdrawn.

        Calls POST /api/datasets/:persistentId/versions/:all/deaccession.
        """
        url = f"{self.base_url}/api/datasets/:persistentId/versions/:all/deaccession"
        resp = self._post_json(
            url,
            timeout=timeout,
            payload={"deaccessionReason": reason},
            params={"persistentId": doi},
        )
        if resp.status_code not in {200, 202}:
            logging.error(
                "Deaccession of %s failed (HTTP %d): %s",
                doi,
                resp.status_code,
                resp.text,
            )
            raise RuntimeError(
                f"Deaccession of {doi} failed (HTTP {resp.status_code}): {resp.text}"
            )
        logging.info("%s deaccessioned.", doi)

    # ── Private: static helpers (no network) ──────────────────────────────────

    @staticmethod
    def _file_key(directory_label: str, filename: str) -> str:
        """
        Build a stable lookup key from a directory label and filename.

        Using the full relative path as the key prevents collisions when the
        same filename appears in multiple folders (e.g. wind/2025.parquet and
        wind/2026.parquet are distinct; so are wind/2026.parquet and
        precip/2026.parquet).

        str(Path("") / "foo.parquet") → "foo.parquet" so an empty
        directory_label is handled gracefully without any branching.
        """
        return str(Path(directory_label) / filename)

    @staticmethod
    def _multipart_file_tuple(
        local_path: Path, file_handle: Any
    ) -> tuple[str, Any, str]:
        """Build a requests multipart tuple with an explicit content type."""
        content_type = mimetypes.guess_type(local_path.name)[0]
        if content_type is None:
            content_type = "application/octet-stream"
        return local_path.name, file_handle, content_type

    @staticmethod
    def _extract_pid(item: dict) -> str:
        """
        Extract a persistent DOI string from a Dataverse contents item.

        Constructs from protocol/authority/identifier parts rather than using
        persistentUrl (which returns an https:// URL, not a doi: string).
        """
        protocol = item.get("protocol", "")
        authority = item.get("authority", "")
        identifier = item.get("identifier", "")
        if protocol and authority and identifier:
            return f"{protocol}:{authority}/{identifier}"
        return item.get("persistentUrl", "")

    @staticmethod
    def _extract_title(ds_data: dict) -> str:
        """Pull the dataset title out of the metadata blob returned by Dataverse."""
        try:
            fields = ds_data["latestVersion"]["metadataBlocks"]["citation"]["fields"]
            for field in fields:
                if field["typeName"] == "title":
                    return field["value"]
        except (KeyError, TypeError):
            pass
        return ""

    @staticmethod
    def _build_dataset_metadata(
        title: str,
        author_name: str,
        author_affiliation: str,
        contact_name: str,
        contact_email: str,
        description: str,
        subject: list[str],
    ) -> dict:
        """
        Build the Dataverse citation metadata JSON structure required by the
        POST /api/dataverses/{alias}/datasets endpoint.

        Dataverse uses a verbose nested format where every field declares its
        own typeName, typeClass, and multiplicity alongside its value.
        """

        def primitive(type_name: str, value: str) -> dict:
            return {
                "typeName": type_name,
                "multiple": False,
                "typeClass": "primitive",
                "value": value,
            }

        return {
            "datasetVersion": {
                "license": {
                    "name": DEFAULT_LICENSE_NAME,
                    "uri": DEFAULT_LICENSE_URI,
                },
                "metadataBlocks": {
                    "citation": {
                        "displayName": "Citation Metadata",
                        "fields": [
                            primitive("title", title),
                            {
                                "typeName": "author",
                                "multiple": True,
                                "typeClass": "compound",
                                "value": [
                                    {
                                        "authorName": primitive(
                                            "authorName", author_name
                                        ),
                                        "authorAffiliation": primitive(
                                            "authorAffiliation", author_affiliation
                                        ),
                                    }
                                ],
                            },
                            {
                                "typeName": "datasetContact",
                                "multiple": True,
                                "typeClass": "compound",
                                "value": [
                                    {
                                        "datasetContactName": primitive(
                                            "datasetContactName", contact_name
                                        ),
                                        "datasetContactEmail": primitive(
                                            "datasetContactEmail", contact_email
                                        ),
                                    }
                                ],
                            },
                            {
                                "typeName": "dsDescription",
                                "multiple": True,
                                "typeClass": "compound",
                                "value": [
                                    {
                                        "dsDescriptionValue": primitive(
                                            "dsDescriptionValue", description
                                        )
                                    }
                                ],
                            },
                            {
                                "typeName": "subject",
                                "multiple": True,
                                "typeClass": "controlledVocabulary",
                                "value": subject,
                            },
                        ],
                    }
                },
            }
        }


if __name__ == "__main__":
    client = DataverseClient(ROOT_DIR / "dataverse_config.json")

    logging.info("=== Current year (NY time) ===")
    logging.info(get_current_year())

    logging.info("=== All DOIs under Dataverse ===")
    for title, doi in client.get_all_dois().items():
        logging.info("  %r  →  %s", title, doi)

    logging.info("=== Current year DOI ===")
    logging.info(client.get_year_doi())
