# SPDX-FileCopyrightText: 2026 OpenSerbia
# SPDX-License-Identifier: MIT
# postgres-wolfi — PostgreSQL (major via PG_MAJOR build arg; 18/19) on
# Chainguard Wolfi (glibc, perl-free, daily-patched).
# Layer-1 non-root: the entrypoint starts as root, fixes PGDATA ownership, then
# drops to the postgres user (70:70) via su-exec (symlinked as gosu for the
# vendored entrypoint) to run the postmaster. Fully-rootless (USER postgres) is
# a planned Phase-2 flip — see README.
# :latest is deliberate — wolfi-base is daily-patched; pinning would freeze out those patches.
# hadolint ignore=DL3007
FROM cgr.dev/chainguard/wolfi-base:latest

# PG_MAJOR selects the PostgreSQL major line. Default 19; the CI build matrix
# overrides it per image (--build-arg PG_MAJOR=NN). CI builds 18 and 19. 16 and
# 17 still resolve, but Wolfi moved them to Chainguard's paid repo on 2026-06-08
# and the public packages are frozen, so those lines are retired.
ARG PG_MAJOR=19

# Wolfi packages: glibc, NO perl (the source of the Debian CRITs we're escaping).
# su-exec (17 KB C binary, MIT) replaces gosu (1.9 MB Go binary) via a /usr/bin/gosu
# symlink so the vendored docker-entrypoint.sh stays untouched.
# cyrus-sasl-mit-libs satisfies libldap's libsasl2 dep using the MIT krb5 libs
# PostgreSQL already links, avoiding a duplicate Heimdal Kerberos + readline +
# lmdb stack.
# -contrib supplies the extensions the databases use (pg_stat_statements,
# pgcrypto, uuid-ossp, + citext/hstore/pg_trgm/... headroom) — without it a
# restore dies on the first CREATE EXTENSION.
# xz is listed explicitly because it owns /usr/bin/xzcat, which the entrypoint
# uses for *.sql.xz init scripts (nothing else in the package set pulls it in).
#
# Size slimming (all in this single RUN so removed bytes never land in a layer):
#   1. JIT is dropped. postgresql-NN-base hard-depends on libLLVM (~150 MB
#      installed, ~53 MiB to download) solely for the optional llvmjit.so
#      provider. scripts/no-jit-stub.sh installs an empty local package that
#      provides libLLVM's soname, so libLLVM is never downloaded at all; the
#      provider and its bitcode are deleted. With llvmjit.so absent, PostgreSQL
#      disables JIT on its own (pg_jit_available() = false) and runs interpreted.
#   2. ecpg-NN (embedded SQL C precompiler) and pgxs (extension build system) are
#      build-time tools unused at runtime.
#   3. scripts/apk-purge.sh removes the stub, ecpg-NN (and libLLVM, should it
#      ever get installed anyway) plus everything only they needed from disk,
#      the apk DB and /etc/apk/world, then verifies every surviving ELF links.
#   4. scripts/icu-slim.sh strips non-PostgreSQL sections (currency/zone/region/
#      unit/rbnf/brkitr/translit/legacy .cnv) from Wolfi's ICU data archive while
#      keeping all 178 ICU collations intact (~33.6 MB -> ~7.7 MB), using the
#      `icu` tools package (icupkg), deleted again in the same layer.
#
# Downloads: /var/cache/apk is a BuildKit cache mount, never part of the image.
# `apk update` fetches a fresh APKINDEX every build, so a cached .apk is only
# reused while it is the exact version (and checksum) the current index names.
# On a cold cache scripts/apk-prefetch.sh downloads the install plan in
# parallel (apk-tools 2 fetches one package per connection, serially); the real
# `apk add` still verifies every package. One cache per major with
# sharing=locked: the 18 and 19 legs build concurrently on one shared daemon.
# DL3018 (pin apk versions) suppressed: the package set is parameterized by PG_MAJOR and Wolfi's
# rolling repo IS the patch-delivery channel — pinning versions would freeze out security updates.
# hadolint ignore=DL3018
RUN --mount=type=bind,source=scripts/apk-purge.sh,target=/tmp/apk-purge.sh \
    --mount=type=bind,source=scripts/apk-prefetch.sh,target=/tmp/apk-prefetch.sh \
    --mount=type=bind,source=scripts/no-jit-stub.sh,target=/tmp/no-jit-stub.sh \
    --mount=type=bind,source=scripts/icu-slim.sh,target=/tmp/icu-slim.sh \
    --mount=type=cache,id=postgres-wolfi-apk-${PG_MAJOR},target=/var/cache/apk,sharing=locked \
    set -- \
      postgresql-${PG_MAJOR} \
      postgresql-${PG_MAJOR}-client \
      postgresql-${PG_MAJOR}-contrib \
      cyrus-sasl-mit-libs \
      su-exec \
      tzdata \
      bash \
      xz \
      icu \
 && apk update --quiet --cache-dir /var/cache/apk \
 && sh /tmp/no-jit-stub.sh "${PG_MAJOR}" /var/cache/apk \
 && sh /tmp/apk-prefetch.sh /var/cache/apk "$@" \
 && apk add --cache-dir /var/cache/apk "$@" \
 && sh /tmp/icu-slim.sh \
 && apk del --no-cache icu \
 && rm -rf /usr/lib/postgresql${PG_MAJOR}/llvmjit* /usr/lib/postgresql${PG_MAJOR}/bitcode /usr/lib/postgresql${PG_MAJOR}/pgxs \
 && set -- "ecpg-${PG_MAJOR}" \
 && for p in postgres-wolfi-no-jit libLLVM; do \
      if apk info -e "$p" >/dev/null 2>&1; then set -- "$@" "$p"; fi; \
    done \
 && sh /tmp/apk-purge.sh "$@" \
 && ln -s su-exec /usr/bin/gosu \
 && find /usr/lib -maxdepth 1 -type d -name 'llvm-*' -empty -delete

# Wolfi's postgresql-${PG_MAJOR} apk does NOT create a postgres user. Create it with the
# busybox addgroup/adduser already present (avoids pulling the heavier `shadow`).
RUN addgroup -g 70 postgres \
 && adduser -u 70 -G postgres -H -D -s /bin/sh postgres

ENV PGDATA=/var/lib/postgresql/data \
    LANG=C.UTF-8 \
    PG_MAJOR=$PG_MAJOR
RUN install -d -o postgres -g postgres -m 0700 "$PGDATA" \
 && install -d -o postgres -g postgres -m 0755 /docker-entrypoint-initdb.d

COPY --chmod=0755 docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh

EXPOSE 5432
STOPSIGNAL SIGINT
ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["postgres"]
