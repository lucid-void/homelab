ARG PG_MAJOR=19
# Postgres minor of the CNPG base image. `19-standard-bookworm` is a rolling tag that
# moves to every new minor, so a rebuild for any other reason (pgvector, VectorChord)
# would silently ship a different Postgres than the cluster runs. Raise it
# deliberately, and reset it when PG_MAJOR moves. Keep in step with the workflow env.
ARG PG_MINOR=0
# Image flavour + Debian release of the CNPG base image. The legacy flavourless tags
# (`17.6-bookworm`) stop at 17/18; `standard` is CNPG's default flavour (locales,
# pgaudit, failover slots), `system` (in-tree Barman Cloud) is deprecated and unused
# here. Keep the Debian release on `bookworm`: CNPG's in-place major upgrade only works
# between images of the same OS distribution, and the 17 image is bookworm.
ARG PG_BASE_TAG=standard-bookworm
ARG PGVECTOR_VERSION=1.0.0
ARG VECTORCHORD_VERSION=1.5.0

# Build pgvector from source (pinned version, no apt version drift)
FROM ghcr.io/cloudnative-pg/postgresql:${PG_MAJOR}.${PG_MINOR}-${PG_BASE_TAG} AS builder

ARG PG_MAJOR
ARG PG_MINOR
ARG PG_BASE_TAG
ARG PGVECTOR_VERSION

USER root

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential \
        curl \
        ca-certificates \
        postgresql-server-dev-${PG_MAJOR} \
    && rm -rf /var/lib/apt/lists/*

# OPTFLAGS is load-bearing — do NOT drop it and do NOT set it to -march=native.
#
# pgvector's Makefile defaults to `OPTFLAGS = -march=native`, which bakes the *build
# machine's* ISA into vector.so. The build machine is a GitHub Actions runner from a
# mixed fleet, so a bare `make` produces different bytes from the same pinned source
# depending on which runner won the lottery. On 2026-08-01 it landed on an AVX-512
# runner and auto-vectorized cosine_distance, inner_product, l2_distance and ~30 other
# *unguarded* functions with EVEX instructions. Deploying that (v1.1.1) killed the
# shared Postgres primary every ~9 minutes for four days: the nodes are Intel Core
# Ultra 5 235HX (Arrow Lake-HX) with AVX-512 fused off, so Immich's first `<=>`
# comparison raised SIGILL and took the postmaster down with restart_after_crash=off.
#
# x86-64-v3 (AVX2 + FMA + BMI, no AVX-512) is satisfied by every CPU in this homelab
# and keeps the vectorized distance paths. Empty OPTFLAGS would work too but drops to
# SSE2 baseline. pgvector's own runtime-dispatched AVX-512 helpers
# (BitHammingDistanceAvx512Popcount et al.) are guarded by __builtin_cpu_supports and
# stay safe regardless of this flag.
#
# Verify a build is portable before deploying it:
#   objdump -d vector.so | awk '/^[0-9a-f]+ <.*>:/{fn=$2} /%zmm|%k[1-7]/{print fn}' | sort -u
# Only *Avx512* symbols may appear. cosine_distance in that list means do not ship it.
RUN curl -fsSL "https://github.com/pgvector/pgvector/archive/refs/tags/v${PGVECTOR_VERSION}.tar.gz" \
        | tar -xz -C /tmp \
    && cd /tmp/pgvector-${PGVECTOR_VERSION} \
    && make OPTFLAGS="-march=x86-64-v3" \
    && make OPTFLAGS="-march=x86-64-v3" install \
    && mkdir /pgvector-artifacts \
    && cp /usr/lib/postgresql/${PG_MAJOR}/lib/vector.so /pgvector-artifacts/ \
    && cp /usr/share/postgresql/${PG_MAJOR}/extension/vector* /pgvector-artifacts/ \
    && rm -rf /tmp/pgvector-${PGVECTOR_VERSION}

# Final image — CNPG base + pgvector + VectorChord
FROM ghcr.io/cloudnative-pg/postgresql:${PG_MAJOR}.${PG_MINOR}-${PG_BASE_TAG}

ARG PG_MAJOR
ARG PG_MINOR
ARG PG_BASE_TAG
ARG PGVECTOR_VERSION
ARG VECTORCHORD_VERSION

LABEL org.opencontainers.image.description="CNPG PostgreSQL ${PG_MAJOR}.${PG_MINOR}-${PG_BASE_TAG} with pgvector ${PGVECTOR_VERSION} and VectorChord ${VECTORCHORD_VERSION}"

USER root

# pgvector. The `standard` base already ships PGDG's postgresql-${PG_MAJOR}-pgvector;
# this overwrites its vector.so and control file with the pinned, portable build above
# so the version Immich sees is PGVECTOR_VERSION, not whatever PGDG packaged.
COPY --from=builder /pgvector-artifacts/ /pgvector-artifacts/
RUN cp /pgvector-artifacts/vector.so /usr/lib/postgresql/${PG_MAJOR}/lib/ \
    && cp /pgvector-artifacts/vector*.control /usr/share/postgresql/${PG_MAJOR}/extension/ \
    && cp /pgvector-artifacts/vector*.sql /usr/share/postgresql/${PG_MAJOR}/extension/ \
    && rm -rf /pgvector-artifacts

# VectorChord — zip layout: pkglibdir/vchord.so  sharedir/extension/*.{control,sql}
# (pgvecto.rs removed: Immich v3 dropped pgvecto.rs support and now runs on VectorChord.)
#
# Source is pgsty/vchord. supervc-stack/VectorChord (formerly tensorchord) is no
# longer maintained: its last release is 1.1.1 with no PostgreSQL 19 build, and its
# maintainers point to pgsty/vchord as where development continues (VectorChord
# issue #464). Immich uses pgsty/vchord too. Same zip layout, same extension name
# `vchord`, and it ships the upgrade scripts from 1.1.1, so it is a drop-in.
RUN apt-get update \
    && apt-get install -y --no-install-recommends curl ca-certificates unzip \
    && curl -fsSL \
        "https://github.com/pgsty/vchord/releases/download/${VECTORCHORD_VERSION}/postgresql-${PG_MAJOR}-vchord_${VECTORCHORD_VERSION}_x86_64-linux-gnu.zip" \
        -o /tmp/vchord.zip \
    && unzip /tmp/vchord.zip -d /tmp/vchord \
    && cp /tmp/vchord/pkglibdir/vchord.so /usr/lib/postgresql/${PG_MAJOR}/lib/ \
    && cp /tmp/vchord/sharedir/extension/* /usr/share/postgresql/${PG_MAJOR}/extension/ \
    && rm -rf /tmp/vchord /tmp/vchord.zip \
    && apt-get purge -y curl unzip \
    && apt-get autoremove -y \
    && rm -rf /var/lib/apt/lists/*

USER 26
