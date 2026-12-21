<!--
SPDX-FileCopyrightText: 2026 OpenSerbia
SPDX-License-Identifier: MIT
-->
# Architecture

High-level design of `postgres-wolfi`: what it is, how the image is assembled,
how privileges are dropped at runtime, and how the build/release pipeline keeps
the result verifiable. For operator-facing usage see [`README.md`](../README.md);
for the security model and reporting see [`SECURITY.md`](../SECURITY.md); for the
structured argument that the security claims hold see
[`docs/assurance-case.md`](assurance-case.md).

## Goal & threat model

The official `postgres:18` image is Debian-based and carries `perl`, which drags
in CRITICAL CVEs that have no upstream fix on that base. `postgres-wolfi` exists
to escape those while staying free (no Chainguard subscription) and self-owned.

Design goals, in priority order:

- **Reduce attack surface vs `postgres:18`.** Build on Chainguard Wolfi (glibc,
  daily-patched packages), ship **no `perl`**, and install only the minimal
  package set PostgreSQL needs. Fewer packages → fewer CVEs → smaller blast
  radius.
- **Keep the supply chain verifiable.** Every pushed image is Trivy-gated on
  CRITICAL, carries an attested CycloneDX SBOM, and is cosign-signed (keyless,
  Sigstore / GitHub OIDC) so a consumer can prove provenance.
- **Stay free and self-owned.** No paid base image, no vendor lock-in; the whole
  pipeline runs on a public repo plus a self-hosted runner.

In scope: the image assembly (packages, user/permission model), the
build/release CI, and the signing/SBOM pipeline. **Out of scope:** PostgreSQL
*configuration* hardening (`postgresql.conf`, `pg_hba.conf`, TLS, roles,
secrets) — that is the operator's responsibility. See `SECURITY.md` for the full
can/cannot-expect contract.

## Image composition

`FROM cgr.dev/chainguard/wolfi-base`, then a single `apk add` layer. The major
is selected by a **`PG_MAJOR` build arg** (default `19`); the CI matrix builds
one image per supported major (currently `18`, `19`), so the table below is written
in terms of `${PG_MAJOR}`:

| Package                       | Why                                                        |
|-------------------------------|-----------------------------------------------------------|
| `postgresql-${PG_MAJOR}`      | the server (`postgres`, `initdb`)                          |
| `postgresql-${PG_MAJOR}-client`| client tooling (`psql`, `pg_dump`, …)                     |
| `postgresql-${PG_MAJOR}-contrib`| bundled extensions (`pg_stat_statements`, `pgcrypto`, `uuid-ossp`, …) so `CREATE EXTENSION` and restores work |
| `cyrus-sasl-mit-libs`         | satisfies `libldap`'s `libsasl2` dep with the MIT `krb5-libs` PostgreSQL already links, avoiding a duplicate Heimdal Kerberos + `readline` + `lmdb` stack |
| `su-exec`                     | 17 KB C privilege drop in the entrypoint (no `setuid` shell; symlinked at `/usr/bin/gosu` so the vendored entrypoint stays untouched) |
| `tzdata`                      | time-zone database                                         |
| `bash`                        | required by the vendored entrypoint script                |
| `xz`                          | `xzcat` for `*.sql.xz` init scripts (entrypoint contract) |

