# syntax=docker/dockerfile:1.7
# Worker Go: worker, verify-audit, drain-check (estáticos). Contexto = raiz do repo; alvo linux/amd64.
# Compila no plataforma do builder com cross-compile (Go não precisa de emulação).
FROM --platform=$BUILDPLATFORM golang:1.27.4-bookworm@sha256:ce59b41415e2524ae99926fe1f37ce48ba8c194dcbd2a56a65436cdcefa2bd34 AS build
ENV CGO_ENABLED=0 GOOS=linux GOARCH=amd64 GOFLAGS=-mod=readonly GOTOOLCHAIN=local
WORKDIR /src/workers-go
COPY workers-go/go.mod workers-go/go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download
COPY workers-go/ ./
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    mkdir /out \
 && go build -trimpath -ldflags="-s -w" -o /out/ ./cmd/worker ./cmd/verify-audit ./cmd/drain-check

FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab
ARG IMAGE_VERSION=dev
ARG IMAGE_REVISION=unknown
ARG IMAGE_CREATED=unknown
ARG IMAGE_SOURCE=
LABEL org.opencontainers.image.title="ptmarket-worker" \
      org.opencontainers.image.description="PT Market worker Go (Asynq) + verify-audit + drain-check" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      org.opencontainers.image.created="${IMAGE_CREATED}" \
      org.opencontainers.image.source="${IMAGE_SOURCE}"
COPY --from=build /out/worker /out/verify-audit /out/drain-check /usr/local/bin/
USER nonroot:nonroot
ENTRYPOINT ["/usr/local/bin/worker"]
