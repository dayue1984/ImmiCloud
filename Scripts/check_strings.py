#!/usr/bin/env python3
"""Sanity checks for the Chinese string table.

Checks:
  1. duplicate keys — a Swift dictionary literal with duplicate keys traps at runtime
     ("Dictionary literal contains duplicate keys"), i.e. a crash on first launch
     rather than a compile error.
  2. format-specifier mismatch between the English key and its translation — a
     mistyped %d/%s combination crashes in String(format:) at runtime.
  3. (optional) every literal passed to T("…") exists in the table. Run with --strict
     to make missing entries fail the build.

Usage: python3 Scripts/check_strings.py [--strict]
"""
import collections
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TABLE = ROOT / "ImmiCloud/Core/ChineseStrings.swift"

SPECIFIER = re.compile(r"%(?:\d+\$)?[-+ #0]*\d*(?:\.\d+)?(?:hh|h|ll|l|q|L|z|t|j)?[@dDuUxXoOfeEgGcCsSpaA]")


def unescape(value: str) -> str:
    return value.replace('\\"', '"').replace("\\n", "\n").replace("\\\\", "\\")


def parse_table(text: str):
    """Return [(key, value)] in file order."""
    entries = []
    pattern = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*:\s*"((?:[^"\\]|\\.)*)"\s*,?\s*$', re.M)
    for match in pattern.finditer(text):
        entries.append((unescape(match.group(1)), unescape(match.group(2))))
    return entries


def swift_literals():
    """Every literal used as T("…") anywhere in the sources."""
    used = collections.Counter()
    for file in ROOT.glob("ImmiCloud/**/*.swift"):
        source = file.read_text(errors="ignore")
        for match in re.finditer(r'\bT\(\s*"((?:[^"\\]|\\.)*)"\s*\)', source):
            used[unescape(match.group(1))] += 1
    return used


def main() -> int:
    strict = "--strict" in sys.argv[1:]
    text = TABLE.read_text()
    entries = parse_table(text)
    keys = [key for key, _ in entries]
    failed = False

    dupes = [key for key, count in collections.Counter(keys).items() if count > 1]
    if dupes:
        failed = True
        print(f"{len(dupes)} duplicate key(s) in ChineseStrings.swift:")
        for key in dupes:
            print(f"  {key}")

    for key, value in entries:
        if sorted(SPECIFIER.findall(key)) != sorted(SPECIFIER.findall(value)):
            failed = True
            print("Format specifier mismatch:")
            print(f"  {key}")
            print(f"  {value}")

    table = dict(entries)
    used = swift_literals()
    missing = sorted(key for key in used if key not in table)
    if missing:
        print(f"{len(missing)} string(s) passed to T() have no Chinese translation:")
        for key in missing:
            print(f"  {key}")
        if strict:
            failed = True

    print(f"ChineseStrings: {len(keys)} keys, {len(dupes)} duplicates, "
          f"{len(missing)} missing translations, {len(used)} literals used in code.")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
