#!/usr/bin/env bash
# Lint do compose de produção (épico 05/14). Não sobe nada nem precisa das imagens: gera valores FICTÍCIOS numa pasta
# temporária, resolve infra/docker-compose.prod.yml com `docker compose config` (includes e extends já aplicados) e
# verifica a configuração final.
#   infra/scripts/tests/compose-prod-lint.sh              → OK: portas imagens segredos endurecimento redis redes cdn
#   infra/scripts/tests/compose-prod-lint.sh --self-test  → também corre o lint contra casos maus (cada um TEM de
#                                                           chumbar na verificação certa) → OK: autoteste <n> casos
# Chumba se:
#   portas         um serviço além do `edge` tiver `ports` (ou o edge publicar outra porta que não a 443);
#                  network_mode/pid/ipc do host.
#   imagens        uma imagem com `latest` ou sem digest (@sha256:<64 hex>); uma imagem nossa (api, worker, web,
#                  migrate, postgres, backup-shipper) fora de ${PTM_REGISTRY}; uma de terceiros fora da lista
#                  (caddy, redis, ghcr.io/cloudnative-pg/pgbouncer).
#   segredos       um infra/env/*.env.example com valor depois do `=`; no redis.conf.example, requirepass ou
#                  `user default` ativos, ou nopass fora do utilizador ptm-health (-@all +ping); um *.env versionado
#                  em infra/ com valores literais.
#   endurecimento  faltar healthcheck, mem_limit, pids_limit, read_only, no-new-privileges, cap_drop ALL, restart
#                  unless-stopped, logs json-file 10m × 5 ou user não root; cap_add fora do Postgres; privileged ou
#                  docker.sock; depends_on sem service_healthy; API sem BIND_ADDR 0.0.0.0, sem mem_limit ≥ 1 GiB ou
#                  sem TRUSTED_PROXY_CIDRS = <IP fixo do edge>/32,<IP fixo do web>/32 (dentro da rede `edge`, fora do ip_range).
#                  (migrate, profile tools: corre e sai, sem healthcheck nem restart.)
#   redis          o Redis sem appendonly yes + maxmemory-policy noeviction + maxmemory.
#   redes          `edge` ou `data` sem internal: true; postgres/redis numa rede não interna (exceção: a `replication`
#                  externa do Postgres, só com a guarda infra/postgres/no-egress-guard.sh montada e chamada no
#                  entrypoint — e o próprio script é testado com tabelas de rotas fictícias: rota por omissão pela
#                  interface da replicação = 64); web fora de redes internas; rede com saída num serviço que não a
#                  precisa.
#   cdn            faltar CDN_PUBLIC_URL em api ou web, valores diferentes, ou com caminho (só https://host[:porta]).
set -euo pipefail
export LC_ALL=C
ROOT=$(cd "$(dirname "$0")/../../.." && pwd -P)
COMPOSE="$ROOT/infra/docker-compose.prod.yml"
MODE=${1:-}
case "$MODE" in ""|--self-test) ;; *) echo "uso: compose-prod-lint.sh [--self-test]" >&2; exit 2 ;; esac
command -v python3 >/dev/null || { echo "compose-prod-lint.sh: precisa de python3" >&2; exit 2; }
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ptm-compose-lint.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FALHOU: $*" >&2; exit 1; }

hex() { od -An -tx1 -N"$1" /dev/urandom | tr -d ' \n'; }
digest() { printf 'sha256:%s' "$(hex 32)"; }

