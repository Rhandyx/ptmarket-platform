#!/usr/bin/env bash
# Constrói localmente as quatro imagens (api, worker, web, migrate) para linux/amd64, sem push (o push é do cartão 15).
# Uso: build-images.sh <tag>        (ex.: local, v1.2.3). Imagens: ptmarket/{api,worker,web,migrate}:<tag>
# Variáveis opcionais: IMAGE_SOURCE (URL do repositório; vem do CI, nunca escrito aqui), IMAGES (subconjunto).
set -euo pipefail
export LC_ALL=C
TAG="${1:?uso: build-images.sh <tag>}"
case "$TAG" in *[!A-Za-z0-9._-]*|"") echo "tag inválida: $TAG" >&2; exit 2;; esac
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

REVISION="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SOURCE="${IMAGE_SOURCE:-}"
# Fica no label e no histórico: só https sem credenciais (nunca https://token@...), sem espaços.
case "$SOURCE" in ""|https://*) ;; *) echo "IMAGE_SOURCE tem de ser https://..." >&2; exit 2;; esac
case "$SOURCE" in *@*|*[[:space:]]*) echo "IMAGE_SOURCE não pode ter credenciais nem espaços" >&2; exit 2;; esac
IMAGES="${IMAGES:-api worker web migrate}"

dockerfile_for() {
  case "$1" in
    api) echo backend-rust/Dockerfile;;
    worker) echo workers-go/Dockerfile;;
    web) echo frontend-web/Dockerfile;;
    migrate) echo infra/migrate/Dockerfile;;
    *) echo "imagem desconhecida: $1" >&2; return 1;;
  esac
}

for name in $IMAGES; do
  df="$(dockerfile_for "$name")"
  echo "==> ptmarket/$name:$TAG ($df)"
  docker buildx build --platform linux/amd64 --provenance=false --sbom=false --load \
    -f "$df" -t "ptmarket/$name:$TAG" \
    --build-arg "IMAGE_VERSION=$TAG" \
    --build-arg "IMAGE_REVISION=$REVISION" \
    --build-arg "IMAGE_CREATED=$CREATED" \
    --build-arg "IMAGE_SOURCE=$SOURCE" \
    .
done
echo "OK: construídas ($IMAGES) com a tag $TAG"
