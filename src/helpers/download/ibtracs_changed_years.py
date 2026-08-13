#!/usr/bin/env python3
"""Report IBTrACS years affected by changes between two CSV files."""

import csv
import sys
from collections import Counter, defaultdict
from pathlib import Path


def iso_year(value):
    value = (value or "").strip()
    if len(value) >= 4 and value[:4].isdigit():
        return int(value[:4])
    return None


def read_ibtracs(path):
    with Path(path).open(newline="", encoding="utf-8-sig") as fh:
        reader = csv.DictReader(fh)
        fieldnames = tuple(reader.fieldnames or ())
        units_row = next(reader, None)
        rows = list(reader)

    rows_by_sid = defaultdict(list)
    for row in rows:
        sid = (row.get("SID") or "").strip()
        if sid:
            rows_by_sid[sid].append(row)

    return fieldnames, units_row, rows_by_sid


def row_key(row, fieldnames):
    return tuple((field, row.get(field, "")) for field in fieldnames)


def start_year(rows):
    years = [iso_year(row.get("ISO_TIME")) for row in rows]
    years = [year for year in years if year is not None]
    return min(years) if years else None


def observation_years(rows):
    return {
        year
        for year in (iso_year(row.get("ISO_TIME")) for row in rows)
        if year is not None
    }


def all_start_years(rows_by_sid):
    return {
        year
        for year in (start_year(rows) for rows in rows_by_sid.values())
        if year is not None
    }


def all_observation_years(rows_by_sid):
    years = set()
    for rows in rows_by_sid.values():
        years.update(observation_years(rows))
    return years


def changed_years(old_file, new_file):
    old_fields, old_units, old_by_sid = read_ibtracs(old_file)
    new_fields, new_units, new_by_sid = read_ibtracs(new_file)

    best_track_years = set()
    wind_radii_years = set()

    if old_fields != new_fields or old_units != new_units:
        # A schema or units-row change can affect parsing broadly; invalidate all
        # years represented in either file rather than guessing narrower impacts.
        best_track_years.update(all_start_years(old_by_sid))
        best_track_years.update(all_start_years(new_by_sid))
        wind_radii_years.update(all_observation_years(old_by_sid))
        wind_radii_years.update(all_observation_years(new_by_sid))
    else:
        all_sids = set(old_by_sid) | set(new_by_sid)
        for sid in all_sids:
            old_rows = old_by_sid.get(sid, [])
            new_rows = new_by_sid.get(sid, [])
            old_counter = Counter(row_key(row, old_fields) for row in old_rows)
            new_counter = Counter(row_key(row, new_fields) for row in new_rows)

            if old_counter == new_counter:
                continue

            old_start_year = start_year(old_rows)
            new_start_year = start_year(new_rows)
            if old_start_year is not None:
                best_track_years.add(old_start_year)
            if new_start_year is not None:
                best_track_years.add(new_start_year)

            changed_old_rows = old_counter - new_counter
            changed_new_rows = new_counter - old_counter
            for row_counter in (changed_old_rows, changed_new_rows):
                for row_tuple in row_counter:
                    row = dict(row_tuple)
                    year = iso_year(row.get("ISO_TIME"))
                    if year is not None:
                        wind_radii_years.add(year)

    if not best_track_years and not wind_radii_years:
        # The raw file changed but no row-level impact was identifiable. The
        # safest fallback is to invalidate all represented years.
        best_track_years.update(all_start_years(old_by_sid))
        best_track_years.update(all_start_years(new_by_sid))
        wind_radii_years.update(all_observation_years(old_by_sid))
        wind_radii_years.update(all_observation_years(new_by_sid))

    return best_track_years, wind_radii_years


def main():
    if len(sys.argv) != 3:
        print(
            "Usage: ibtracs_changed_years.py OLD_IBTRACS_CSV NEW_IBTRACS_CSV",
            file=sys.stderr,
        )
        return 2

    best_track_years, wind_radii_years = changed_years(sys.argv[1], sys.argv[2])
    print("BT04 " + " ".join(str(year) for year in sorted(best_track_years)))
    print("WR05 " + " ".join(str(year) for year in sorted(wind_radii_years)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