# 1. Valores fictícios (nunca reais): pastas e ficheiros que o compose referencia.
E=$TMP/etc
mkdir -p "$E/secrets/postgres" "$E/pg-tls" "$E/pgb-tls" "$E/certs" "$E/backup/postgres" "$E/backup/shipper"
for f in postgres_password migrator_password app_password worker_password; do hex 16 > "$E/secrets/postgres/$f"; done
: > "$E/pg-tls/ca.crt"; : > "$E/pgb-tls/ca.crt"; printf 'user default on #%s\n' "$(hex 32)" > "$E/redis.conf"
REG=registry.invalid/ptm-lint
cat > "$TMP/release.env" <<EOF
PTM_REGISTRY=$REG
API_DIGEST=$(digest)
WORKER_DIGEST=$(digest)
WEB_DIGEST=$(digest)
MIGRATE_DIGEST=$(digest)
PTM_PG_IMAGE=$REG/ptmarket-postgres@$(digest)
PTM_BACKUP_SHIPPER_IMAGE=$REG/ptmarket-backup-shipper@$(digest)
PTM_APP_ENV=production
PTM_ENV_DIR=$E
PTM_EDGE_CERT_DIR=$E/certs
PTM_REDIS_CONF=$E/redis.conf
EOF
cat > "$TMP/postgres.env" <<EOF
PTM_PG_DATA_NETWORK=ptm-lint-data
PTM_PG_DATA_SUBNET=10.199.10.0/24
PTM_PG_DATA_IP=10.199.10.250
PTM_PG_REPLICATION_NETWORK=ptm-lint-repl
PTM_PG_REPLICATION_IP=10.199.11.10
PTM_PG_REPLICATION_CIDR=10.199.12.0/24
PTM_PG_TLS_DIR=$E/pg-tls
PTM_PG_VOLUME=ptm-lint-pgdata
PTM_BACKUP_CONFIG_DIR=$E/backup
PTM_PG_SECRETS_DIR=$E/secrets/postgres
PTM_PGB_PRIMARY_HOST=10.199.10.250
PTM_PGB_IP=10.199.10.251
PTM_PGB_TLS_DIR=$E/pgb-tls
PTM_APP_PASSWORD=$(hex 16)
PTM_WORKER_PASSWORD=$(hex 16)
PTM_MIGRATE_DATABASE_URL=postgres://ptmarket_migrator:$(hex 16)@10.199.10.250:5432/ptmarket?sslmode=verify-full&sslrootcert=/etc/ptmarket/pg-ca.crt
EOF
# Os env_file dos serviços: os nomes dos exemplos, cada um com um valor fictício.
for svc in api worker web edge; do
  sed -n 's/^\([A-Z][A-Z0-9_]*\)=$/\1/p' "$ROOT/infra/env/$svc.env.example" \
    | while read -r name; do printf '%s=lint-%s\n' "$name" "$(hex 8)"; done > "$E/$svc.env"
done

C=(docker compose --env-file "$TMP/release.env" --env-file "$TMP/postgres.env" -f "$COMPOSE")
"${C[@]}" config -q 2>"$TMP/err" || { cat "$TMP/err" >&2; fail "docker compose config (sem profile) falhou"; }
"${C[@]}" --profile tools config --format json > "$TMP/cfg.json" 2>"$TMP/err" \
  || { cat "$TMP/err" >&2; fail "docker compose config falhou"; }

