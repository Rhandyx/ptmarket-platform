#!/usr/bin/env bash
# Alerta do HOST (épico 05/14) pelos mesmos canais do worker (ALERT_* do cartão 02/11: Telegram e/ou Discord).
#   ptm-alert.sh <chave> <mensagem>
# <chave>: identifica o problema ([a-z0-9:._@-], até 100) para não repetir o mesmo aviso antes de
# PTM_ALERT_REPEAT_MIN minutos (omissão 60). <mensagem>: texto curto SEM dados sensíveis (nomes de unidades,
# percentagens, MB); nunca URLs, IPs, passwords nem conteúdo de logs. Vai prefixada com "[ptmarket <rótulo>]".
# Variáveis (opcionais):
#   PTM_ALERT_ENV       ficheiro com os ALERT_* (omissão /etc/ptmarket/worker.env), lido linha a linha (NOME=valor),
#                       nunca executado; só ALERT_TELEGRAM_BOT_TOKEN, ALERT_TELEGRAM_CHAT_ID, ALERT_DISCORD_WEBHOOK_URL.
#   PTM_HOST_LABEL      rótulo do VPS na mensagem (omissão: hostname -s).
#   PTM_ALERT_STATE_DIR estado do "já avisado" (omissão /run/ptmarket/alerts; tmpfs do systemd).
#   PTM_ALERT_DRY_RUN=1 não envia: só escreve a linha JSON (testes).
# Os segredos nunca vão no argv: o curl lê o URL (que leva o token) de um descritor (--config), não da linha de
# comando visível no `ps`. Saída: 0 = enviado (ou suprimido por repetição); 1 = nenhum canal aceitou; 2 = uso.
set -euo pipefail
export LC_ALL=C
umask 077

log() { printf '{"ts":"%s","event":"host_alert","key":"%s","status":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2"; }

[ $# -eq 2 ] || { echo "uso: ptm-alert.sh <chave> <mensagem>" >&2; exit 2; }
key=$1 msg=$2
[[ $key =~ ^[a-z0-9][a-z0-9:._@-]{0,99}$ ]] || { echo "ptm-alert.sh: chave inválida" >&2; exit 2; }
[ -n "$msg" ] || { echo "ptm-alert.sh: mensagem vazia" >&2; exit 2; }
# Sem caracteres de controlo (TAB, mudanças de linha, ESC, DEL…): o JSON do Discord só escapa \ e ".
if [[ $msg == *$'\n'* ]] || LC_ALL=C grep -q '[[:cntrl:]]' <<<"$msg"; then
  echo "ptm-alert.sh: mensagem com caracteres de controlo" >&2; exit 2
fi
[ ${#msg} -le 500 ] || msg=${msg:0:500}
label=${PTM_HOST_LABEL:-$(hostname -s 2>/dev/null || echo vps)}
[[ $label =~ ^[A-Za-z0-9._-]{1,63}$ ]] || label=vps
text="[ptmarket $label] $msg"

# Repetição: um aviso por chave a cada PTM_ALERT_REPEAT_MIN minutos.
state=${PTM_ALERT_STATE_DIR:-/run/ptmarket/alerts}
repeat=${PTM_ALERT_REPEAT_MIN:-60}
[[ $repeat =~ ^[0-9]{1,5}$ ]] || repeat=60
mkdir -p "$state"
stamp="$state/${key//[:@]/_}"
if [ -f "$stamp" ] && [ -n "$(find "$stamp" -mmin -"$repeat" 2>/dev/null)" ]; then
  log "$key" suppressed
  exit 0
fi

# ALERT_* do ficheiro de ambiente, sem o executar. Aceita valor entre aspas simples ou duplas.
tg_token='' tg_chat='' dc_url=''
envf=${PTM_ALERT_ENV:-/etc/ptmarket/worker.env}
if [ -r "$envf" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ALERT_TELEGRAM_BOT_TOKEN=*|ALERT_TELEGRAM_CHAT_ID=*|ALERT_DISCORD_WEBHOOK_URL=*) ;;
      *) continue ;;
    esac
    name=${line%%=*} val=${line#*=}
    val=${val%$'\r'}
    if [[ $val =~ ^\"(.*)\"$ || $val =~ ^\'(.*)\'$ ]]; then val=${BASH_REMATCH[1]}; fi
    case "$name" in
      ALERT_TELEGRAM_BOT_TOKEN) tg_token=$val ;;
      ALERT_TELEGRAM_CHAT_ID) tg_chat=$val ;;
      ALERT_DISCORD_WEBHOOK_URL) dc_url=$val ;;
    esac
  done < "$envf"
fi
# Formatos estritos: nada que possa injetar opções na configuração do curl.
[[ $tg_token =~ ^[0-9]{1,20}:[A-Za-z0-9_-]{20,100}$ ]] || tg_token=
[[ $tg_chat =~ ^(-?[0-9]{1,20}|@[A-Za-z0-9_]{5,32})$ ]] || tg_chat=
[[ $dc_url =~ ^https://(discord\.com|discordapp\.com)/api/webhooks/[0-9]{1,25}/[A-Za-z0-9_-]{20,100}$ ]] || dc_url=

if [ "${PTM_ALERT_DRY_RUN:-0}" = 1 ]; then
  log "$key" dry_run
  touch "$stamp"
  exit 0
fi

# Só \ e " (o texto já não tem caracteres de controlo: mensagem validada acima, rótulo só [A-Za-z0-9._-]).
json_escape() { local s=$1; s=${s//\\/\\\\}; s=${s//\"/\\\"}; printf '%s' "$s"; }
sent=0
if [ -n "$tg_token" ] && [ -n "$tg_chat" ]; then
  if curl -sS -o /dev/null --fail --max-time 10 --proto '=https' \
       --config <(printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$tg_token") \
       --data-urlencode "chat_id=$tg_chat" --data-urlencode "text=$text" \
       --data-urlencode "disable_web_page_preview=true" 2>/dev/null; then
    sent=1
  fi
fi
if [ -n "$dc_url" ]; then
  if printf '{"content":"%s","allowed_mentions":{"parse":[]}}' "$(json_escape "$text")" \
     | curl -sS -o /dev/null --fail --max-time 10 --proto '=https' -H 'Content-Type: application/json' \
         --config <(printf 'url = "%s"\n' "$dc_url") --data-binary @- 2>/dev/null; then
    sent=1
  fi
fi
if [ "$sent" = 1 ]; then
  touch "$stamp"
  log "$key" sent
  exit 0
fi
log "$key" error
exit 1
