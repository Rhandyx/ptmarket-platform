# syntax=docker/dockerfile:1.7
# API Rust: ptmarket-api, ptmarket-admin, healthcheck. Contexto = raiz do repo; alvo linux/amd64.
# Sem a feature `test-support` (só vem pelas dev-dependencies; `cargo build --release` não a ativa).
# O builder corre no plataforma NATIVA do host (rustc sob qemu amd64 rebenta com SIGSEGV): num Mac arm64
# faz cross-compile para x86_64-unknown-linux-gnu com o gcc cruzado do Debian (glibc 2.36, a mesma do runtime);
# num builder amd64 (CI/VPS) compila nativamente.
FROM --platform=$BUILDPLATFORM rust:1.99.0-bookworm@sha256:114c7a4425406451c2866b6aafe69fe29b1b298832db1277d411ac73c82d04d6 AS build
ARG BUILDARCH
ENV SQLX_OFFLINE=true CARGO_TERM_COLOR=never
RUN if [ "$BUILDARCH" != "amd64" ]; then \
      apt-get update && apt-get install -y --no-install-recommends gcc-x86-64-linux-gnu libc6-dev-amd64-cross binutils-x86-64-linux-gnu \
      && rm -rf /var/lib/apt/lists/* ; \
    fi \
 && rustup target add x86_64-unknown-linux-gnu
ENV CARGO_BUILD_TARGET=x86_64-unknown-linux-gnu
WORKDIR /src
COPY backend-rust/Cargo.toml backend-rust/Cargo.lock backend-rust/build.rs backend-rust/
COPY backend-rust/src backend-rust/src
COPY backend-rust/.sqlx backend-rust/.sqlx
COPY migrations migrations
WORKDIR /src/backend-rust
RUN --mount=type=cache,target=/usr/local/cargo/registry,id=ptm-cargo-registry \
    --mount=type=cache,target=/usr/local/cargo/git,id=ptm-cargo-git \
    --mount=type=cache,target=/src/backend-rust/target,id=ptm-api-target \
    if [ "$BUILDARCH" != "amd64" ]; then \
      export CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER=x86_64-linux-gnu-gcc CC_x86_64_unknown_linux_gnu=x86_64-linux-gnu-gcc AR_x86_64_unknown_linux_gnu=x86_64-linux-gnu-ar; \
    fi \
 && cargo build --release --locked --bin ptmarket-api --bin ptmarket-admin --bin healthcheck \
 && mkdir /out \
 && cp target/x86_64-unknown-linux-gnu/release/ptmarket-api target/x86_64-unknown-linux-gnu/release/ptmarket-admin target/x86_64-unknown-linux-gnu/release/healthcheck /out/ \
 && for b in /out/*; do echo "== $b"; "$( [ "$BUILDARCH" = amd64 ] && echo readelf || echo x86_64-linux-gnu-readelf )" -d "$b" | grep NEEDED; done

FROM gcr.io/distroless/cc-debian12:nonroot@sha256:9dac0a79194e45a7da0158a9c6da57b217585af0786db3845d1f0ec1a0dd182f
ARG IMAGE_VERSION=dev
ARG IMAGE_REVISION=unknown
ARG IMAGE_CREATED=unknown
ARG IMAGE_SOURCE=
LABEL org.opencontainers.image.title="ptmarket-api" \
      org.opencontainers.image.description="PT Market API (Rust/Axum) + ptmarket-admin + healthcheck" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      org.opencontainers.image.created="${IMAGE_CREATED}" \
      org.opencontainers.image.source="${IMAGE_SOURCE}"
COPY --from=build /out/ptmarket-api /out/ptmarket-admin /out/healthcheck /usr/local/bin/
USER nonroot:nonroot
EXPOSE 8080
HEALTHCHECK --interval=15s --timeout=3s --start-period=20s --retries=3 CMD ["/usr/local/bin/healthcheck"]
ENTRYPOINT ["/usr/local/bin/ptmarket-api"]