# 2. Verificações sobre a configuração resolvida. check <cfg.json> <pasta dos .env.example> → exit 0 ou
#    "FALHOU <verificação>: …" no stderr e exit 1.
check() {
  python3 -I - "$1" "$2" "$ROOT" "$REG" <<'PY'
import ipaddress, json, os, re, subprocess, sys

cfg = json.load(open(sys.argv[1]))
envdir, root, reg = sys.argv[2], sys.argv[3], sys.argv[4]
S = cfg.get("services", {})
N = cfg.get("networks", {})
DIGEST = re.compile(r"^[^\s@]+@sha256:[0-9a-f]{64}$")
fails = []


def bad(check, msg):
    fails.append(f"{check}: {msg}")


def tools(s):
    return "tools" in (s.get("profiles") or [])


def env(s):
    e = s.get("environment") or {}
    if isinstance(e, list):
        e = dict(x.split("=", 1) if "=" in x else (x, None) for x in e)
    return e


def nets(s):
    n = s.get("networks") or {}
    return list(n.keys()) if isinstance(n, dict) else list(n)


def size(v):
    if v is None:
        return 0
    if isinstance(v, (int, float)):
        return int(v)
    m = re.fullmatch(r"(\d+)([bkmg]?)b?", str(v).strip().lower())
    if not m:
        return 0
    return int(m.group(1)) * {"": 1, "b": 1, "k": 1024, "m": 1024**2, "g": 1024**3}[m.group(2)]


# portas
for name, s in S.items():
    for k in ("network_mode", "pid", "ipc"):
        if str(s.get(k, "")).startswith("host"):
            bad("portas", f"{name} com {k}: host")
    ports = s.get("ports") or []
    if ports and name != "edge":
        bad("portas", f"{name} tem ports (só o edge publica)")
    if name == "edge":
        if not ports:
            bad("portas", "edge sem a 443 publicada")
        for p in ports:
            if str(p.get("target")) != "443" or str(p.get("published")) != "443":
                bad("portas", f"edge publica outra porta além da 443: {p.get('published')}->{p.get('target')}")

# imagens
OURS = {"api", "worker", "web", "migrate", "postgres", "backup-shipper"}
THIRD_PARTY = {"caddy", "redis", "ghcr.io/cloudnative-pg/pgbouncer"}
for name, s in S.items():
    img = s.get("image", "")
    if not img:
        bad("imagens", f"{name} sem image")
    elif re.search(r":latest(@|$)", img) or not DIGEST.match(img):
        bad("imagens", f"{name}: imagem sem digest ou com latest ({img.split('@')[0]})")
    else:
        repo = img.split("@")[0]
        repo = repo.rsplit(":", 1)[0] if ":" in repo.rsplit("/", 1)[-1] else repo
        if name in OURS:
            if repo != f"{reg}/ptmarket-{name}":
                bad("imagens", f"{name}: imagem fora de ${{PTM_REGISTRY}}/ptmarket-{name} ({repo})")
        elif repo not in THIRD_PARTY:
            bad("imagens", f"{name}: imagem de terceiros fora da lista ({repo})")

# segredos
for f in sorted(os.listdir(envdir)):
    if not f.endswith(".env.example"):
        continue
    for i, line in enumerate(open(os.path.join(envdir, f)), 1):
        line = line.rstrip("\n")
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if not re.fullmatch(r"[A-Z][A-Z0-9_]*=", line):
            bad("segredos", f"{f}:{i} tem valor depois do = (ou linha que não é NOME=)")
redis_example = os.environ.get("PTM_LINT_REDIS_EXAMPLE") or os.path.join(root, "infra/compose/redis.conf.example")
for i, line in enumerate(open(redis_example), 1):
    if re.match(r"^\s*requirepass\b", line):
        bad("segredos", f"redis.conf.example:{i} tem requirepass ativo (só comentado)")
    if re.match(r"^\s*user\s+default\b", line):
        bad("segredos", f"redis.conf.example:{i} tem `user default` ativo (só comentado, com o sha256 no VPS)")
    if re.match(r"^\s*user\b", line) and re.search(r"\bnopass\b", line) and \
            not re.fullmatch(r"\s*user ptm-health on nopass -@all \+ping\s*", line):
        bad("segredos", f"redis.conf.example:{i} tem nopass fora do ptm-health só com PING")
tracked = subprocess.run(["git", "-C", root, "ls-files", "infra"], capture_output=True, text=True).stdout.split()
for f in tracked:
    if re.search(r"(^|/)\.env$|\.env$", f) and not f.endswith(".env.example"):
        for i, line in enumerate(open(os.path.join(root, f)), 1):
            line = line.strip()
            if line and not line.startswith("#") and not re.fullmatch(r"[A-Z][A-Z0-9_]*=\$\{[A-Z0-9_]+:\?[^}]*\}", line):
                bad("segredos", f"{f}:{i} versionado com valor literal")

# endurecimento
CAPS_PG = {"CHOWN", "DAC_OVERRIDE", "FOWNER", "SETUID", "SETGID"}
ROOT_OK = {"postgres"}  # arranca como root só para o entrypoint (gosu → postgres), com as 5 capacidades acima
IMAGE_USER_OK = {"pgbouncer"}  # a imagem já corre como uid 998 (não root)
for name, s in S.items():
    t = tools(s)
    hc = s.get("healthcheck") or {}
    if not t and (not hc or hc.get("disable") or not hc.get("test") or hc.get("test")[0] == "NONE"):
        bad("endurecimento", f"{name} sem healthcheck")
    if size(s.get("mem_limit")) <= 0:
        bad("endurecimento", f"{name} sem mem_limit")
    if not s.get("pids_limit") or int(s.get("pids_limit")) <= 0:
        bad("endurecimento", f"{name} sem pids_limit")
    if s.get("read_only") is not True:
        bad("endurecimento", f"{name} sem read_only")
    if "no-new-privileges:true" not in (s.get("security_opt") or []):
        bad("endurecimento", f"{name} sem no-new-privileges")
    if "ALL" not in (s.get("cap_drop") or []):
        bad("endurecimento", f"{name} sem cap_drop ALL")
    add = set(s.get("cap_add") or [])
    if add and (name not in ROOT_OK or not add <= CAPS_PG):
        bad("endurecimento", f"{name} com cap_add {sorted(add)}")
    if s.get("privileged"):
        bad("endurecimento", f"{name} privileged")
    for v in s.get("volumes") or []:
        if "docker.sock" in str(v.get("source", "")):
            bad("endurecimento", f"{name} monta o docker.sock")
    if not t and s.get("restart") != "unless-stopped":
        bad("endurecimento", f"{name} sem restart unless-stopped")
    lg = s.get("logging") or {}
    o = lg.get("options") or {}
    if lg.get("driver") != "json-file" or o.get("max-size") != "10m" or str(o.get("max-file")) != "5":
        bad("endurecimento", f"{name} sem logs json-file 10m × 5")
    user = str(s.get("user", "")).split(":")[0]
    if name not in ROOT_OK | IMAGE_USER_OK and (not user or user in ("0", "root")):
        bad("endurecimento", f"{name} sem user não root")
    for dep, d in (s.get("depends_on") or {}).items():
        if d.get("condition") != "service_healthy":
            bad("endurecimento", f"{name} → {dep} sem condition: service_healthy")
api = S.get("api", {})
ae = env(api)
if ae.get("BIND_ADDR") != "0.0.0.0:8080":
    bad("endurecimento", "api sem BIND_ADDR=0.0.0.0:8080 (a imagem escuta em 127.0.0.1)")
if size(api.get("mem_limit")) < 1024**3:
    bad("endurecimento", "api com mem_limit < 1 GiB (WebP)")
if ae.get("APP_ENV") not in ("production", "staging"):
    bad("endurecimento", "api sem APP_ENV production|staging")
ipam = (((N.get("edge") or {}).get("ipam") or {}).get("config") or [{}])[0]
def fixed_ip(svc):
    nets = (S.get(svc, {}).get("networks") or {})
    return ((nets.get("edge") or {}) if isinstance(nets, dict) else {}).get("ipv4_address")
try:
    net = ipaddress.ip_network(ipam.get("subnet"))
    rng = ipaddress.ip_network(ipam.get("ip_range")) if ipam.get("ip_range") else None
    ips = [ipaddress.ip_address(fixed_ip(s)) for s in ("edge", "web")]
    # O ip_range é obrigatório (sem ele os dinâmicos podiam calhar nos IPs de confiança) e só edge e web têm IP fixo.
    others = [n for n in S if n not in ("edge", "web") and fixed_ip(n)]
    ok = rng is not None and not others and len(set(ips)) == 2 and all(ip in net and ip not in rng for ip in ips) \
        and ae.get("TRUSTED_PROXY_CIDRS") == f"{ips[0]}/32,{ips[1]}/32"
except (TypeError, ValueError):
    ok = False
if not ok:
    bad("endurecimento", "api: TRUSTED_PROXY_CIDRS tem de ser <IP fixo do edge>/32,<IP fixo do web>/32, dentro da rede edge e fora do ip_range")

# redis
r = S.get("redis")
if not r:
    bad("redis", "sem serviço redis")
else:
    cmd = r.get("command") or []
    cmd = cmd if isinstance(cmd, list) else str(cmd).split()

    def opt(k):
        return cmd[cmd.index(k) + 1] if k in cmd and cmd.index(k) + 1 < len(cmd) else None

    if opt("--appendonly") != "yes":
        bad("redis", "sem --appendonly yes")
    if opt("--maxmemory-policy") != "noeviction":
        bad("redis", "sem --maxmemory-policy noeviction")
    if size(opt("--maxmemory")) <= 0:
        bad("redis", "sem --maxmemory")

# redes
def internal(n):
    return (N.get(n) or {}).get("internal") is True


for n in ("edge", "data"):
    if not internal(n):
        bad("redes", f"rede {n} sem internal: true")
# Guarda de saída do Postgres: o script montado só de leitura no sítio certo E chamado numa linha (não comentário)
# do entrypoint.
GUARD_SRC, GUARD_DST = os.path.join(root, "infra/postgres/no-egress-guard.sh"), "/etc/postgresql/ptm-no-egress-guard.sh"
pg = S.get("postgres", {})
guard_mounted = any(v.get("type") == "bind" and v.get("source") == GUARD_SRC and v.get("target") == GUARD_DST
                    and v.get("read_only") for v in pg.get("volumes") or [])
ep_lines = "\n".join(pg.get("entrypoint") or []).splitlines()
guard_called = any(re.fullmatch(r"\s*bash " + re.escape(GUARD_DST) + r"\s*", l) for l in ep_lines)
for name in ("postgres", "redis"):
    s = S.get(name)
    if not s:
        bad("redes", f"sem serviço {name}")
        continue
    for n in nets(s):
        if internal(n):
            continue
        if name == "postgres" and n == "replication" and (N.get(n) or {}).get("external") and guard_mounted \
                and guard_called:
            continue
        bad("redes", f"{name} na rede não interna {n}")
for n in nets(S.get("web", {})):
    if not internal(n):
        bad("redes", f"web na rede não interna {n}")
EGRESS_OK = {"edge": {"public"}, "api": {"egress"}, "worker": {"egress"}, "backup-shipper": {"storagebox"},
             "postgres": {"replication"}}
for name, s in S.items():
    for n in nets(s):
        if not internal(n) and n not in EGRESS_OK.get(name, set()):
            bad("redes", f"{name} na rede com saída {n}")

# cdn
ORIGIN = re.compile(r"^https://[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]{1,5})?$")
vals = {}
for name in ("api", "web"):
    v = env(S.get(name, {})).get("CDN_PUBLIC_URL")
    vals[name] = v
    if not v:
        bad("cdn", f"{name} sem CDN_PUBLIC_URL")
    elif not ORIGIN.match(v):
        bad("cdn", f"{name}: CDN_PUBLIC_URL não é só a origem https://host[:porta]")
if vals.get("api") and vals.get("web") and vals["api"] != vals["web"]:
    bad("cdn", "CDN_PUBLIC_URL diferente na api e no web")

if fails:
    for f in fails:
        print("FALHOU " + f, file=sys.stderr)
    sys.exit(1)
PY
}

