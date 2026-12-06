# syntax=docker/dockerfile:1.7
# Migrações: sqlx-cli fixado + migrations/ + bootstrap SQL + check-migration-compat.sh.
# Corre como o papel migrator, direto ao Postgres; sem superuser. Contexto = raiz do repo; alvo linux/amd64.
# Cross-compile no plataforma nativa do builder (ver backend-rust/Dockerfile: rustc sob qemu rebenta).
FROM --platform=$BUILDPLATFORM rust:1.99.0-bookworm@sha256:114c7a4425406451c2866b6aafe69fe29b1b298832db1277d411ac73c82d04d6 AS sqlx
ARG BUILDARCH
RUN if [ "$BUILDARCH" != "amd64" ]; then \
      apt-get update && apt-get install -y --no-install-recommends gcc-x86-64-linux-gnu libc6-dev-amd64-cross \
      && rm -rf /var/lib/apt/lists/* ; \
    fi \
 && rustup target add x86_64-unknown-linux-gnu
RUN --mount=type=cache,target=/usr/local/cargo/registry,id=ptm-cargo-registry \
    --mount=type=cache,target=/usr/local/cargo/git,id=ptm-cargo-git \
    if [ "$BUILDARCH" != "amd64" ]; then \
      export CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER=x86_64-linux-gnu-gcc CC_x86_64_unknown_linux_gnu=x86_64-linux-gnu-gcc AR_x86_64_unknown_linux_gnu=x86_64-linux-gnu-ar; \
    fi \
 && cargo install sqlx-cli --version =0.9.1 --locked --no-default-features --features postgres,rustls \
      --target x86_64-unknown-linux-gnu --root /out

# O check-migration-compat.sh precisa de bash, awk, sed e grep: por isso Debian slim (não distroless).
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e
ARG IMAGE_VERSION=dev
ARG IMAGE_REVISION=unknown
ARG IMAGE_CREATED=unknown
ARG IMAGE_SOURCE=
LABEL org.opencontainers.image.title="ptmarket-migrate" \
      org.opencontainers.image.description="PT Market migrações (sqlx-cli 0.9.1 + migrations + bootstrap SQL)" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      org.opencontainers.image.created="${IMAGE_CREATED}" \
      org.opencontainers.image.source="${IMAGE_SOURCE}"
RUN groupadd --system --gid 10001 migrate && useradd --system --uid 10001 --gid migrate --no-create-home --shell /usr/sbin/nologin migrate \
 && rm -rf /var/lib/apt/lists/* \
 && rm -f /usr/bin/apt /usr/bin/apt-get /usr/bin/apt-cache /usr/bin/dpkg /usr/bin/apt-config
COPY --from=sqlx /out/bin/sqlx /usr/local/bin/sqlx
WORKDIR /app
# Só as migrations de topo (o sqlx não lê subpastas); migrations/tests/ (testes SQL de dev) fica fora da imagem.
COPY migrations/*.sql /app/migrations/
COPY infra/postgres/bootstrap/ /app/bootstrap/
COPY infra/scripts/check-migration-compat.sh /app/check-migration-compat.sh
USER migrate:migrate
ENTRYPOINT ["/usr/local/bin/sqlx"]
CMD ["migrate", "run", "--source", "/app/migrations"]