**No JIT, no LLVM, slimmed ICU, no build tools.** `postgresql-${PG_MAJOR}-base`
hard-depends on `libLLVM` (~150 MB installed, ~53 MiB to download, over half of
the unslimmed image) solely for the optional `llvmjit.so` JIT provider. Before
the install, `scripts/no-jit-stub.sh` registers an empty, locally generated
package that provides exactly the `libLLVM` sonames `postgresql-${PG_MAJOR}-base`
asks for, so apk never downloads `libLLVM` (or `libffi` and the older `libxml2`
it drags in). The stub is installed on its own with `--allow-untrusted`; every
real package is still signature-checked. The same `RUN` deletes `llvmjit*`, the
JIT bitcode, and `pgxs` (extension build headers), then runs
`scripts/apk-purge.sh` on the stub and `ecpg-${PG_MAJOR}` (and on `libLLVM`,
should it ever be installed anyway). That helper removes those packages plus
every dependency they alone needed: their files, their records in the apk
database and their `/etc/apk/world` entries, so the SBOM and Trivy describe
exactly what is on disk. It fails the build if any remaining ELF then has an
unresolved library. With the provider absent, PostgreSQL reports
`pg_jit_available() = false` and runs every query interpreted, as with
`jit = off`. `test/smoke.sh` asserts that, including a query forced through the
JIT path, and fails if `libLLVM` or the stub is present. In the same layer,
`scripts/icu-slim.sh` uses the `icu` tools package (`icupkg`, removed again) to
strip sections PostgreSQL never reads (currency,
zone, region, language, and unit display names; RBNF; break iterators;
transliterators; legacy `.cnv` codepages) from Wolfi's ICU data archive while
keeping all 178 ICU collations intact (~33.6 MB → ~7.7 MB); `test/smoke.sh`
verifies `unicode`, `sr-Latn-RS-x-icu`, and `de-DE-x-icu` collations. A derived
image that runs `apk add` will make apk reinstall `libLLVM` to satisfy the
declared dependency. JIT still stays off, because `llvmjit.so` is not restored;
run `apk fix postgresql-${PG_MAJOR}-base` to bring it back.

`PG_MAJOR` is also set as a runtime `ENV`, so the vendored entrypoint's
major-aware logic (data-layout / old-database checks) resolves correctly.

Wolfi's `postgresql-${PG_MAJOR}` apk does **not** create a `postgres` account, so the
image creates one explicitly with the busybox `addgroup`/`adduser` already
present (avoids pulling the heavier `shadow`):

- group `postgres` and user `postgres` at **uid:gid `70:70`** — matching the
  conventional Postgres uid so a data volume chowned for the official image
  stays usable.

Data and init layout:

- `PGDATA=/var/lib/postgresql/data`, created `0700` owned by `postgres`.
- `/docker-entrypoint-initdb.d` for first-boot init scripts (upstream contract).

The entrypoint is **vendored verbatim** from `docker-library/postgres` at a
pinned commit and copied to `/usr/local/bin/docker-entrypoint.sh`. It is never
hand-edited — only refreshed by deliberately bumping the pin — which preserves
drop-in compatibility with the official image's env contract (`POSTGRES_PASSWORD`,
`POSTGRES_USER`, `POSTGRES_DB`, `PGDATA`, `/docker-entrypoint-initdb.d`). The
provenance and license are recorded in `THIRD_PARTY_LICENSES.md`.

## Privilege model & entrypoint flow

The container starts as **root** only long enough to fix ownership of the data
directory (which may be a freshly-mounted volume), then permanently drops to the
unprivileged `postgres` user before the database ever runs:

```mermaid
flowchart TD
  start["container start, root"] --> entry["docker-entrypoint.sh"]
  entry --> own["fix ownership of $PGDATA"]
  own --> drop["su-exec postgres, uid:gid 70:70"]
  drop --> post["postmaster runs non-root"]
```

`su-exec` (symlinked as `/usr/bin/gosu` for the vendored entrypoint) is used
instead of a `setuid` helper so there is no privilege-escalation surface left in
the running container. The postmaster never holds root.

**Phase-2 plan:** flip to a fully-rootless image (`USER postgres`, no root phase
at all). That requires the data volume to arrive already owned by `70:70`, so it
is staged as a deliberate breaking change rather than folded in silently.

## Build & release pipeline

GitHub Actions, triggered **weekly (Monday 06:17 UTC)**, **manually
(workflow_dispatch)**, and **on push to `main`**. Only the first two release: a
push runs build, scan, SBOM and smoke, and skips push, sign, attest and the
manifest list. The build fans out as a **matrix over the
supported majors (currently `18`, `19`) × arches (`amd64`, `arm64`)** —
`fail-fast: false`, so one leg failing never aborts the others. Each leg builds
**natively** on a self-hosted runner of its architecture — routed by GitHub's
built-in `X64` / `ARM64` labels — so no QEMU is involved and the smoke test
exercises real hardware. Every stage below operates on that leg's built
image, and signing/attestation are done **by digest** (not by tag) so the
signature binds to exact bytes:

