"""
Publish finalized G-TROPIC data files to Harvard Dataverse.

This script is intended to run at the end of the pipeline up to three times per
week. It automatically maintains the two active Dataverse DOIs:

  * Primary DOI: all finalized historical year files, plus metadata.
  * Current-year DOI: files named for the current calendar year; metadata lives
    only in the primary historical DOI.

By default only the current-year DOI is updated. Pass --update-historical to
also update the primary DOI, such as after a year-end finalization. DataverseClient
ensures that a DOI exists for the current year during initialization.
"""

from __future__ import annotations

import argparse
from collections import Counter
import logging
from pathlib import Path
import re
import sys
from typing import Iterable

from helpers.DataverseClient import DataverseClient
from helpers.utils import ROOT_DIR, get_current_year, init_logging, read_json


DEFAULT_DATA_DIR = ROOT_DIR / "data" / "final"
DEFAULT_CONFIG_PATH = ROOT_DIR / "dataverse_config.json"
DEFAULT_DESCRIPTION = "Finalized G-TROPIC data file."
CODEBOOK_RELATIVE_PATH = Path("metadata") / "codebook.json"
DEFAULT_CATEGORIES = ["Data"]
DEFAULT_DEACCESSION_REASON = "Superseded by the primary historical dataset."
TIMEOUT_SIZE_UNIT_BYTES = 10 * 1024 * 1024
YEAR_FILE_RE = re.compile(r"^(\d{4})\.parquet$")


def _positive_float(value: str) -> float:
    parsed = float(value)
    if parsed <= 0:
        raise argparse.ArgumentTypeError("must be greater than 0")
    return parsed


def _nonnegative_float(value: str) -> float:
    parsed = float(value)
    if parsed < 0:
        raise argparse.ArgumentTypeError("must be greater than or equal to 0")
    return parsed


def _nonnegative_int(value: str) -> int:
    parsed = int(value)
    if parsed < 0:
        raise argparse.ArgumentTypeError("must be greater than or equal to 0")
    return parsed


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Maintain G-TROPIC Harvard Dataverse datasets from data/final: "
            "historical files go to the primary DOI, current-year files go to "
            "the current-year DOI."
        )
    )
    parser.add_argument(
        "--data-dir",
        type=Path,
        default=DEFAULT_DATA_DIR,
        help="Final data directory to publish recursively (default: data/final).",
    )
    parser.add_argument(
        "--config",
        type=Path,
        default=DEFAULT_CONFIG_PATH,
        help=("Dataverse JSON configuration file (default: dataverse_config.json)."),
    )
    parser.add_argument(
        "--timeout",
        type=_positive_float,
        default=None,
        metavar="SECONDS",
        help="Generic per-request timeout override passed to DataverseClient.",
    )
    parser.add_argument(
        "--timeout-per-10mb",
        type=_positive_float,
        default=30.0,
        metavar="SECONDS",
        help=(
            "Base timeout for file upload/replace/reconciliation requests, "
            "in seconds per 10 MiB of local file size (default: 30)."
        ),
    )
    parser.add_argument(
        "--retries",
        type=_nonnegative_int,
        default=3,
        metavar="N",
        help="Number of retry attempts after the first failed request.",
    )
    parser.add_argument(
        "--retry-delay",
        type=_nonnegative_float,
        default=15.0,
        metavar="SECONDS",
        help="Initial retry delay; DataverseClient doubles it after each failure.",
    )
    parser.add_argument(
        "--fail-fast",
        action="store_true",
        help="Stop immediately after the first file upload failure.",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Show DOI routing and file-action decisions without mutating Dataverse.",
    )
    parser.add_argument(
        "--update-historical",
        action="store_true",
        help=(
            "Also update and publish the primary historical DOI. By default only "
            "the current-year DOI is updated."
        ),
    )
    parser.add_argument(
        "--deaccession-old-year-dois",
        action="store_true",
        help=(
            "Deaccession every DOI in the configured Dataverse collection except "
            "the primary DOI and the current-year DOI."
        ),
    )
    parser.add_argument(
        "--delete-stale-remote-files",
        action="store_true",
        help=(
            "Delete Dataverse files that exist in a target dataset but have no "
            "analogous file under --data-dir. Dry runs report these as DELETE."
        ),
    )
    parser.add_argument(
        "--publish-draft-datasets",
        action="store_true",
        help=(
            "Publish target DOI datasets that have an unpublished draft, even if "
            "no local file changes are detected. Useful after fixing an earlier "
            "publish failure."
        ),
    )
    parser.add_argument(
        "--deaccession-reason",
        default=DEFAULT_DEACCESSION_REASON,
        help="Reason passed to Dataverse when deaccessioning the finalized year DOI.",
    )
    return parser.parse_args()


