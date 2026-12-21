#!/bin/sh
# SPDX-FileCopyrightText: 2026 OpenSerbia
# SPDX-License-Identifier: MIT
#
# usage: trivy-gate.sh <image-ref>
#        trivy-gate.sh --refresh-db   (only refresh the shared DB; CI runs this
#                                      in the background during docker build)
#
# One Trivy scan of the image, then scripts/trivy-gate.awk decides the gate.
# Fails when Trivy itself fails, when the report is not a Wolfi image with at
# least one OS package, or when any CRITICAL vulnerability or secret is present.
# HIGH findings are printed and do not fail the build.
#
# The scan cache directory is per image ref under .trivycache/, so concurrent
# matrix legs on one runner do not share a locked Trivy cache. The
# vulnerability DB is downloaded once into a shared directory outside the
# workspace (actions/checkout wipes ignored files on every run), refreshed with
# --download-db-only (a no-op while the DB is inside its update window), and
# copied into the per-ref cache; the scan then runs with --skip-db-update. That
# replaced a ~150 MiB download per leg per run. Set TRIVY_GATE_DB_DIR to move
# the shared copy. A repo .trivyignore is not read: the gate writes an
# empty ignore file and passes that path. The file has to exist, because
# Trivy 0.74 exits when --ignorefile names a missing path. An empty file
# applies no ignores. Unfixed CRITICALs still fail (there is no --ignore-unfixed).
set -eu

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  echo "usage: $0 <image-ref> | --refresh-db" >&2
  exit 2
fi
ref=$1

root=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)

# Flags on the command line win, but drop env that would weaken this scan if a
# future Trivy build prefers the environment.
unset TRIVY_CACHE_DIR TRIVY_EXIT_CODE TRIVY_IGNOREFILE TRIVY_IGNORE_UNFIXED \
  TRIVY_OFFLINE_SCAN TRIVY_SEVERITY TRIVY_SKIP_DB_UPDATE TRIVY_DOWNLOAD_DB_ONLY \
  TRIVY_QUIET || true

# Shared DB: refresh under a lock so two legs on one host never write it at
# once. Each scan then gets its own copy (Trivy holds an exclusive lock on the
# DB file while scanning).
shared="${TRIVY_GATE_DB_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/postgres-wolfi/trivy}"
mkdir -p "$shared"
refresh_db() {
  trivy image --cache-dir "$shared" --download-db-only \
    --disable-telemetry --skip-version-check --quiet
}
if command -v flock >/dev/null 2>&1; then
  (flock 9 && refresh_db) 9>"$shared/.lock"
else
  refresh_db
fi
[ "$ref" = "--refresh-db" ] && exit 0

safe=$(printf '%s' "$ref" | tr -c 'A-Za-z0-9._-' '_')
cache="$root/.trivycache/$safe"
report=$(mktemp)

mkdir -p "$cache/db"
: > "$cache/no-ignore"
# The DB copy is ~2 GB; drop it after the scan instead of leaving one per ref.
trap 'rm -f "$report"; rm -rf "$cache/db"' EXIT
# --reflink makes the copy free on btrfs/xfs; BusyBox cp lacks the flag.
cp --reflink=auto "$shared/db/trivy.db" "$shared/db/metadata.json" "$cache/db/" 2>/dev/null \
  || cp "$shared/db/trivy.db" "$shared/db/metadata.json" "$cache/db/"

trivy image \
  --cache-dir "$cache" \
  --skip-db-update \
  --scanners vuln,secret \
  --pkg-types os,library \
  --disable-telemetry \
  --skip-version-check \
  --list-all-pkgs \
  --severity UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL \
  --exit-code 0 \
  --ignorefile "$cache/no-ignore" \
  --timeout 10m \
  --format json \
  --output "$report" \
  "$ref"

if [ ! -s "$report" ]; then
  echo "trivy-gate: Trivy wrote an empty report" >&2
  exit 1
fi

awk -f "$root/scripts/trivy-gate.awk" "$report"