check "$TMP/cfg.json" "$ROOT/infra/env" || fail "compose de produção (ver as linhas acima)"

# 3. A guarda de saída do Postgres a funcionar, com tabelas de rotas fictícias (formato de /proc/net/route; o IP de
#    replicação 10.199.11.10 está na eth1). Interna = 0; rota por omissão pela eth1 = 64; pela eth0 (outra rede) = 0.
guard() { # guard <rotas> → código de saída
  local rc=0
  PTM_PG_REPLICATION_IP=10.199.11.10 PTM_ROUTE_FILE="$1" PTM_ROUTE6_FILE=/nonexistent \
    bash "$ROOT/infra/postgres/no-egress-guard.sh" 2>/dev/null || rc=$?
  echo "$rc"
}
H='Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT'
printf "$H\neth0\t000AC70A\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\neth1\t000BC70A\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n" > "$TMP/r-int"
printf "$H\neth1\t00000000\t010BC70A\t0003\t0\t0\t0\t00000000\t0\t0\t0\neth0\t000AC70A\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\neth1\t000BC70A\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n" > "$TMP/r-ext"
printf "$H\neth0\t00000000\t010AC70A\t0003\t0\t0\t0\t00000000\t0\t0\t0\neth0\t000AC70A\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\neth1\t000BC70A\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n" > "$TMP/r-other"
[ "$(guard "$TMP/r-int")" = 0 ] && [ "$(guard "$TMP/r-ext")" = 64 ] && [ "$(guard "$TMP/r-other")" = 0 ] \
  || fail "redes: infra/postgres/no-egress-guard.sh não recusa a rota por omissão pela rede de replicação"