def _validate_directory(path: Path) -> Path:
    path = path.resolve()
    if not path.exists():
        raise FileNotFoundError(f"Data directory does not exist: {path}")
    if not path.is_dir():
        raise NotADirectoryError(f"Data path is not a directory: {path}")
    return path


def _discover_files(data_dir: Path) -> list[Path]:
    def publishable(path: Path) -> bool:
        if not path.is_file():
            return False
        return not any(
            part.startswith(".") for part in path.relative_to(data_dir).parts
        )

    return sorted(
        (path for path in data_dir.rglob("*") if publishable(path)),
        key=lambda path: path.relative_to(data_dir).as_posix(),
    )


def _year_from_filename(path: Path) -> str | None:
    match = YEAR_FILE_RE.fullmatch(path.name)
    if not match:
        return None
    return match.group(1)


def _partition_files(
    files: Iterable[Path], current_year: str
) -> tuple[list[Path], list[Path]]:
    primary_files: list[Path] = []
    current_year_files: list[Path] = []

    for path in files:
        if path.parts[-2:-1] == ("metadata",):
            primary_files.append(path)
        elif _year_from_filename(path) == current_year:
            current_year_files.append(path)
        else:
            primary_files.append(path)

    return primary_files, current_year_files


def _directory_label(local_path: Path, data_dir: Path) -> str:
    """Return the Dataverse directory label for a file under data_dir."""
    relative_parent = local_path.relative_to(data_dir).parent
    if str(relative_parent) == ".":
        return ""
    return relative_parent.as_posix()


def _dataverse_path(local_path: Path, data_dir: Path) -> str:
    return local_path.relative_to(data_dir).as_posix()


def _file_timeout(local_path: Path, timeout_per_10mb: float) -> float:
    size_bytes = local_path.stat().st_size
    units = max(
        1,
        (size_bytes + TIMEOUT_SIZE_UNIT_BYTES - 1) // TIMEOUT_SIZE_UNIT_BYTES,
    )
    return timeout_per_10mb * units


def _format_mib(size_bytes: int) -> str:
    return f"{size_bytes / (1024 * 1024):.1f} MiB"


def _local_keys(local_files: list[Path], data_dir: Path) -> set[str]:
    return {_dataverse_path(path, data_dir) for path in local_files}


def _load_codebook(data_dir: Path) -> dict:
    return read_json(
        file_path=data_dir / CODEBOOK_RELATIVE_PATH,
        required_fields=["codebook_version", "datasets"],
    )


def _path_pattern_matches(path_pattern: str, relative_path: str) -> bool:
    pattern = re.escape(path_pattern).replace("YYYY", r"\d{4}")
    return re.fullmatch(pattern, relative_path) is not None


def _format_dataset_description(dataset: dict, relative_path: str) -> str:
    parts = [dataset["description"]]
    if dataset.get("id"):
        parts.append(f"Dataset ID: {dataset['id']}.")
    if dataset.get("grain"):
        parts.append(f"Grain: {dataset['grain']}.")
    if dataset.get("primary_key"):
        parts.append(f"Primary key: {', '.join(dataset['primary_key'])}.")
    parts.append(f"Codebook path pattern: {dataset['path_pattern']}.")
    parts.append(f"Published file path: {relative_path}.")
    return " ".join(parts)