```mermaid
flowchart TD
  build["docker build"] --> scan["Trivy scan"]
  scan -->|CRITICAL, or not a Wolfi package set| fail["fail the build"]
  scan -->|"Wolfi packages, no CRITICAL; HIGH reported"| sbom["SBOM: syft to CycloneDX, sbom.cdx.json"]
  sbom --> smoke["smoke test"]
  smoke --> push["push to GHCR, per-arch scratch tag :NN-arch"]
  push --> sign["cosign sign, keyless, by digest"]
  sign --> attest["cosign attest the SBOM, by digest"]
```

A CRITICAL finding fails the build, and so does a report that is not a Wolfi
image with at least one OS package. A scan that recognized nothing used to
exit 0. HIGH findings are printed and do not fail the build. The
`ci` Taskfile target runs `lint → build → verify` (scan, SBOM and smoke in parallel) locally with
**no push**, mirroring the lint workflow plus everything up to the publish step.

Once all arch legs of a major succeed, a separate **`manifest` job** stitches the
per-arch images into the public multi-arch list — the rolling `:NN-latest` — with
`docker buildx imagetools create`, then cosign-signs the **manifest-list (index)
digest**. So `cosign verify :NN-latest` (which resolves to the index) passes,
and each arch child is independently signed and SBOM-attested.

Each per-arch push is a **single OCI image manifest** with **zstd-19 compressed
layers**, copied directly from the scanned local image via `skopeo` (`--format
oci --dest-compress-format zstd --dest-compress-level 19`), built with
BuildKit's default attestations off (`--provenance=false --sbom=false`). Left
on, BuildKit wraps the image in an index carrying an unsigned provenance blob.
The leg then signs that wrapper while the list references the inner manifest, so
the digest a runtime pulls is left unsigned. The push step fails if it ever sees
an index again, and the `manifest` job finishes by verifying, from the registry,
the index signature plus a signature and CycloneDX attestation on **every**
child the list references.

The job composes the list from the **digests** its build legs recorded this run,
never from the `:NN-<arch>` tags. Those tags are stable scratch pointers,
overwritten on every run, so resolving them would let a re-run splice a stale
arch into a fresh list. Each leg uploads its digest as a `digest-<pg>-<arch>`
artifact only after it has passed scan+smoke, pushed, signed and attested — so
the artifact's existence *is* the leg's pass certificate, and a major missing
either arch publishes nothing.

After that upload, the leg counts `pkg:apk` components in the attested CycloneDX
SBOM and stores the row as `dep-count-<pg>-<arch>`. The count is bookkeeping for
the charts on the `metrics` branch: it runs with `continue-on-error`, so a
failure does not fail the leg and does not withhold the digest token. The
`dep-history` workflow merges those rows and redraws the charts. `metrics` is
not the default branch, so the `main` ruleset does not cover it and the
workflow token can push the charts there. The ruleset still rejects a push to
`main` from that token.

> [!CAUTION]
> **Never enable GHCR's "delete untagged versions" retention on this package.**
> A published image and the corresponding child of the `:NN-latest` manifest list
> share one manifest digest (the index references children *by digest*), and GHCR
> can only delete whole versions, not just a tag pointer.
>
> Because `:NN-latest` and `:NN-<arch>` are the only tags and all of them are
> rolling, **every previous build becomes untagged as soon as the next one
> publishes**. Those untagged manifests are exactly what digest pins resolve to.
> Pruning untagged versions would therefore break every `@sha256:…` pin any
> consumer has ever recorded, not just old ones. See the GC note in
> [`releasing.md`](releasing.md).

## Reproducing a build

Anyone who clones a commit can re-run the pipeline. That run does not produce
the image digest the weekly build published for that commit.

```bash
git checkout <commit>
devbox shell
docker build --pull --provenance=false --sbom=false \
  --build-arg PG_MAJOR=19 -t local:19 .
devbox run -- task verify REF=local:19 PG_MAJOR=19
```

Pinned, so the recipe itself does not drift:

- the `Dockerfile` and its build helpers `scripts/apk-purge.sh`,
  `scripts/apk-prefetch.sh`, `scripts/no-jit-stub.sh`, and `scripts/icu-slim.sh`
- `docker-entrypoint.sh`, vendored at the commit recorded in
  `THIRD_PARTY_LICENSES.md`
- tool versions in `devbox.lock`, and the hadolint binary pinned by sha256 in
  `scripts/lint.sh`
- third-party Actions, pinned by commit SHA in the workflows

Not pinned, on purpose. `FROM cgr.dev/chainguard/wolfi-base:latest` and
`apk add` take whatever Wolfi is publishing at build time (the `Dockerfile`
suppresses hadolint `DL3007` and `DL3018` for this reason). The weekly rebuild
exists to pick up those patches. `--pull` is what stops a runner from reusing
a stale base. Two builds on different days, or two builds that straddle an
index update, get different digests. Compare them with
`docker image inspect --format '{{.Id}}'`. A mismatch is the expected result.

The digest GHCR serves is the one the build workflow signed. A local image is
a different artifact and carries no project signature. Verify the published
tag with the `cosign verify` command in `README.md`.

## Supply-chain controls

- **Trivy CRITICAL gate** — build fails on any CRITICAL vulnerability or
  secret, and on a report that is not a Wolfi image with OS packages. HIGH is
  reported for visibility but does not gate. See `scripts/trivy-gate.sh`.
- **CycloneDX SBOM attested to the image** — `sbom.cdx.json` generated by syft
  and bound to the image via `cosign attest`, so consumers can audit every
  package/version against the exact artifact they pulled.
- **Keyless cosign signatures** — Sigstore with GitHub OIDC; no long-lived
  signing key to leak. Verify command is in `README.md`.
- **SHA-pinned Actions** — every third-party GitHub Action is pinned to a full
  commit SHA with a version comment, so a moved tag can't swap workflow code.
- **OpenSSF Scorecard** — runs weekly on a **GitHub-hosted `ubuntu-latest`**
  runner (not the self-hosted one) and publishes results; badge in `README.md`.
- **devbox-pinned tooling** — `go-task`, `trivy`, `syft`, `cosign`, `skopeo`,
  and `shellcheck` versions are pinned in `devbox.json` / `devbox.lock` for
  reproducible local and CI runs.

## Tagging strategy

Published under `ghcr.io/openserbia/postgres-wolfi`:

Each supported major (`NN` ∈ 18, 19) publishes exactly one public tag:

| Reference       | Meaning                                                            |
|-----------------|-------------------------------------------------------------------|
| `:NN-latest`    | rolling — newest build of the **NN.x** line (minor bumps only)    |
| `@sha256:…`     | immutable — pin / rollback to an exact build                       |

There is intentionally **no `:latest`** and **no bare `:NN`**. A database must
not be pulled by an unbounded floating tag: `:latest` could silently cross a
major version, and a bare `:19` invites surprise jumps. `:NN-latest` is bounded
to that `NN.x` line for "track the current series".

There is deliberately **no dated `:NN-YYYYMMDD` tag**. Pinning is done by digest.
A date tag would be a second, weaker name for something the digest already
identifies exactly: signatures and SBOM attestations bind to the digest, so the
digest is the only reference that carries its own proof. A date tag also fails at
its one job the moment two builds land on the same day, silently resolving to the
later one. `:NN-<arch>` tags exist but are internal scratch pointers for manifest
assembly, not a consumer interface — pull those and you get one architecture and
no index signature.

## Tooling map

Local workflow is **devbox** (pins the toolchain) + **Taskfile** (the tasks):

| Task   | Does                                                          |
|--------|--------------------------------------------------------------|
| `build`| build the image                                              |
| `lint` | shellcheck, Trivy gate fixtures, hadolint (`scripts/lint.sh`) |
| `scan` | Trivy scan (CRITICAL gate)                                   |
| `sbom` | generate the CycloneDX SBOM with syft                        |
| `smoke`| boot, init scripts, SQL, restart on the same volume          |
| `verify`| `scan`, `sbom` and `smoke` in parallel; all must pass        |
| `ci`   | `lint → build → verify` (no push)                            |