if [ "$MODE" = --self-test ]; then
  # 3. Casos maus: cada mutação TEM de chumbar, e na verificação esperada.
  mutate() { # mutate <nome> <python que altera c (dict)>
    python3 -I - "$TMP/cfg.json" "$TMP/bad-$1.json" "$2" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
exec(sys.argv[3])
json.dump(c, open(sys.argv[2], "w"))
PY
  }
  n=0
  expect_fail() { # expect_fail <nome> <verificação> <cfg> <pasta env>
    local out
    if out=$(check "$3" "$4" 2>&1); then fail "autoteste: o caso mau '$1' passou"; fi
    grep -q "^FALHOU $2:" <<<"$out" || fail "autoteste: '$1' chumbou noutra verificação: $out"
    n=$((n + 1))
  }
  S='c["services"]'
  cases=(
    "porta-na-api|portas|${S}['api']['ports']=[{'target':8080,'published':'8080','protocol':'tcp','mode':'ingress'}]"
    "edge-porta-80|portas|${S}['edge']['ports'].append({'target':80,'published':'80','protocol':'tcp','mode':'ingress'})"
    "imagem-latest|imagens|${S}['web']['image']='ghcr.io/x/ptmarket-web:latest'"
    "imagem-sem-digest|imagens|${S}['redis']['image']='redis:8.10.4-alpine'"
    "sem-healthcheck|endurecimento|${S}['worker'].pop('healthcheck')"
    "healthcheck-desligado|endurecimento|${S}['api']['healthcheck']={'disable':True}"
    "sem-mem-limit|endurecimento|${S}['web'].pop('mem_limit')"
    "sem-read-only|endurecimento|${S}['redis']['read_only']=False"
    "sem-no-new-privileges|endurecimento|${S}['api']['security_opt']=[]"
    "cap-add-no-web|endurecimento|${S}['web']['cap_add']=['NET_ADMIN']"
    "privileged|endurecimento|${S}['worker']['privileged']=True"
    "api-127|endurecimento|${S}['api']['environment']['BIND_ADDR']='127.0.0.1:8080'"
    "api-512m|endurecimento|${S}['api']['mem_limit']='536870912'"
    "depends-started|endurecimento|${S}['api']['depends_on']['redis']['condition']='service_started'"
    "redis-allkeys-lru|redis|i=${S}['redis']['command'].index('noeviction'); ${S}['redis']['command'][i]='allkeys-lru'"
    "redis-sem-aof|redis|i=${S}['redis']['command'].index('--appendonly'); del ${S}['redis']['command'][i:i+2]"
    "redis-sem-maxmemory|redis|i=${S}['redis']['command'].index('--maxmemory'); del ${S}['redis']['command'][i:i+2]"
    "data-nao-interna|redes|c['networks']['data']['internal']=False"
    "redis-na-egress|redes|${S}['redis']['networks']['egress']=None"
    "replication-sem-guarda|redes|${S}['postgres']['entrypoint']=['/bin/bash','-c','exec docker-entrypoint.sh postgres']"
    "guarda-so-comentario|redes|${S}['postgres']['entrypoint']=['/bin/bash','-c','# bash /etc/postgresql/ptm-no-egress-guard.sh\nexec docker-entrypoint.sh postgres']"
    "guarda-nao-montada|redes|${S}['postgres']['volumes']=[v for v in ${S}['postgres']['volumes'] if 'no-egress' not in v.get('target','')]"
    "edge-nao-interna|redes|c['networks']['edge']['internal']=False"
    "trusted-rede-inteira|endurecimento|${S}['api']['environment']['TRUSTED_PROXY_CIDRS']=c['networks']['edge']['ipam']['config'][0]['subnet']"
    "edge-sem-ip-range|endurecimento|c['networks']['edge']['ipam']['config'][0].pop('ip_range')"
    "outro-ip-fixo-na-edge|endurecimento|${S}['api']['networks']={'edge':{'ipv4_address':'172.31.250.12'},'data':{},'egress':{}}"
    "imagem-outro-registo|imagens|${S}['api']['image']='ghcr.io/outro/ptmarket-api@sha256:'+'a'*64"
    "terceiros-fora-da-lista|imagens|${S}['redis']['image']='docker.io/bitnami/redis@sha256:'+'b'*64"
    "web-na-egress|redes|${S}['web']['networks']['egress']=None"
    "web-sem-cdn|cdn|${S}['web']['environment'].pop('CDN_PUBLIC_URL')"
    "api-cdn-com-caminho|cdn|${S}['api']['environment']['CDN_PUBLIC_URL']='https://cdn.ptmarket.pt/media'"
    "cdn-diferente|cdn|${S}['web']['environment']['CDN_PUBLIC_URL']='https://outra.cdn.pt'"
  )
  for c in "${cases[@]}"; do
    IFS='|' read -r name chk code <<<"$c"
    mutate "$name" "$code"
    expect_fail "$name" "$chk" "$TMP/bad-$name.json" "$ROOT/infra/env"
  done
  # .env.example com valor e requirepass ativo: cópias numa pasta temporária.
  mkdir "$TMP/env-bad"
  cp "$ROOT"/infra/env/*.env.example "$TMP/env-bad/"
  sed -i.orig 's/^API_DIGEST=$/API_DIGEST=sha256:abc/' "$TMP/env-bad/release.env.example"
  rm -f "$TMP/env-bad/"*.orig
  expect_fail "env-example-com-valor" segredos "$TMP/cfg.json" "$TMP/env-bad"
  # redis.conf.example com o utilizador default aberto.
  { cat "$ROOT/infra/compose/redis.conf.example"; echo 'user default on nopass ~* &* +@all'; } > "$TMP/redis-bad.conf"
  PTM_LINT_REDIS_EXAMPLE="$TMP/redis-bad.conf" expect_fail "redis-default-nopass" segredos "$TMP/cfg.json" "$ROOT/infra/env"
  # Compose real sem as imagens do Postgres/shipper no release.env: o config tem de falhar (prod-required.env).
  grep -v '^PTM_PG_IMAGE=' "$TMP/release.env" > "$TMP/release-sem-pg.env"
  if docker compose --env-file "$TMP/release-sem-pg.env" --env-file "$TMP/postgres.env" -f "$COMPOSE" config -q \
       >/dev/null 2>&1; then
    fail "autoteste: config sem PTM_PG_IMAGE devia falhar"
  fi
  n=$((n + 1))
  echo "OK: autoteste $n casos maus chumbados"
fi
echo "OK: portas imagens segredos endurecimento redis redes cdn"