def _codebook_description(codebook: dict) -> str:
    version = codebook.get("codebook_version", "unknown")
    return (
        "JSON codebook describing the finalized G-TROPIC Dataverse files, "
        f"dataset path patterns, table grains, primary keys, columns, and raw "
        f"data provenance. Codebook version: {version}."
    )


def _description_for_file(local_path: Path, data_dir: Path, codebook: dict) -> str:
    relative_path = _dataverse_path(local_path, data_dir)
    if relative_path == CODEBOOK_RELATIVE_PATH.as_posix():
        return _codebook_description(codebook)

    for dataset in codebook["datasets"]:
        if _path_pattern_matches(dataset["path_pattern"], relative_path):
            return _format_dataset_description(dataset, relative_path)

    logging.warning(
        "No codebook dataset entry matched %s; using fallback description.",
        relative_path,
    )
    return DEFAULT_DESCRIPTION


def _build_client(
    args: argparse.Namespace, ensure_current_year: bool = True
) -> DataverseClient:
    kwargs = {
        "publish_enabled": True,
        "retries": args.retries,
        "retry_delay": args.retry_delay,
        "ensure_current_year": ensure_current_year,
    }
    if args.timeout is not None:
        kwargs["default_timeout"] = args.timeout
    return DataverseClient(args.config, **kwargs)


def _upload_files(
    client: DataverseClient,
    files: list[Path],
    data_dir: Path,
    codebook: dict,
    doi: str,
    args: argparse.Namespace,
) -> tuple[Counter[str], list[tuple[Path, Exception]], list[Path]]:
    counts: Counter[str] = Counter()
    failures: list[tuple[Path, Exception]] = []
    changed_files: list[Path] = []

    for index, local_path in enumerate(files, start=1):
        dataverse_path = _dataverse_path(local_path, data_dir)
        size_bytes = local_path.stat().st_size
        file_timeout = _file_timeout(local_path, args.timeout_per_10mb)
        logging.info(
            "[%d/%d] Uploading %s (%s; timeout %.0fs)",
            index,
            len(files),
            dataverse_path,
            _format_mib(size_bytes),
            file_timeout,
        )

        try:
            result = client.push_file_to_doi(
                doi=doi,
                local_path=local_path,
                description=_description_for_file(local_path, data_dir, codebook),
                directory_label=_directory_label(local_path, data_dir),
                categories=DEFAULT_CATEGORIES,
                publish_after=False,
                timeout=file_timeout,
            )
        except Exception as exc:
            failures.append((local_path, exc))
            counts["failed"] += 1
            logging.exception("Failed to upload %s", dataverse_path)
            if args.fail_fast:
                break
            continue

        action = result.get("action", "unknown")
        counts[action] += 1
        if action in {"uploaded", "replaced"}:
            changed_files.append(local_path)
        logging.info("%s: %s", action.capitalize(), dataverse_path)

    return counts, failures, changed_files


def _plan_files(
    client: DataverseClient,
    files: list[Path],
    data_dir: Path,
    doi: str,
    args: argparse.Namespace,
) -> tuple[Counter[str], list[tuple[Path, Exception]]]:
    counts: Counter[str] = Counter()
    failures: list[tuple[Path, Exception]] = []

    for index, local_path in enumerate(files, start=1):
        dataverse_path = _dataverse_path(local_path, data_dir)
        file_timeout = _file_timeout(local_path, args.timeout_per_10mb)
        # logging.info("[%d/%d] Planning %s", index, len(files), dataverse_path)

        try:
            result = client.plan_file_to_doi(
                doi=doi,
                local_path=local_path,
                directory_label=_directory_label(local_path, data_dir),
                timeout=file_timeout,
            )
        except Exception as exc:
            failures.append((local_path, exc))
            counts["failed"] += 1
            logging.exception(
                "[%d/%d] Plan for %s -> FAILED", index, len(files), dataverse_path
            )
            if args.fail_fast:
                break
            continue

        action = result.get("action", "unknown")
        counts[action] += 1
        if action == "skipped":
            action = "skip"
        elif action == "replaced":
            action = "replace"
        elif action == "uploaded":
            action = "upload"
        logging.info(
            "[%d/%d] Plan for %s -> %s",
            index,
            len(files),
            dataverse_path,
            action.upper(),
        )

    return counts, failures


