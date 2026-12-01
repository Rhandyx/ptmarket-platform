#!/usr/bin/env bash
# Teste do verificador expand & contract. Compativel com bash 3.2.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
CHECK="$HERE/../check-migration-compat.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fails=0

# case <nome> <esperado 0|1> <conteudo da migration 0041; vazio = pasta vazia>
run_case() {
  local name=$1 want=$2 body=$3 d="$TMP/$1"
  mkdir -p "$d"
  [ -n "$body" ] && printf '%s\n' "$body" > "$d/0041_teste.sql"
  "$CHECK" "$d" >/dev/null 2>&1
  local got=$?
  if [ "$got" -eq "$want" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name (esperado $want, obtido $got)"; fails=$((fails + 1))
  fi
}

run_case aditiva 0 'CREATE TABLE x (id BIGINT);
ALTER TABLE y ADD COLUMN z INT DEFAULT 0;'
run_case drop_sem_cabecalho 1 'ALTER TABLE y DROP COLUMN z;'
run_case drop_com_cabecalho 0 '-- contract: y.z sai; expandido em 0035; sem uso desde abc1234
ALTER TABLE y DROP COLUMN z;'
run_case rename_em_comentario 0 '-- ALTER TABLE y RENAME COLUMN a TO b;
/* DROP TABLE y; */
CREATE TABLE x (id BIGINT);'
run_case pasta_vazia 0 ''
run_case corpo_funcao_ignorado 0 'CREATE OR REPLACE FUNCTION f() RETURNS void AS $$ BEGIN DROP TABLE tmp; END $$ LANGUAGE plpgsql;'
run_case set_not_null 1 'ALTER TABLE y ALTER COLUMN z SET NOT NULL;'
run_case alter_type 1 'ALTER TABLE y ALTER COLUMN z TYPE BIGINT;'
run_case revoke 1 'REVOKE ALL ON y FROM app;'
run_case omnibus_nunca 1 '-- contract: x; expandido em 0035; sem uso desde abc
ALTER TABLE product_price_history DROP COLUMN x;'
run_case string_ignorada 0 "INSERT INTO t VALUES ('DROP TABLE x');"
run_case baseline_ignorada 0 ''

# migration <= 0040 com DROP fica fora da verificacao
d="$TMP/base"; mkdir -p "$d"; echo 'DROP TABLE x;' > "$d/0040_velha.sql"
if "$CHECK" "$d" >/dev/null 2>&1; then echo "ok   linha_de_base"; else echo "FAIL linha_de_base"; fails=$((fails + 1)); fi

if [ "$fails" -ne 0 ]; then echo "FAIL ($fails)"; exit 1; fi
echo "OK"
