# syntax=docker/dockerfile:1.7
# Web Next.js (output: standalone). Contexto = raiz do repo; alvo linux/amd64.
# INTERNAL_PROXY_TOKEN, API_INTERNAL_URL e CDN_PUBLIC_URL: só em runtime (nunca ARG/ENV aqui).
#
# O build corre na plataforma NATIVA do builder (o Next/Turbopack rebenta com SIGSEGV sob qemu amd64 num Mac
# arm64). O resultado é JavaScript, exceto os addons nativos traçados para o standalone: hoje só o sharp
# (@img/sharp-<os>-<cpu> + @img/sharp-libvips-<os>-<cpu>). Esses são trocados pelos da plataforma ALVO, instalados
# do mesmo package-lock com `npm ci --os/--cpu/--libc`. Um addon nativo novo que não seja o sharp falha o build.
ARG NODE_IMAGE=node:24.21.0-bookworm-slim@sha256:d6aa754f16b3197301076f047b5def2f02ea1dbbc2ca920407d46d7ec7f87b20

FROM --platform=$BUILDPLATFORM ${NODE_IMAGE} AS build
ENV NEXT_TELEMETRY_DISABLED=1
WORKDIR /app
COPY frontend-web/package.json frontend-web/package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --no-audit --no-fund
COPY frontend-web/ ./
RUN npm run build && mkdir -p public

# Só os pacotes de produção da plataforma alvo (glibc: o runtime é Debian 12), sem scripts de instalação.
FROM --platform=$BUILDPLATFORM ${NODE_IMAGE} AS target-deps
ARG TARGETARCH
WORKDIR /t
COPY frontend-web/package.json frontend-web/package-lock.json ./
RUN --mount=type=cache,target=/root/.npm \
    case "$TARGETARCH" in amd64) cpu=x64;; arm64) cpu=arm64;; *) echo "arquitetura não suportada: $TARGETARCH" >&2; exit 1;; esac \
 && npm ci --omit=dev --ignore-scripts --no-audit --no-fund --os=linux --cpu="$cpu" --libc=glibc

FROM --platform=$BUILDPLATFORM ${NODE_IMAGE} AS assemble
ARG TARGETARCH
COPY --from=build /app/.next/standalone/ /out/
COPY --from=build /app/.next/static/ /out/.next/static/
# public/ não existe hoje (o build cria-o vazio); quando existir, entra tal como está.
COPY --from=build /app/public/ /out/public/
COPY --from=target-deps /t/node_modules/@img/ /target-img/
RUN set -eu; \
    case "$TARGETARCH" in amd64) cpu=x64;; arm64) cpu=arm64;; esac; \
    img=/out/node_modules/@img; \
    rm -rf "$img"/sharp-*; \
    cp -r "/target-img/sharp-linux-$cpu" "/target-img/sharp-libvips-linux-$cpu" "$img/"; \
    test -n "$(find "$img/sharp-linux-$cpu" -name '*.node')"; \
    # Guarda: nenhum binário ELF (addon .node, .so, executável) fora dos dois pacotes do sharp já trocados para o alvo.
    node -e ' \
      const fs=require("fs"),path=require("path"); \
      const allow=[process.argv[1],process.argv[2]].map(p=>p+path.sep); const bad=[]; \
      (function walk(d){for(const e of fs.readdirSync(d,{withFileTypes:true})){const p=path.join(d,e.name); \
        if(e.isDirectory()){walk(p);continue;} if(!e.isFile()||allow.some(a=>p.startsWith(a)))continue; \
        const fd=fs.openSync(p,"r"),b=Buffer.alloc(4),n=fs.readSync(fd,b,0,4,0);fs.closeSync(fd); \
        if(n===4&&b[0]===0x7f&&b.toString("latin1",1,4)==="ELF")bad.push(p);}})("/out"); \
      if(bad.length){console.error("binário nativo inesperado (só o sharp é trocado para o alvo):\n"+bad.join("\n"));process.exit(1);}' \
      "$img/sharp-linux-$cpu" "$img/sharp-libvips-linux-$cpu"

FROM gcr.io/distroless/nodejs24-debian12:nonroot@sha256:14d42e2511532589a7c7e01a753667a74fcc96266e137e8125006b87b0c32d0a
ARG IMAGE_VERSION=dev
ARG IMAGE_REVISION=unknown
ARG IMAGE_CREATED=unknown
ARG IMAGE_SOURCE=
LABEL org.opencontainers.image.title="ptmarket-web" \
      org.opencontainers.image.description="PT Market web (Next.js standalone)" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      org.opencontainers.image.created="${IMAGE_CREATED}" \
      org.opencontainers.image.source="${IMAGE_SOURCE}"
ENV NODE_ENV=production NEXT_TELEMETRY_DISABLED=1 HOSTNAME=0.0.0.0 PORT=3000
WORKDIR /app
COPY --from=assemble --chown=nonroot:nonroot /out/ ./
USER nonroot:nonroot
EXPOSE 3000
CMD ["server.js"]