def _changed_count(counts: Counter[str]) -> int:
    return counts["uploaded"] + counts["replaced"] + counts["deleted"]


def _log_upload_summary(label: str, counts: Counter[str]) -> None:
    logging.info(
        "%s upload summary: %d uploaded, %d replaced, %d deleted, %d skipped, %d failed",
        label,
        counts["uploaded"],
        counts["replaced"],
        counts["deleted"],
        counts["skipped"],
        counts["failed"],
    )


def _log_plan_summary(label: str, counts: Counter[str]) -> None:
    logging.info(
        "%s dry-run summary: %d would upload, %d would replace, "
        "%d would delete, %d stale, %d would skip, %d failed",
        label,
        counts["uploaded"],
        counts["replaced"],
        counts["delete"],
        counts["stale"],
        counts["skipped"],
        counts["failed"],
    )


def _log_draft_publish_plan(
    client: DataverseClient,
    doi: str,
    label: str,
    args: argparse.Namespace,
) -> bool:
    if not args.publish_draft_datasets:
        return True

    try:
        has_draft = client.has_draft_version(doi, timeout=args.timeout)
    except Exception as exc:
        logging.error(
            "Failed to check draft status for %s DOI %s: %s",
            label,
            doi,
            exc,
        )
        return False

    if has_draft:
        logging.info(
            "Would publish %s DOI %s because --publish-draft-datasets was passed "
            "and an unpublished draft exists.",
            label,
            doi,
        )
    else:
        logging.info("No unpublished draft detected for %s DOI %s.", label, doi)
    return True


def _plan_stale_remote_files(
    client: DataverseClient,
    doi: str,
    local_files: list[Path],
    data_dir: Path,
    label: str,
    args: argparse.Namespace,
) -> Counter[str]:
    counts: Counter[str] = Counter()
    stale_files = client.plan_stale_remote_files(
        doi=doi,
        local_keys=_local_keys(local_files, data_dir),
        delete=args.delete_stale_remote_files,
        timeout=args.timeout,
    )

    if not stale_files:
        return counts

    logging.warning(
        "%s DOI has %d remote file(s) that are not present on disk; "
        "pass --delete-stale-remote-files to delete them.",
        label,
        len(stale_files),
    )
    for result in stale_files:
        action = result["action"]
        counts[action] += 1
        logging.warning(
            "Plan for stale remote %s %s -> %s",
            label,
            result["filename"],
            action.upper(),
        )

    return counts


def _delete_stale_remote_files(
    client: DataverseClient,
    doi: str,
    local_files: list[Path],
    data_dir: Path,
    label: str,
    args: argparse.Namespace,
) -> tuple[Counter[str], list[tuple[str, Exception]]]:
    counts: Counter[str] = Counter()
    failures: list[tuple[str, Exception]] = []

    stale_files = client.plan_stale_remote_files(
        doi=doi,
        local_keys=_local_keys(local_files, data_dir),
        delete=True,
        timeout=args.timeout,
    )
    if not stale_files:
        return counts, failures

    logging.info(
        "%s DOI has %d stale remote file(s) to delete.",
        label,
        len(stale_files),
    )
    for index, result in enumerate(stale_files, start=1):
        remote_path = result["filename"]
        try:
            delete_result = client.delete_file_from_doi(
                doi=doi,
                remote_path=remote_path,
                timeout=args.timeout,
            )
        except Exception as exc:
            failures.append((remote_path, exc))
            counts["failed"] += 1
            logging.exception(
                "[%d/%d] Delete stale remote %s %s -> FAILED",
                index,
                len(stale_files),
                label,
                remote_path,
            )
            if args.fail_fast:
                break
            continue

        action = delete_result.get("action", "unknown")
        counts[action] += 1
        logging.info(
            "[%d/%d] Delete stale remote %s %s -> %s",
            index,
            len(stale_files),
            label,
            remote_path,
            action.upper(),
        )

    return counts, failures


