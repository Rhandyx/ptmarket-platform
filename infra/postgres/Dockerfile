# Dev e produção — Postgres 18 + pgaudit (spec 13 §0 L3). Sem outras extensões. A config de produção vem de
# infra/postgres/conf/ e infra/compose/postgres.yml; a de dev, do infra/docker-compose.dev.yml.
# O repositório PGDG já vem configurado na imagem oficial; versão do pacote fixada.
# Backups (épico 05/11, infra/backup/): WAL-G (binário oficial, versão e sha256 fixados) + cliente OpenSSH
# (ssh-keygen -Y sign/verify para as assinaturas dos backups; o envio por sftp é do contentor backup-shipper, porque
# o do Postgres não tem rede de saída). O gpg já vem na imagem oficial.

# WAL-G v3.0.10 (estável, 17/11/2026; testado com PG 14–18). Binários "pg" para Ubuntu 24.04 (só precisam da libc).
# Para mudar de versão: novos sha256 a partir dos ficheiros .sha256 da página de releases, conferidos com um
# download próprio.
FROM postgres:18.1 AS walg
ARG WALG_VERSION=v3.0.10
ARG WALG_SHA256_AMD64=03ead332e08282be8e57dc10762fd2c418ba6a38262f6e3d096252ef45339fd5
ARG WALG_SHA256_ARM64=b472c96cf4b34377bf45a7c2cc3bc7a60e8eef369c7e956786143bebd378ed0c
ARG TARGETARCH
ADD https://github.com/wal-g/wal-g/releases/download/${WALG_VERSION}/wal-g-pg-24.04-amd64.tar.gz /tmp/walg/
ADD https://github.com/wal-g/wal-g/releases/download/${WALG_VERSION}/wal-g-pg-24.04-aarch64.tar.gz /tmp/walg/
RUN set -eu; cd /tmp/walg; \
    case "${TARGETARCH:-}" in \
      amd64) a=amd64; s="$WALG_SHA256_AMD64" ;; \
      arm64) a=aarch64; s="$WALG_SHA256_ARM64" ;; \
      *) echo "WAL-G: arquitetura não suportada: '${TARGETARCH:-}'" >&2; exit 1 ;; \
    esac; \
    echo "$s  wal-g-pg-24.04-$a.tar.gz" | sha256sum -c -; \
    tar -xzf "wal-g-pg-24.04-$a.tar.gz"; \
    install -m 0755 "wal-g-pg-24.04-$a" /usr/local/bin/wal-g; \
    /usr/local/bin/wal-g --version | grep -q "^wal-g version ${WALG_VERSION}[[:space:]]"

FROM postgres:18.1
ARG PGAUDIT_VERSION=18.1-1.pgdg13+1
# openssh-client sem versão fixada de propósito: segue as atualizações de segurança do Debian.
RUN apt-get update \
 && apt-get install -y --no-install-recommends "postgresql-18-pgaudit=${PGAUDIT_VERSION}" openssh-client \
 && rm -rf /var/lib/apt/lists/*
COPY --from=walg /usr/local/bin/wal-g /usr/local/bin/wal-g
