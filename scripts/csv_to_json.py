"""Convert a CSV export (Apollo, Clay, HubSpot, etc.) into the JSON array that
import_lead_batch() expects. Handy for testing or bulk loads from the command line.

Usage: python3 scripts/csv_to_json.py leads.csv > leads.json
"""
import csv
import json
import sys


def main(path: str) -> None:
    with open(path, newline="", encoding="utf-8-sig") as fh:
        rows = [{k: v for k, v in row.items() if k} for row in csv.DictReader(fh)]
    print(json.dumps(rows))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: csv_to_json.py <file.csv>")
    main(sys.argv[1])