def _run_dry_run(
    args: argparse.Namespace,
    primary_files: list[Path],
    current_year_files: list[Path],
    data_dir: Path,
    current_year: str,
) -> int:
    if args.deaccession_old_year_dois:
        logging.info(
            "Would deaccession old year DOIs after initializing DataverseClient "
            "and identifying the primary/current-year DOIs."
        )

    try:
        client = _build_client(args, ensure_current_year=False)
    except Exception as exc:
        logging.error("Failed to initialize Dataverse client for dry run: %s", exc)
        return 1

    current_year_doi = client.get_year_doi(current_year)
    if not current_year_doi:
        logging.info(
            "No DOI currently exists for %s; a non-dry run would create it.",
            current_year,
        )

    failures: list[tuple[Path, Exception]] = []
    if args.update_historical:
        primary_counts, primary_failures = _plan_files(
            client, primary_files, data_dir, client.primary_doi, args
        )
        primary_counts.update(
            _plan_stale_remote_files(
                client, client.primary_doi, primary_files, data_dir, "Primary", args
            )
        )
        _log_plan_summary("Primary", primary_counts)
        if not _log_draft_publish_plan(client, client.primary_doi, "Primary", args):
            return 1
        failures.extend(primary_failures)

    if current_year_doi:
        current_counts, current_failures = _plan_files(
            client, current_year_files, data_dir, current_year_doi, args
        )
        current_counts.update(
            _plan_stale_remote_files(
                client,
                current_year_doi,
                current_year_files,
                data_dir,
                "Current-year",
                args,
            )
        )
        _log_plan_summary("Current-year", current_counts)
        if not _log_draft_publish_plan(
            client,
            current_year_doi,
            "Current-year",
            args,
        ):
            return 1
        failures.extend(current_failures)

    if args.deaccession_old_year_dois:
        protected_dois = {client.primary_doi, current_year_doi}
        old_year_dois = {
            title: doi
            for title, doi in client.get_all_dois().items()
            if doi not in protected_dois
        }
        if old_year_dois:
            for title, doi in old_year_dois.items():
                logging.info("Would deaccession old DOI %s (%s)", doi, title)
        else:
            logging.info("No old year DOIs would be deaccessioned.")

    if failures:
        logging.error("Dry run failed for %d file(s).", len(failures))
        return 1

    return 0


def _publish_if_changed(
    client: DataverseClient,
    doi: str,
    changed: int,
    release_type: str,
    label: str,
    args: argparse.Namespace,
) -> int:
    has_draft = False
    if not changed and args.publish_draft_datasets:
        try:
            has_draft = client.has_draft_version(doi, timeout=args.timeout)
        except Exception as exc:
            logging.error(
                "Failed to check draft status for %s DOI %s: %s",
                label,
                doi,
                exc,
            )
            return 1

    if not changed:
        if not has_draft:
            if args.publish_draft_datasets:
                logging.info(
                    "No %s file changes or draft dataset detected; skipping publish.",
                    label,
                )
            else:
                logging.info("No %s file changes detected; skipping publish.", label)
            return 0
        logging.info(
            "No %s file changes detected, but a draft dataset exists; publishing because "
            "--publish-draft-datasets was passed.",
            label,
        )

    try:
        logging.info("Publishing %s DOI %s (%s)", label, doi, release_type)
        client.publish_dataset(doi, release_type=release_type, timeout=args.timeout)
    except Exception as exc:
        logging.error("Failed to publish %s DOI %s: %s", label, doi, exc)
        logging.error(
            "After fixing the underlying issue, rerun with --publish-draft-datasets "
            "to publish any remaining draft dataset."
        )
        return 1
    return 0


def _maybe_deaccession_old_year_dois(
    client: DataverseClient,
    current_year_doi: str,
    args: argparse.Namespace,
) -> int:
    if not args.deaccession_old_year_dois:
        return 0

    protected_dois = {client.primary_doi, current_year_doi}
    old_year_dois = {
        title: doi
        for title, doi in client.get_all_dois().items()
        if doi not in protected_dois
    }

    if not old_year_dois:
        logging.info(
            "No old year DOIs found to deaccession; only primary/current-year DOIs remain."
        )
        return 0

    for title, doi in old_year_dois.items():
        try:
            logging.info("Deaccessioning old year DOI %s (%s)", doi, title)
            client.deaccession_dataset(
                doi,
                reason=args.deaccession_reason,
                timeout=args.timeout,
            )
        except Exception as exc:
            logging.error("Failed to deaccession old DOI %s (%s): %s", doi, title, exc)
            return 1

    return 0


