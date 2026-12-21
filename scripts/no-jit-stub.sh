#!/bin/sh
# SPDX-FileCopyrightText: 2026 OpenSerbia
# SPDX-License-Identifier: MIT
# Build-time only (bind-mounted by the Dockerfile, never copied into the image).
#
# usage: no-jit-stub.sh <pg-major> <apk-cache-dir>
#
# postgresql-NN-base declares a dependency on libLLVM's soname solely for the
# optional llvmjit.so JIT provider, which the image deletes. libLLVM is a
# ~53 MiB download (over half of everything the build fetches) that used to be
# installed and then purged again. This installs an empty local package that
# provides exactly the libLLVM sonames postgresql-NN-base asks for, so apk never
# downloads libLLVM (or libffi / the old libxml2 it drags in).
#
# The stub is installed on its own with --allow-untrusted (it is generated here,
# unsigned, and holds no files); every real package is still signature-checked by
# the normal `apk add` that follows. scripts/apk-purge.sh removes the stub from
# the apk database and /etc/apk/world in the same RUN, so the committed image,
# its SBOM and Trivy never see it.
#
# Needs a fresh index in <apk-cache-dir> (apk update --cache-dir ...). Exits 0
# without installing anything if postgresql-NN-base needs no libLLVM soname.
set -eu

[ "$#" -eq 2 ] || { echo "usage: $0 <pg-major> <apk-cache-dir>" >&2; exit 2; }
major=$1
cache=$2
name=postgres-wolfi-no-jit

sonames=$(apk info --cache-dir "$cache" -R "postgresql-$major-base" 2>/dev/null \
  | grep -E '^so:libLLVM\.so' | sort -u || true)
if [ -z "$sonames" ]; then
  echo "no-jit-stub: postgresql-$major-base needs no libLLVM soname; no stub" >&2
  exit 0
fi

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
{
  printf 'pkgname = %s\n' "$name"
  printf 'pkgver = 1-r0\n'
  printf 'pkgdesc = build-time stub, purged before the image layer is committed\n'
  printf 'arch = noarch\n'
  printf 'size = 0\n'
  for s in $sonames; do printf 'provides = %s=0\n' "$s"; done
} > "$dir/.PKGINFO"
(cd "$dir" && tar -cf - .PKGINFO) | gzip -9 > "$dir/$name.apk"

apk add --quiet --no-cache --allow-untrusted "$dir/$name.apk"
printf 'no-jit-stub: provides %s\n' "$(printf '%s' "$sonames" | tr '\n' ' ')" >&2
