#!/usr/bin/env bash
# Verificador expand & contract (docs/runbooks/migrations-expand-contract.md).
# Uso: check-migration-compat.sh [pasta-das-migrations]   (por defeito: migrations)
# Variavel opcional: MIGRATION_BASELINE (por defeito 40; migrations <= baseline ficam fora).
# Compativel com bash 3.2 (macOS) e awk BSD/POSIX.
set -u

DIR="${1:-migrations}"
BASELINE="${MIGRATION_BASELINE:-40}"
HEADER_RE='^-- contract: .+; expandido em [0-9]{4}; sem uso desde .+'

# Le um .sql, remove comentarios, literais '...' e o corpo $$...$$ de
# CREATE FUNCTION/PROCEDURE; imprime "<padrao>|<instrucao>" por cada contract.
scan() {
  awk '
  function check(st,   t) {
    gsub(/[ \t\n]+/, " ", st); t = " " st " "
    if (t !~ /[A-Z]/) return
    if (t ~ / DROP (TABLE|VIEW|MATERIALIZED VIEW|FUNCTION|PROCEDURE|TYPE|SCHEMA|COLUMN|CONSTRAINT) /) hit("DROP", st)
    if (t ~ / RENAME /) hit("RENAME", st)
    if (t ~ / SET NOT NULL /) hit("SET NOT NULL", st)
    if (t ~ / ALTER (COLUMN )?[^ ]+ (SET DATA )?TYPE /) hit("ALTER COLUMN TYPE", st)
    if (t ~ /^ REVOKE /) hit("REVOKE", st)
  }
  function hit(p, st) { print p "|" st }
  { s = s $0 "\n" }
  END {
    n = length(s); i = 1; stmt = ""
    while (i <= n) {
      c = substr(s, i, 1); c2 = substr(s, i, 2)
      if (c2 == "--") {
        j = index(substr(s, i), "\n"); if (j == 0) break
        i += j - 1; continue
      }
      if (c2 == "/*") {
        j = index(substr(s, i + 2), "*/"); if (j == 0) break
        i += j + 3; stmt = stmt " "; continue
      }
      if (c == "\047") {
        i++
        while (i <= n) {
          if (substr(s, i, 2) == "\047\047") { i += 2; continue }
          if (substr(s, i, 1) == "\047") { i++; break }
          i++
        }
        stmt = stmt " Q "; continue
      }
      if (c == "$") {
        rest = substr(s, i, 64)
        if (match(rest, /^\$([A-Za-z_][A-Za-z_0-9]*)?\$/)) {
          tag = substr(rest, 1, RLENGTH)
          if (stmt ~ /^[ \t\n]*CREATE[ \t\n]+(OR[ \t\n]+REPLACE[ \t\n]+)?(FUNCTION|PROCEDURE)/) {
            j = index(substr(s, i + length(tag)), tag)
            if (j == 0) break
            i += length(tag) + j - 1 + length(tag); stmt = stmt " "; continue
          }
          i += length(tag); stmt = stmt " "; continue
        }
      }
      if (c == ";") { check(stmt); stmt = ""; i++; continue }
      stmt = stmt toupper(c); i++
    }
    check(stmt)
  }' "$1"
}

if [ ! -d "$DIR" ]; then
  echo "FAIL: pasta inexistente: $DIR" >&2
  exit 2
fi

fail=0
checked=0
for f in "$DIR"/[0-9][0-9][0-9][0-9]_*.sql; do
  [ -e "$f" ] || continue
  base=$(basename "$f")
  num=$((10#${base%%_*}))
  [ "$num" -le "$((10#$BASELINE))" ] && continue
  checked=$((checked + 1))
  hits=$(scan "$f")
  [ -z "$hits" ] && continue
  first=$(head -n 1 "$f")
  has_header=0
  if printf '%s\n' "$first" | grep -Eq "$HEADER_RE"; then
    has_header=1
    exp=$(printf '%s\n' "$first" | sed -E 's/.*expandido em ([0-9]{4}).*/\1/')
    if [ "$((10#$exp))" -ge "$num" ]; then
      echo "FAIL $base: 'expandido em $exp' tem de ser uma migration anterior a $num"
      fail=1
    fi
  fi
  while IFS= read -r line; do
    pat=${line%%|*}; stmt=${line#*|}
    if printf '%s' "$stmt" | grep -q 'PRODUCT_PRICE_HISTORY'; then
      echo "FAIL $base: $pat em product_price_history e proibido (Omnibus), mesmo com cabecalho"
      fail=1
    elif [ "$has_header" -eq 0 ]; then
      echo "FAIL $base: $pat sem cabecalho '-- contract: <o que sai>; expandido em <NNNN>; sem uso desde <commit>' na 1.a linha"
      fail=1
    fi
  done <<EOT
$hits
EOT
done

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "OK ($checked migrations verificadas, linha de base $BASELINE)"
