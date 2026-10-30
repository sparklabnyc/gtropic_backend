"""Send a pipeline status notification email over SMTP.

Invoked by run_gtropic_pipeline.sh at the very end of a run (success or
failure) to alert maintainers. Reads SMTP credentials and recipients from
smtp_config.json, a runtime secret staged by docker_entrypoint.sh.
"""

# Package imports --------------------------------------------------------------
import argparse
import logging
import smtplib
import socket
from email.message import EmailMessage
from pathlib import Path

from helpers.utils import ROOT_DIR, init_logging, read_json

SMTP_CONFIG_PATH = ROOT_DIR / "smtp_config.json"
REQUIRED_FIELDS = [
    "smtp_host",
    "smtp_port",
    "smtp_username",
    "smtp_password",
    "from_address",
    "recipients",
]

# Caps on how much log content ever gets pulled into memory or into an email.
# Steps in this pipeline can run for hours and print a lot; none of that is
# useful in a notification email, and an unbounded read risks memory blowup
# if a step is stuck in a runaway print loop.
MAX_TAIL_READ_BYTES = 5 * 1024 * 1024  # only ever read the last 5MB off disk
MAX_EXCERPT_LINES = 150
MAX_EXCERPT_CHARS = 12_000


# Log parsing -------------------------------------------------------------------
def read_log_tail(log_file: Path, max_bytes: int = MAX_TAIL_READ_BYTES) -> str:
    """Read up to the last `max_bytes` of a (possibly large) log file."""
    size = log_file.stat().st_size
    with log_file.open("rb") as f:
        if size > max_bytes:
            f.seek(size - max_bytes)
        data = f.read()
    return data.decode("utf-8", errors="replace")


def read_log_attachment(log_file: Path) -> str:
    """Return the log text to attach, keeping only its end if it is over the cap."""
    text = read_log_tail(log_file)
    if log_file.stat().st_size > MAX_TAIL_READ_BYTES:
        return f"[... only the last {MAX_TAIL_READ_BYTES} bytes attached ...]\n{text}"
    return text


def extract_error_excerpt(log_file: Path | None, error_step: str | None) -> str | None:
    """Pull the failing step's output out of the pipeline log.

    Not every failure logs an ERROR-level line before it happens: an uncaught
    Python exception prints a plain traceback, Rscript's own fatal-error dump
    has no emoji, and a raw shell tool failure (curl, jq, gdal, ...) just
    prints whatever that tool wrote to stderr. None of that is tagged, so
    filtering by the ERROR emoji would silently drop most real error content.

    Instead this scopes the excerpt structurally: run_gtropic_pipeline.sh
    prints a `print_header "Running script: <step>"` marker immediately
    before each step starts, and that marker never gets a matching
    "Completed script" line if the step is the one that failed. Everything
    from that marker to end-of-file is exactly what the failing step printed,
    regardless of which language or tool produced it.
    """
    if not log_file or not log_file.exists():
        return None

    tail = read_log_tail(log_file)
    lines = tail.splitlines()

    start = 0
    if error_step:
        marker = f"Running script: {error_step}"
        for i, line in enumerate(lines):
            if marker in line:
                start = (
                    i  # each step runs once per pipeline run, so this is the only match
                )
    excerpt_lines = lines[start:]

    if len(excerpt_lines) > MAX_EXCERPT_LINES:
        omitted = len(excerpt_lines) - MAX_EXCERPT_LINES
        excerpt_lines = [
            f"[... {omitted} earlier line(s) omitted ...]",
            *excerpt_lines[-MAX_EXCERPT_LINES:],
        ]

    excerpt = "\n".join(excerpt_lines)
    if len(excerpt) > MAX_EXCERPT_CHARS:
        excerpt = "[... truncated ...]\n" + excerpt[-MAX_EXCERPT_CHARS:]

    return excerpt or None


# Message construction ----------------------------------------------------------
def build_message(
    status: str, log_file: str | None, error_step: str | None, config: dict
) -> EmailMessage:
    hostname = socket.gethostname()
    status_label = "SUCCEEDED" if status == "success" else "FAILED"
    log_path = Path(log_file) if log_file else None

    body_lines = [f"gtropic pipeline run {status_label.lower()} on host {hostname}."]
    if status == "failure" and error_step:
        body_lines.append(f"Failed step: {error_step}")
    if log_file:
        body_lines.append(f"Log file: {log_file}")

    if status == "failure":
        excerpt = extract_error_excerpt(log_path, error_step)
        if excerpt:
            body_lines.append("")
            body_lines.append(
                "--- Error output (see attached log for complete context) ---"
            )
            body_lines.append(excerpt)

    msg = EmailMessage()
    msg["Subject"] = f"[gtropic-pipeline] Run {status_label} on {hostname}"
    msg["From"] = config["from_address"]
    msg["To"] = ", ".join(config["recipients"])
    msg.set_content("\n".join(body_lines))
    if log_path and log_path.exists():
        msg.add_attachment(read_log_attachment(log_path), filename=log_path.name)
    return msg


# Sending -------------------------------------------------------------------
def send_email(msg: EmailMessage, config: dict) -> None:
    with smtplib.SMTP(
        config["smtp_host"], int(config["smtp_port"]), timeout=30
    ) as server:
        server.starttls()
        server.login(config["smtp_username"], config["smtp_password"])
        server.send_message(msg)


# Entrypoint ------------------------------------------------------------------
def main():
    parser = argparse.ArgumentParser(
        description="Send a pipeline status notification email"
    )
    parser.add_argument("--status", choices=["success", "failure"], required=True)
    parser.add_argument("--log-file", default=None)
    parser.add_argument("--error-step", default=None)
    args = parser.parse_args()

    init_logging("08")

    config = read_json(SMTP_CONFIG_PATH, required_fields=REQUIRED_FIELDS)
    msg = build_message(args.status, args.log_file, args.error_step, config)

    try:
        send_email(msg, config)
        logging.info(f"Notification email sent to {config['recipients']}")
    except Exception as e:
        # A failed notification should never mask the pipeline's real exit code,
        # so log and swallow rather than raising.
        logging.error(f"Failed to send notification email: {e}")


if __name__ == "__main__":
    main()
