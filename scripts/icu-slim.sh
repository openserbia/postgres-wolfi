#!/bin/sh
# SPDX-FileCopyrightText: 2026 OpenSerbia
# SPDX-License-Identifier: MIT
# Build-time only (bind-mounted by the Dockerfile, never copied into the image).
#
# usage: icu-slim.sh
#
# Strips sections PostgreSQL never reads from Wolfi's ICU data archive
# (/usr/share/icu/*/icudt*l.dat): currency/zone/region/lang/unit display names,
# rule-based number formatting, break iterators, transliterators, and legacy
# charset converters. Every ICU collation (coll/*, ucadata.icu) and Unicode
# normalization/property table is kept, so all 178 ICU collations work as
# before while the data file drops from ~33.6 MB to ~7.7 MB.
#
# Fails closed: errors out if no ICU archive is found, nothing is dropped, the
# archive does not shrink, or root collation data disappears.
set -eu

found=0
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
drop="$tmpdir/drop.lst"

for dat in /usr/share/icu/*/icudt*.dat; do
  [ -f "$dat" ] || continue
  found=$((found + 1))

  before=$(wc -c < "$dat")
  icupkg -l "$dat" \
    | grep -E '^(curr|zone|region|lang|unit|rbnf|brkitr|translit)/|\.cnv$|\.spp$|\.brk$|\.cfu$' \
    > "$drop" || true

  if [ ! -s "$drop" ]; then
    echo "icu-slim: no droppable sections matched in $dat" >&2
    exit 1
  fi

  icupkg -r "$drop" "$dat"
  after=$(wc -c < "$dat")

  if [ "$after" -eq 0 ] || [ "$after" -ge "$before" ]; then
    echo "icu-slim: expected $dat to shrink ($before -> $after)" >&2
    exit 1
  fi

  list=$(icupkg -l "$dat")
  for req in coll/root.res coll/ucadata.icu; do
    if ! printf '%s\n' "$list" | grep -qxF "$req"; then
      echo "icu-slim: required item $req missing from $dat after slim" >&2
      exit 1
    fi
  done

  echo "icu-slim: $dat $before -> $after bytes" >&2
done

if [ "$found" -eq 0 ]; then
  echo "icu-slim: no /usr/share/icu/*/icudt*.dat archive found" >&2
  exit 1
fi
