#!/bin/bash
# Corre no 1.º arranque (volume novo), como o utilizador postgres. Cria os papéis da aplicação.
# Passwords: para cada uma, <NOME>_FILE (caminho de um ficheiro legível pelo postgres; produção: o entrypoint do
# infra/compose/postgres.yml copia-os do diretório de segredos para o tmpfs) OU <NOME> no ambiente (dev e testes).
# As duas ao mesmo tempo, nenhuma, vazia ou com mudança de linha no meio = recusado.
# Nunca passam no argv: vão pelo ambiente do psql e entram no SQL com \getenv (o argv é visível no `ps` do host).
#   PTM_MIGRATOR_PASSWORD, PTM_APP_PASSWORD, PTM_WORKER_PASSWORD
set -euo pipefail

read_secret() {
  local name=$1 file_var="${1}_FILE" value
  if [ -n "${!file_var:-}" ]; then
    [ -z "${!name:-}" ] || { echo "01-roles.sh: $name e $file_var definidas ao mesmo tempo; recusado" >&2; exit 64; }
    [ -f "${!file_var}" ] && [ -r "${!file_var}" ] || { echo "01-roles.sh: $file_var ilegível" >&2; exit 64; }
    # $(<f) tira as mudanças de linha do fim (o `echo x > f` deixa uma).
    value=$(<"${!file_var}")
  else
    value=${!name:-}
  fi
  [ -n "$value" ] || { echo "01-roles.sh: $name vazia; recusado" >&2; exit 64; }
  case "$value" in *$'\n'*|*$'\r'*) echo "01-roles.sh: $name com mudança de linha; recusado" >&2; exit 64 ;; esac
  export "$name=$value"
  unset "$file_var"
}

for v in PTM_MIGRATOR_PASSWORD PTM_APP_PASSWORD PTM_WORKER_PASSWORD; do
  read_secret "$v"
done

psql -X -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
-- As passwords chegam ao servidor em claro dentro do CREATE ROLE: nesta sessão nada é registado (pgaudit, log de
-- instruções, de duração e de erros). Valores só desta sessão; a ligação fecha no fim do ficheiro.
SET pgaudit.log = 'none';
SET log_statement = 'none';
SET log_min_duration_statement = -1;
SET log_min_error_statement = 'panic';
\getenv mig PTM_MIGRATOR_PASSWORD
\getenv app PTM_APP_PASSWORD
\getenv wrk PTM_WORKER_PASSWORD
CREATE ROLE ptmarket_app LOGIN NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE PASSWORD :'app';
CREATE ROLE ptmarket_worker LOGIN NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE PASSWORD :'wrk';
CREATE ROLE ptmarket_migrator LOGIN CREATEDB CREATEROLE NOSUPERUSER NOBYPASSRLS PASSWORD :'mig';
GRANT ptmarket_app, ptmarket_worker TO ptmarket_migrator WITH INHERIT FALSE, SET TRUE;
ALTER DATABASE ptmarket OWNER TO ptmarket_migrator;
SQL
unset PTM_MIGRATOR_PASSWORD PTM_APP_PASSWORD PTM_WORKER_PASSWORD
# Cópias que o entrypoint de produção pôs no tmpfs (infra/compose/postgres.yml): o initdb já usou a do superuser e
# os papéis já estão criados, por isso deixam de ser precisas. Em dev a pasta não existe.
if [ -d /run/ptm-pg/secrets ]; then
  find /run/ptm-pg/secrets -maxdepth 1 -type f -delete
fi
psql -X -v ON_ERROR_STOP=1 -U postgres -d ptmarket <<'SQL'
ALTER SCHEMA public OWNER TO ptmarket_migrator;
SQL
