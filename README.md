<!--
SPDX-FileCopyrightText: 2026 OpenSerbia
SPDX-License-Identifier: MIT
-->
# Package count

Each point is one published rebuild of `ghcr.io/openserbia/postgres-wolfi`.
The number is how many CycloneDX components have a `pkg:apk` purl.
The count comes from the SBOM attested to that image. Charts are linux/amd64.
A rebuild on the same day stays as its own point. The chart shows the
last 24 points. `history.tsv` on this branch is the source. The workflow
rewrites this page from that file.

## PostgreSQL 18

```mermaid
xychart-beta
    title "PostgreSQL 18 amd64 packages"
    x-axis ["11-15", "11-16", "11-23", "11-30", "12-15", "12-21", "12-21.2", "12-28"]
    y-axis "packages" 58 --> 61
    line [60, 60, 60, 60, 59, 59, 59, 59]
```

## PostgreSQL 19

```mermaid
xychart-beta
    title "PostgreSQL 19 amd64 packages"
    x-axis ["12-21", "12-21.2", "12-28"]
    y-axis "packages" 58 --> 60
    line [59, 59, 59]
```

## Recent publishes

amd64 and arm64 are counted separately. The PostgreSQL column is the
version of the `postgresql-<major>` package on amd64.

| Date | Run | Major | amd64 | arm64 | PostgreSQL |
|------|-----|-------|-------|-------|------------|
| 2026-12-28 | [52337644228](https://github.com/openserbia/postgres-wolfi/actions/runs/52337644228) | 18 | 59 | 59 | 18.7-r3 |
| 2026-12-28 | [52337644228](https://github.com/openserbia/postgres-wolfi/actions/runs/52337644228) | 19 | 59 | 59 | 19.0-r2 |
| 2026-12-21 | [50830614095](https://github.com/openserbia/postgres-wolfi/actions/runs/50830614095) | 18 | 59 | 59 | 18.7-r3 |
| 2026-12-21 | [50830614095](https://github.com/openserbia/postgres-wolfi/actions/runs/50830614095) | 19 | 59 | 59 | 19.0-r2 |
| 2026-12-21 | [50769051277](https://github.com/openserbia/postgres-wolfi/actions/runs/50769051277) | 18 | 59 | 59 | 18.7-r3 |
| 2026-12-21 | [50769051277](https://github.com/openserbia/postgres-wolfi/actions/runs/50769051277) | 19 | 59 | 59 | 19.0-r2 |
| 2026-12-15 | [49439258556](https://github.com/openserbia/postgres-wolfi/actions/runs/49439258556) | 18 | 59 | 59 | 18.7-r3 |
| 2026-11-30 | [46491572139](https://github.com/openserbia/postgres-wolfi/actions/runs/46491572139) | 18 | 60 | 60 | 18.7-r1 |
| 2026-11-23 | [45233934911](https://github.com/openserbia/postgres-wolfi/actions/runs/45233934911) | 18 | 60 | 60 | 18.7-r0 |
| 2026-11-16 | [43899049766](https://github.com/openserbia/postgres-wolfi/actions/runs/43899049766) | 18 | 60 | 60 | 18.7-r0 |
| 2026-11-15 | [43721685510](https://github.com/openserbia/postgres-wolfi/actions/runs/43721685510) | 18 | 60 | 60 | 18.7-r0 |