def main() -> int:
    init_logging("07")
    args = _parse_args()
    current_year = get_current_year()

    try:
        data_dir = _validate_directory(args.data_dir)
        files = _discover_files(data_dir)
        codebook = _load_codebook(data_dir)
    except Exception as exc:
        logging.error("Cannot prepare Dataverse maintenance run: %s", exc)
        return 1

    if not files:
        logging.error("No files found under %s", data_dir)
        return 1

    primary_files, current_year_files = _partition_files(files, current_year)
    logging.info("Discovered %d file(s) under %s", len(files), data_dir)
    logging.info("  * Primary DOI target file count: %d", len(primary_files))
    logging.info("  * Current-year DOI target file count: %d", len(current_year_files))
    logging.info("  * Current calendar year: %s", current_year)

    if args.dry_run:
        return _run_dry_run(
            args, primary_files, current_year_files, data_dir, current_year
        )

    try:
        client = _build_client(args)
    except Exception as exc:
        logging.error("Failed to initialize Dataverse client: %s", exc)
        return 1

    current_year_doi = client.get_year_doi(current_year)
    if not current_year_doi:
        logging.error("DataverseClient did not provide a DOI for %s", current_year)
        return 1

    logging.info("Primary DOI: %s", client.primary_doi)
    logging.info("%s DOI: %s", current_year, current_year_doi)

    if args.update_historical:
        primary_counts, primary_failures, primary_changed_files = _upload_files(
            client, primary_files, data_dir, codebook, client.primary_doi, args
        )
        if args.delete_stale_remote_files:
            primary_delete_counts, primary_delete_failures = _delete_stale_remote_files(
                client, client.primary_doi, primary_files, data_dir, "Primary", args
            )
            primary_counts.update(primary_delete_counts)
        else:
            primary_delete_failures = []
    else:
        logging.info("Skipping primary DOI update; pass --update-historical to run it.")
        primary_counts = Counter()
        primary_failures = []
        primary_delete_failures = []

    current_counts, current_failures, _current_changed_files = _upload_files(
        client, current_year_files, data_dir, codebook, current_year_doi, args
    )
    if args.delete_stale_remote_files:
        current_delete_counts, current_delete_failures = _delete_stale_remote_files(
            client, current_year_doi, current_year_files, data_dir, "Current-year", args
        )
        current_counts.update(current_delete_counts)
    else:
        current_delete_failures = []

    if args.update_historical:
        _log_upload_summary("Primary", primary_counts)
    _log_upload_summary("Current-year", current_counts)

    failures = primary_failures + current_failures
    if failures:
        logging.error("%d file(s) failed:", len(failures))
        for local_path, exc in failures:
            logging.error("  %s: %s", _dataverse_path(local_path, data_dir), exc)
        return 1

    delete_failures = primary_delete_failures + current_delete_failures
    if delete_failures:
        logging.error("%d stale remote file delete(s) failed:", len(delete_failures))
        for remote_path, exc in delete_failures:
            logging.error("  %s: %s", remote_path, exc)
        return 1

    primary_changed = _changed_count(primary_counts)
    current_changed = _changed_count(current_counts)

    primary_release_type = "major"
    if args.update_historical:
        if _publish_if_changed(
            client,
            client.primary_doi,
            primary_changed,
            primary_release_type,
            "primary",
            args,
        ):
            return 1

    if _publish_if_changed(
        client,
        current_year_doi,
        current_changed,
        "major",
        "current-year",
        args,
    ):
        return 1

    if _maybe_deaccession_old_year_dois(client, current_year_doi, args):
        return 1

    logging.info("Dataverse maintenance run complete.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
