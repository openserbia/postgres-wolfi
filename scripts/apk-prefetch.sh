#!/bin/sh
# SPDX-FileCopyrightText: 2026 OpenSerbia
# SPDX-License-Identifier: MIT
# Build-time only (bind-mounted by the Dockerfile, never copied into the image).
#
# usage: apk-prefetch.sh <apk-cache-dir> <package>...
#
# apk-tools 2.x downloads packages one at a time over a fresh connection each,
# so a cold build spent ~0.5 s per package on round trips alone. This resolves
# the exact install plan (`apk add --simulate`), then fetches whatever is not
# already in the cache with several `apk fetch` processes in parallel, and files
# each download under the name apk's own cache uses (name-version.<first 4 bytes
# of the index checksum, hex>.apk). The real `apk add` that follows finds them
# there and still verifies every package against the index and its signature.
# `apk fetch` in apk-tools 2.14 rejects version-pinned specs, so packages are
# fetched by name and a download is only kept when it is the planned version.
#
# Best effort: a failed prefetch only costs speed, so problems are reported and
# the script exits 0; `apk add` downloads anything that is still missing.
# Needs a fresh index in <apk-cache-dir> (apk update --cache-dir ...).
set -eu

[ "$#" -ge 2 ] || { echo "usage: $0 <apk-cache-dir> <package>..." >&2; exit 2; }
cache=$1
shift
jobs=${APK_PREFETCH_JOBS:-8}

# Inside the cache dir so the final mv is a rename on the same filesystem: a
# cache entry is either complete or absent, never half-written.
tmp=$(mktemp -d "$cache/.prefetch.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

# "name version" per package apk would install.
apk add --simulate --cache-dir "$cache" "$@" 2>/dev/null \
  | sed -n 's/^([0-9]*\/[0-9]*) Installing \([^ ]*\) (\([^)]*\))$/\1 \2/p' > "$tmp/plan"
if [ ! -s "$tmp/plan" ]; then
  echo "apk-prefetch: empty install plan, nothing to prefetch" >&2
  exit 0
fi

# "name version checksum" for every planned package, joined in one awk pass over
# the cached indexes (plan first, then the index records).
for idx in "$cache"/APKINDEX.*.tar.gz; do
  [ -f "$idx" ] || continue
  tar -xzOf "$idx" APKINDEX
done | awk -v planfile="$tmp/plan" '
  BEGIN {
    while ((getline line < planfile) > 0) { split(line, f, " "); want[f[1] " " f[2]] = 1 }
    RS = ""; FS = "\n"
  }
  { p = v = c = ""
    for (i = 1; i <= NF; i++) {
      k = substr($i, 1, 2)
      if (k == "P:") p = substr($i, 3)
      else if (k == "V:") v = substr($i, 3)
      else if (k == "C:") c = substr($i, 3)
    }
    if ((p " " v) in want && c != "") { print p, v, c; delete want[p " " v] } }' > "$tmp/joined"

: > "$tmp/want"
: > "$tmp/names"
while read -r name ver csum; do
  case $csum in Q1*) ;; *) continue ;; esac
  hex=$(printf '%s' "${csum#Q1}" | base64 -d 2>/dev/null | od -An -tx1 -N4 | tr -d ' \n')
  [ "${#hex}" -eq 8 ] || continue
  final="$cache/$name-$ver.$hex.apk"
  [ -s "$final" ] && continue
  printf '%s\n' "$name" >> "$tmp/want"
  printf '%s %s %s\n' "$name" "$ver" "$final" >> "$tmp/names"
done < "$tmp/joined"

total=$(wc -l < "$tmp/plan")
need=$(wc -l < "$tmp/want")
if [ "$need" -eq 0 ]; then
  echo "apk-prefetch: all $total packages already cached" >&2
  exit 0
fi

mkdir "$tmp/dl"
# One round: every `apk fetch` re-parses the whole index (~1 s of CPU), so
# split the list into at most $jobs batches instead of many small ones.
per=$(( (need + jobs - 1) / jobs ))
if ! xargs -n "$per" -P "$jobs" apk fetch --quiet --cache-dir "$cache" -o "$tmp/dl" < "$tmp/want"; then
  echo "apk-prefetch: some downloads failed; apk add will fetch them" >&2
fi

got=0
while read -r name ver final; do
  if [ -s "$tmp/dl/$name-$ver.apk" ]; then
    mv "$tmp/dl/$name-$ver.apk" "$final"
    got=$((got + 1))
  fi
done < "$tmp/names"
echo "apk-prefetch: fetched $got of $need missing ($total in plan) with $jobs parallel jobs" >&2
