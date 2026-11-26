#!/usr/bin/env bash
# gemini-fix — чиним Gemini на своём VPN-сервере в одну команду. ZepVPN, MIT License.
# Исходный код: https://github.com/RustForNew/gemini-fix
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/RustForNew/gemini-fix/main/gemini-fix.sh)   меню
#   gemini-fix auto            подобрать выход самому: сервер напрямую → WARP → DNS → Psiphon
#   gemini-fix warp            Cloudflare WARP, Gemini идёт по IPv6
#   gemini-fix dns             умный DNS (MagicDNS) только для доменов Gemini
#   gemini-fix psiphon [CC,CC] Psiphon в контейнере (vps-psiphon), страны выхода, по умолчанию DE,NL,FR,GB,SE
#   gemini-fix socks HOST:PORT[:USER:PASS]   свой SOCKS, например резидентский IP
#   gemini-fix direct          адрес сервера и так хороший: только правила, без отдельного выхода
#   gemini-fix check           что сейчас видит Google и отвечает ли Gemini
#   gemini-fix remove [--purge]   убрать всё, что добавил скрипт (--purge: ещё и WARP с Psiphon)
#
# Remnawave: запускать на ноде (там, где контейнер remnanode). Скрипт правит профиль конфигурации через
# API панели, панель сама перезапускает ноды с этим профилем. Нужны адрес панели и API-токен:
#   gemini-fix warp --panel https://panel.example.com --token ТОКЕН [--profile ИМЯ]
# или переменные GEMINI_FIX_PANEL и GEMINI_FIX_TOKEN. Без них скрипт спросит.
#
# Что делает скрипт:
#   1. находит Xray: чистый Xray, 3x-ui, Marzban или ноду Remnawave. Для других — печатает кусок конфига;
#   2. поднимает выход для Gemini и спрашивает через него сам Gemini;
#   3. дописывает в Xray: выход gemini-out, правило «домены Gemini → gemini-out» самым первым,
#      блок QUIC (UDP 443) для этих доменов, sniffing на входах и вход для проверки 127.0.0.1:10899;
#   4. перезапускает Xray и спрашивает Gemini уже через Xray.
# Копии конфигов до правки — в /etc/gemini-fix/backup.
#
# Проверка «спросить Gemini без входа в аккаунт» взята из vps-psiphon
# (github.com/Chara-Freedom/vps-psiphon, MIT License, Copyright (c) 2026 Chara Freedom).
set -uo pipefail

VERSION=1.0
SELF_URL="${GEMINI_FIX_URL:-https://raw.githubusercontent.com/RustForNew/gemini-fix/main/gemini-fix.sh}"          # откуда скачать себя в /usr/local/bin при запуске через bash <(curl …)
STATE_DIR=/etc/gemini-fix
STATE="$STATE_DIR/state"
TEST_PORT=10899
TEST_PROTO=socks                         # вход для проверки; в Remnawave socks-входы запрещены — там http
RW_PANEL="${GEMINI_FIX_PANEL:-}"; RW_TOKEN="${GEMINI_FIX_TOKEN:-}"; RW_PROFILE=""; RW_UUID=""; RW_NODE=0; RW_NODES=""
WARP_PORT=40000
MAGIC_DOH=https://dns.magicdns.ru/dns-query
PSIPHON_REF=a42966845ecc5b477d14962b9ddf5c284dbc1bcd   # vps-psiphon 1.3, коммит от 10.11.2026
PSIPHON_POOL_DEFAULT="DE,NL,FR,GB,SE"
BAD_REGIONS=" RUS BLR CHN HKG IRN PRK CUB SYR "
UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'

# Домены Gemini и других ИИ-сервисов Google (64, собраны 26.11.2026): список из ролика ZepVPN
# от 17.09.2026, список v2fly google-deepmind и домены, которые Gemini открывал в наших замерах.
DOMAINS=(
  accountcapabilities-pa.googleapis.com agentaicode.googleapis.com ai.google.dev ai.studio
  aicode.googleapis.com aida.googleapis.com aisandbox-pa.googleapis.com aistudio.google.com
  alkalicore-pa.clients6.google.com alkalimakersuite-pa.clients6.google.com alkalimining-pa.googleapis.com
  antigravity-pa.googleapis.com antigravity-unleash.goog antigravity.google antigravity.google.com
  antigravity.googleapis.com appsgenaiserver-pa.clients.google.com appsgenaiserver-pa.clients6.google.com
  appsgenaiserver-pa.googleapis.com bard.google.com cloudaicompanion.googleapis.com cloudcode-pa.googleapis.com
  codeassist.google.com daily-cloudcode-pa.googleapis.com deepmind.com deepmind.google flow.google
  flow.google.com geller-pa.googleapis.com gemini.google gemini.google.com gemini.gstatic.com
  geminiweb-pa.clients.google.com geminiweb-pa.clients6.google.com gemma.ai generativeai.google
  generativelanguage.googleapis.com jules.google jules.google.com labs.google labs.google.com
  labstailwind.pa.googleapis.com makersuite.google.com notebook.google notebook.google.com
  notebooklm-pa.googleapis.com notebooklm.google notebooklm.google.com notebooklm.googleapis.com
  ogads-pa.clients6.google.com opal.google opal.google.com proactivebackend-pa.googleapis.com
  robinfrontend-pa.googleapis.com save-pa.googleapis.com searchlabspartnerservice-pa.googleapis.com
  signaler-pa.clients6.google.com signaler-pa.googleapis.com stitch.withgoogle.com
  subscriptionsfirstparty-pa.googleapis.com taskassist-pa.googleapis.com waa-pa.clients6.google.com
  webchannel-alkalimakersuite-pa.clients6.google.com xga-serving-pa.googleapis.com
)

# ---------------------------------------------------------------- вывод
if [ -t 1 ]; then G=$'\033[1;32m'; Y=$'\033[1;33m'; R=$'\033[1;31m'; B=$'\033[1m'; N=$'\033[0m'; else G= Y= R= B= N=; fi
say()  { printf '%s==>%s %s\n' "$G" "$N" "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '%s!!%s %s\n' "$Y" "$N" "$*" >&2; }
die()  { printf '%sОшибка:%s %s\n' "$R" "$N" "$*" >&2; exit 1; }

need_root() { [ "$(id -u)" = 0 ] || die "запустите от root (sudo -i)"; }

apt_install() {  # пакеты, которых нет
  local miss=() p
  for p in "$@"; do dpkg -s "$p" >/dev/null 2>&1 || miss+=("$p"); done
  [ ${#miss[@]} -eq 0 ] && return 0
  command -v apt-get >/dev/null || die "нужны пакеты ${miss[*]}, а apt-get нет. Скрипт рассчитан на Debian и Ubuntu"
  say "ставлю ${miss[*]}"
  DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${miss[@]}" >/dev/null 2>&1 || die "не поставились ${miss[*]}"
}

# ---------------------------------------------------------------- проверки Gemini
region() {  # $@ — путь (доп. параметры curl). Печатает три буквы страны, которую видит Google
  curl -s --max-time 25 -A "$UA" "$@" https://gemini.google.com/app 2>/dev/null \
    | grep -oE ',200,"[A-Z]{3}"' | head -1 | cut -d'"' -f2
}

# Спросить Gemini без входа. Код: 0 ответил, 1 отказал (ошибка 1060), 2 непонятно, 3 капча.
# В ASK — строка для человека. Алгоритм — vps-psiphon gemini-check (MIT): страница даёт поля сессии,
# одно сообщение «hi»; второй запрос по тому же соединению капает по байту, чтобы туннель с таймаутом
# простоя (Psiphon закрывает через 30 с) дождался ответа.
ASK=""
ask_gemini() {
  local d code bl sid errs where i=0 rc
  d="$(mktemp -d)" || { ASK="нет временной папки"; return 2; }
  local C=(-s "$@" -A "$UA" -H 'Accept-Language: en-US,en;q=0.9' -b "$d/jar" -c "$d/jar")
  code="$(curl "${C[@]}" --max-time 30 -o "$d/app" -w '%{http_code}' https://gemini.google.com/app 2>/dev/null || true)"
  bl="$(grep -oE '"cfb2h":"[^"]+"' "$d/app" 2>/dev/null | head -1 | cut -d'"' -f4)"
  sid="$(grep -oE '"FdrFJe":"[^"]+"' "$d/app" 2>/dev/null | head -1 | cut -d'"' -f4)"
  if [ -z "$bl" ] || [ -z "$sid" ]; then
    ASK="страница Gemini не открылась (ответ ${code:-нет})"; rm -rf "$d"; return 2
  fi
  local U='https://gemini.google.com/_/BardChatUi/data/assistant.lamda.BardFrontendService/StreamGenerate'
  local H=(-H 'Content-Type: application/x-www-form-urlencoded;charset=utf-8'
           -H 'Origin: https://gemini.google.com' -H 'Referer: https://gemini.google.com/' -H 'X-Same-Domain: 1')
  while ! grep -q message-done "$d/w" 2>/dev/null && [ "$i" -lt 65 ]; do sleep 2; printf x; i=$((i + 1)); done |
    curl --parallel "${C[@]}" "${H[@]}" --max-time 130 -o "$d/out" -w '%{stderr}message-done' \
      --data-urlencode 'f.req=[null,"[[\"hi\"],null,null]"]' \
      "$U?bl=${bl}&f.sid=${sid}&hl=en&_reqid=$(( RANDOM * 10 + 100000 ))&rt=c" \
      --next "${C[@]}" "${H[@]}" -X POST -T - --max-time 130 -o /dev/null "$U?rt=c" \
      >/dev/null 2>"$d/w"
  errs="$(grep -oE 'BardErrorInfo",\[[0-9]+' "$d/out" 2>/dev/null | grep -oE '[0-9]+' | sort -u | tr '\n' ' ')"
  where="$(grep -oE '\\"[^"\\]+\\",\\"SWML_DESCRIPTION' "$d/out" 2>/dev/null | head -1 | cut -d'"' -f2 | tr -d '\\')"
  if [[ " $errs " == *" 1060 "* ]]; then ASK="Gemini отказал: для него это неподдерживаемая страна (ошибка 1060)"; rc=1
  elif [ -n "$where" ]; then ASK="Gemini ответил и считает, что вы в стране: $where"; rc=0
  elif grep -q '"wrb.fr",null,"\[' "$d/out" 2>/dev/null; then ASK="Gemini ответил"; rc=0
  elif grep -qiE 'google\.[a-z.]+/sorry/' "$d/out" 2>/dev/null; then
    ASK="Google показал капчу на запрос без браузера: адрес общий, в браузере может работать"; rc=3
  else ASK="ответа нет${errs:+ (ошибки $errs)}"; rc=2; fi
  rm -rf "$d"; return $rc
}

# Подходит ли путь: Gemini ответил, или капча при хорошей стране.
JUDGE=""   # ok | captcha | no
judge() {  # $@ — путь
  local reg rc
  JUDGE=no
  reg="$(region "$@")"
  note "Google видит страну: ${reg:-не удалось узнать}"
  if [ -z "$reg" ] || [[ "$BAD_REGIONS" == *" $reg "* ]]; then return 1; fi
  note "спрашиваю Gemini (до двух минут)…"
  ask_gemini "$@"; rc=$?
  note "$ASK"
  [ $rc -eq 0 ] && { JUDGE=ok; return 0; }
  [ $rc -eq 3 ] && { JUDGE=captcha; warn "принимаю с оговоркой: страна правильная, но на голый запрос Google ответил капчей"; return 0; }
  return 1
}

# ---------------------------------------------------------------- где Xray
KIND=""; CFG=""; XRAY_BIN=""; DB=""; MZ_CTR=""; MZ_DIR=""
detect() {
  if [ -f /etc/x-ui/x-ui.db ] && [ -d /usr/local/x-ui ]; then
    KIND=3xui; DB=/etc/x-ui/x-ui.db; CFG=/usr/local/x-ui/bin/config.json
    XRAY_BIN="$(ls /usr/local/x-ui/bin/xray-linux-* 2>/dev/null | head -1)"
    return
  fi
  if [ -f /opt/marzban/docker-compose.yml ]; then
    KIND=marzban; MZ_DIR=/opt/marzban
    local x; x="$(sed -n 's/^[[:space:]]*XRAY_JSON[[:space:]]*=[[:space:]]*//p' /opt/marzban/.env 2>/dev/null | tr -d '"'"'" | tail -1)"
    CFG="${x:-/var/lib/marzban/xray_config.json}"
    [ -f "$CFG" ] || CFG=/var/lib/marzban/xray_config.json
    MZ_CTR="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -i marzban | grep -vi mysql | grep -vi maria | head -1)"
    return
  fi
  local c names=""
  command -v docker >/dev/null && names="$(docker ps --format '{{.Names}}' 2>/dev/null)"
  if grep -qi remnanode <<<"$names"; then KIND=remnawave; RW_NODE=1; TEST_PROTO=http; return; fi
  if grep -qix remnawave <<<"$names"; then KIND=remnawave; RW_NODE=0; TEST_PROTO=http; return; fi
  for c in /usr/local/etc/xray/config.json /etc/xray/config.json; do
    if [ -f "$c" ]; then KIND=xray; CFG="$c"; XRAY_BIN="$(command -v xray || echo /usr/local/bin/xray)"; return; fi
  done
  KIND=none
}

kind_name() {
  case "$KIND" in
    3xui) echo "3x-ui";; marzban) echo "Marzban";; xray) echo "Xray ($CFG)";;
    remnawave) [ "$RW_NODE" = 1 ] && echo "нода Remnawave" || echo "панель Remnawave (ноды здесь нет)";;
    *) echo "не найден";;
  esac
}

# ---------------------------------------------------------------- правка конфига (jq)
JQ_PROG='
def ours_rule: ((.outboundTag? // "") | startswith("gemini-"));
def ours_dns: (type == "object" and ((.address? // "") | test("magicdns")) and ((.domains? // []) | index("domain:gemini.google.com") != null));
def clean:
  .outbounds = ((.outbounds // []) | map(select(((.tag? // "") | IN("gemini-out", "gemini-block")) | not)))
  | .inbounds = ((.inbounds // []) | map(select((.tag? // "") != "gemini-test")))
  | .routing = (.routing // {})
  | .routing.rules = ((.routing.rules // []) | map(select(ours_rule | not)))
  | if .dns then .dns.servers = ((.dns.servers // []) | map(select(ours_dns | not))) else . end
  | if ($dropdns and .dns and ((.dns.servers // []) == ["localhost"]) and ((.dns | keys) == ["servers"])) then del(.dns) else . end;
def sniff:
  .inbounds |= map(
    if ((.protocol? // "") | IN("vless", "vmess", "trojan", "shadowsocks", "socks", "http", "hysteria", "hysteria2", "tuic"))
       and ((.tag? // "") != "api")
    then .sniffing = ((.sniffing // {}) + {enabled: true, routeOnly: false}
                      | .destOverride = (((.destOverride // []) + ["http", "tls", "quic"]) | unique))
    else . end);
def apply:
  clean
  | .outbounds += [$out, {tag: "gemini-block", protocol: "blackhole"}]
  | .inbounds += [{tag: "gemini-test", listen: "127.0.0.1", port: $port, protocol: $tproto,
                   settings: (if $tproto == "socks" then {auth: "noauth", udp: false} else {} end),
                   sniffing: {enabled: true, destOverride: ["http", "tls", "quic"]}}]
  | .routing.rules = [
      {type: "field", network: "udp", port: "443", domain: $doms, outboundTag: "gemini-block"},
      {type: "field", domain: $doms, outboundTag: "gemini-out"}
    ] + .routing.rules
  | if $mode == "dns" then
      .dns = (.dns // {})
      | .dns.servers = [{address: $doh, domains: $doms, skipFallback: true}]
                       + ((.dns.servers // []) | if length == 0 then ["localhost"] else . end)
    else . end
  | if $sniff then sniff else . end;
if $op == "apply" then apply else clean end
'

DOMS_JSON=""
doms_json() { DOMS_JSON="$(printf 'domain:%s\n' "${DOMAINS[@]}" | jq -R . | jq -sc .)"; }

OUT_JSON=""      # выход gemini-out
DNS_CREATED=0
patch() {  # $1 apply|clean, $2 вход, $3 выход, $4 sniff true|false
  local drop=false; [ "$DNS_CREATED" = 1 ] && drop=true
  jq --arg op "$1" --arg mode "${MODE:-}" --argjson out "${OUT_JSON:-null}" --argjson doms "$DOMS_JSON" \
     --argjson port "$TEST_PORT" --arg tproto "$TEST_PROTO" --arg doh "https+local://dns.magicdns.ru/dns-query" \
     --argjson sniff "$4" --argjson dropdns "$drop" "$JQ_PROG" "$2" > "$3"
}

xray_test() {  # $1 — полный конфиг
  case "$KIND" in
    xray|3xui)
      [ -x "$XRAY_BIN" ] || { warn "не нашёл бинарник Xray, пропускаю проверку конфига"; return 0; }
      if [ "$KIND" = 3xui ]; then
        XRAY_LOCATION_ASSET="$(dirname "$XRAY_BIN")" "$XRAY_BIN" run -test -c "$1" >/tmp/gemini-fix.test 2>&1
      else
        "$XRAY_BIN" run -test -c "$1" >/tmp/gemini-fix.test 2>&1
      fi ;;
    marzban)
      [ -n "$MZ_CTR" ] || { warn "контейнер Marzban не запущен, пропускаю проверку конфига"; return 0; }
      local t; t="$(dirname "$CFG")/.gemini-fix-test.json"; cp "$1" "$t"
      docker exec "$MZ_CTR" xray run -test -c "$t" >/tmp/gemini-fix.test 2>&1; local rc=$?; rm -f "$t"; return $rc ;;
  esac
}

restart_xray() {
  case "$KIND" in
    xray)    systemctl restart xray ;;
    3xui)    systemctl restart x-ui ;;
    marzban) (cd "$MZ_DIR" && docker compose restart >/dev/null 2>&1) || docker restart "$MZ_CTR" >/dev/null ;;
    remnawave) : ;;   # ноды перезапускает панель
  esac
}

wait_test_port() {  # $1 — сколько секунд ждать
  local i
  for i in $(seq 1 "${1:-30}"); do grep -q "127.0.0.1:$TEST_PORT " <<<"$(ss -lnt 2>/dev/null)" && return 0; sleep 1; done
  return 1
}
wait_test_port_gone() {  # после отката: Xray перезапущен уже без нашего входа
  local i
  sleep 2
  for i in $(seq 1 "${1:-30}"); do grep -q "127.0.0.1:$TEST_PORT " <<<"$(ss -lnt 2>/dev/null)" || return 0; sleep 1; done
  return 1
}

TP=()
test_path() {  # путь через вход для проверки
  if [ "$TEST_PROTO" = http ]; then TP=(--proxy "http://127.0.0.1:$TEST_PORT"); else TP=(--socks5-hostname "127.0.0.1:$TEST_PORT"); fi
}

BK=""
backup() {
  BK="$STATE_DIR/backup/$(date +%Y%m%d-%H%M%S)"; mkdir -p "$BK"
  case "$KIND" in
    3xui)    cp -a "$DB" "$BK/x-ui.db"; cp -a "$CFG" "$BK/config.json" 2>/dev/null ;;
    xray|marzban) cp -a "$CFG" "$BK/$(basename "$CFG")" ;;
    remnawave) : ;;   # профиль сохраняется в apply_config
  esac
  note "копия до правки: $BK"
}

restore() {
  warn "возвращаю конфиг из копии $BK"
  case "$KIND" in
    3xui)    cp -a "$BK/x-ui.db" "$DB" ;;
    xray|marzban) cp -a "$BK/$(basename "$CFG")" "$CFG" ;;
    remnawave)
      local f="$BK/profile-$RW_UUID.json" b; b="$(mktemp)"
      jq -n --arg u "$RW_UUID" --slurpfile c "$f" '{uuid: $u, config: $c[0]}' > "$b"
      rw_api PATCH /api/config-profiles "$b.resp" "$b"; rm -f "$b" "$b.resp" ;;
  esac
  restart_xray
}

# ---------------------------------------------------------------- Remnawave: профиль правим через API панели
rw_need() {
  [ -z "$RW_PANEL" ] && [ -r "$STATE_DIR/remnawave.panel" ] && RW_PANEL="$(cat "$STATE_DIR/remnawave.panel")"
  if [ -z "$RW_PANEL" ]; then
    [ -t 0 ] || die "укажите адрес панели: --panel https://panel.example.com"
    read -r -p "Адрес панели Remnawave (например https://panel.example.com): " RW_PANEL
  fi
  if [ -z "$RW_TOKEN" ]; then
    [ -t 0 ] || die "укажите API-токен панели: --token ТОКЕН (в панели: Настройки → API-токены)"
    read -r -s -p "API-токен панели (Настройки → API-токены; ввод не виден): " RW_TOKEN; echo
  fi
  RW_PANEL="${RW_PANEL%/}"
  [[ "$RW_PANEL" =~ ^https?:// ]] || RW_PANEL="https://$RW_PANEL"
  mkdir -p "$STATE_DIR"; printf '%s\n' "$RW_PANEL" > "$STATE_DIR/remnawave.panel"   # токен не сохраняем
}

RW_CODE=""
rw_api() {  # метод путь файл-ответа [файл-тела]; код ответа — в RW_CODE
  # Заголовки X-Forwarded-*: панель без них рвёт соединение, если к ней идут не через обратный прокси
  local a=(-sS --max-time 40 -X "$1" -o "$3" -w '%{http_code}' -H "Authorization: Bearer $RW_TOKEN"
           -H "X-Forwarded-For: 127.0.0.1" -H "X-Forwarded-Proto: https" -H "Accept: application/json")
  [ -n "${4:-}" ] && a+=(-H "Content-Type: application/json" --data-binary "@$4")
  RW_CODE="$(curl "${a[@]}" "$RW_PANEL$2" 2>/dev/null)"; RW_CODE="${RW_CODE:-000}"
}
rw_ok() {  # $1 — что делали, $2 — файл ответа
  case "$RW_CODE" in
    2??) return 0 ;;
    401|403) die "$1: панель не приняла токен ($RW_CODE). Нужен API-токен с правами на профили конфигурации и ноды" ;;
    000) die "$1: панель $RW_PANEL не ответила. Проверьте адрес. Если панель закрыта куки-защитой, укажите --panel http://127.0.0.1:3000 и запустите на сервере панели через SSH-туннель" ;;
    *) die "$1: панель ответила $RW_CODE: $(jq -c '.message // .errors // .' "$2" 2>/dev/null | head -c 400)" ;;
  esac
}

rw_pick_profile() {  # $1 — временная папка
  local d="$1" n ips
  rw_api GET /api/config-profiles "$d/profiles.json"; rw_ok "список профилей" "$d/profiles.json"
  n="$(jq '.response.configProfiles | length' "$d/profiles.json")"
  [ "$n" -gt 0 ] || die "в панели нет профилей конфигурации"
  if [ -n "$RW_PROFILE" ]; then
    RW_UUID="$(jq -r --arg p "$RW_PROFILE" '.response.configProfiles[] | select(.name == $p or .uuid == $p) | .uuid' "$d/profiles.json" | head -1)"
    [ -n "$RW_UUID" ] || die "в панели нет профиля «$RW_PROFILE»"
  else
    # профиль этой ноды: ищем ноду с адресом этого сервера
    rw_api GET /api/nodes "$d/nodes.json"; rw_ok "список нод" "$d/nodes.json"
    ips=" $(hostname -I 2>/dev/null) $(curl -4 -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace | sed -n 's/^ip=//p') $(hostname -f 2>/dev/null) "
    RW_UUID="$(jq -r --arg ips "$ips" '.response[] | select(.address as $a | $ips | contains(" " + $a + " ")) | .configProfile.activeConfigProfileUuid // empty' "$d/nodes.json" | head -1)"
    if [ -z "$RW_UUID" ] && [ "$n" = 1 ]; then RW_UUID="$(jq -r '.response.configProfiles[0].uuid' "$d/profiles.json")"; fi
  fi
  if [ -z "$RW_UUID" ]; then
    note "профили в панели:"
    jq -r '.response.configProfiles[] | "      \(.name)  (нод: \(.nodes | length))"' "$d/profiles.json"
    [ -t 0 ] || die "не понял, какой профиль править. Укажите: --profile ИМЯ"
    read -r -p "Какой профиль править (имя): " RW_PROFILE
    RW_UUID="$(jq -r --arg p "$RW_PROFILE" '.response.configProfiles[] | select(.name == $p) | .uuid' "$d/profiles.json" | head -1)"
    [ -n "$RW_UUID" ] || die "в панели нет профиля «$RW_PROFILE»"
  fi
  RW_PROFILE="$(jq -r --arg u "$RW_UUID" '.response.configProfiles[] | select(.uuid == $u) | .name' "$d/profiles.json")"
  RW_NODES="$(jq -r --arg u "$RW_UUID" '[.response.configProfiles[] | select(.uuid == $u) | .nodes[].name] | join(", ")' "$d/profiles.json")"
  note "профиль Remnawave: $RW_PROFILE (ноды: ${RW_NODES:-нет})"
}

# 3x-ui: правила и выходы живут в шаблоне Xray (настройка xrayTemplateConfig), входы — в таблице inbounds.
xui_template() {
  local t; t="$(sqlite3 "$DB" "SELECT value FROM settings WHERE key='xrayTemplateConfig';")"
  if [ -n "$t" ]; then printf '%s' "$t"
  else jq '.inbounds |= map(select((.tag // "") | startswith("inbound-") | not))' "$CFG"; fi
}
xui_put_template() {  # $1 — файл
  local f="$1"
  if [ -n "$(sqlite3 "$DB" "SELECT 1 FROM settings WHERE key='xrayTemplateConfig';")" ]; then
    sqlite3 "$DB" "UPDATE settings SET value = CAST(readfile('$f') AS TEXT) WHERE key='xrayTemplateConfig';"
  else
    sqlite3 "$DB" "INSERT INTO settings(key, value) VALUES('xrayTemplateConfig', CAST(readfile('$f') AS TEXT));"
  fi
}
xui_sniff() {
  local id s n
  for id in $(sqlite3 "$DB" "SELECT id FROM inbounds WHERE protocol IN ('vless','vmess','trojan','shadowsocks','socks','http','hysteria','hysteria2','tuic');"); do
    s="$(sqlite3 "$DB" "SELECT sniffing FROM inbounds WHERE id=$id;")"
    n="$(printf '%s' "${s:-"{}"}" | jq -c '(if type == "object" then . else {} end) + {enabled: true, routeOnly: false}
           | .destOverride = (((.destOverride // []) + ["http", "tls", "quic"]) | unique)' 2>/dev/null)" || continue
    sqlite3 "$DB" "UPDATE inbounds SET sniffing='${n//\'/\'\'}' WHERE id=$id;"
  done
}

# Применить: $1 apply|clean. Возвращает 0, если Xray поднялся с новым конфигом.
apply_config() {
  local op="$1" tmp full
  tmp="$(mktemp -d)"
  case "$KIND" in
    xray|marzban)
      jq -e . "$CFG" >/dev/null 2>&1 || die "$CFG — не чистый JSON (может, с комментариями). Уберите комментарии и запустите снова"
      patch "$op" "$CFG" "$tmp/new.json" true || die "jq не смог поправить конфиг"
      if ! xray_test "$tmp/new.json"; then sed -n 1,20p /tmp/gemini-fix.test >&2; die "Xray не принял новый конфиг, ничего не меняю"; fi
      cp "$tmp/new.json" "$CFG" ;;
    3xui)
      xui_template > "$tmp/tpl.json"
      jq -e . "$tmp/tpl.json" >/dev/null 2>&1 || die "шаблон Xray в 3x-ui не читается как JSON"
      patch "$op" "$tmp/tpl.json" "$tmp/tpl.new.json" false || die "jq не смог поправить шаблон"
      patch "$op" "$CFG" "$tmp/full.json" true || die "jq не смог поправить config.json"
      if ! xray_test "$tmp/full.json"; then sed -n 1,20p /tmp/gemini-fix.test >&2; die "Xray не принял новый конфиг, ничего не меняю"; fi
      xui_put_template "$tmp/tpl.new.json"
      [ "$op" = apply ] && xui_sniff ;;
    remnawave)
      rw_api GET "/api/config-profiles/$RW_UUID" "$tmp/resp.json"; rw_ok "чтение профиля" "$tmp/resp.json"
      jq '.response.config' "$tmp/resp.json" > "$tmp/cur.json"
      cp "$tmp/cur.json" "$BK/profile-$RW_UUID.json"
      patch "$op" "$tmp/cur.json" "$tmp/new.json" true || die "jq не смог поправить профиль"
      if jq -en --slurpfile a "$tmp/cur.json" --slurpfile b "$tmp/new.json" '$a[0] == $b[0]' >/dev/null; then
        note "профиль уже такой, панель не трогаю (ноды не перезапускаются)"
        rm -rf "$tmp"; return 0
      fi
      jq -n --arg u "$RW_UUID" --slurpfile c "$tmp/new.json" '{uuid: $u, config: $c[0]}' > "$tmp/body.json"
      rw_api PATCH /api/config-profiles "$tmp/resp.json" "$tmp/body.json"; rw_ok "сохранение профиля" "$tmp/resp.json"
      note "панель сохранила профиль «$RW_PROFILE» и перезапускает его ноды: ${RW_NODES:-нет}" ;;
  esac
  rm -rf "$tmp"
  restart_xray
  local wait=30; [ "$KIND" = remnawave ] && wait=120
  if [ "$KIND" = remnawave ] && [ "$RW_NODE" != 1 ]; then return 0; fi
  if [ "$op" = apply ]; then
    if ! wait_test_port "$wait"; then restore; die "Xray не поднял вход для проверки 127.0.0.1:$TEST_PORT за $wait с, вернул как было"; fi
  else
    wait_test_port_gone "$wait" || warn "Xray ещё держит вход 127.0.0.1:$TEST_PORT: проверьте, что он перезапустился"
  fi
  return 0
}

print_snippet() {
  local tmp; tmp="$(mktemp)"
  echo '{}' | patch apply /dev/stdin "$tmp" true 2>/dev/null || jq -n '{}' > "$tmp"
  echo
  say "Ваш Xray я не нашёл ($(kind_name)). Выход уже поднят. Допишите в конфиг Xray сами:"
  note "1. в outbounds — выход:"
  jq '.outbounds[0]' "$tmp"
  note "2. в routing.rules — эти два правила САМЫМИ ПЕРВЫМИ, выше правил для Google:"
  jq '.routing.rules' "$tmp"
  if [ "${MODE:-}" = dns ]; then note "3. в dns.servers — первым:"; jq '.dns.servers[0]' "$tmp"; fi
  note "И включите sniffing (http, tls, quic) на входах. В Remnawave это профиль конфигурации в панели."
  rm -f "$tmp"
}

# ---------------------------------------------------------------- выходы
PROBE=()
exit_direct() {
  OUT_JSON='{"tag":"gemini-out","protocol":"freedom","settings":{}}'
  PROBE=()
}

exit_warp() {
  if ! command -v warp-cli >/dev/null; then
    apt_install curl gpg lsb-release
    say "ставлю Cloudflare WARP из официального репозитория pkg.cloudflareclient.com"
    curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg | gpg --yes --dearmor \
      -o /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg || die "не скачался ключ репозитория WARP"
    echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $(lsb_release -cs) main" \
      > /etc/apt/sources.list.d/cloudflare-client.list
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cloudflare-warp >/dev/null 2>&1 || die "WARP не поставился"
  fi
  local w=(warp-cli --accept-tos) i
  "${w[@]}" registration show >/dev/null 2>&1 || "${w[@]}" registration new >/dev/null || die "WARP не зарегистрировался"
  "${w[@]}" mode proxy >/dev/null
  "${w[@]}" proxy port "$WARP_PORT" >/dev/null
  "${w[@]}" connect >/dev/null
  for i in $(seq 1 20); do grep -q Connected <<<"$("${w[@]}" status 2>/dev/null)" && break; sleep 2; done
  grep -q Connected <<<"$("${w[@]}" status 2>/dev/null)" || die "WARP не подключился: $("${w[@]}" status 2>&1 | tr '\n' ' ')"
  note "WARP работает как прокси 127.0.0.1:$WARP_PORT, остальной трафик сервера не трогает"
  # Выходу отдаём имя сайта, и WARP сам идёт к Google по IPv6. По IPv4 у WARP общий адрес, его Google считает Россией.
  OUT_JSON="{\"tag\":\"gemini-out\",\"protocol\":\"socks\",\"settings\":{\"servers\":[{\"address\":\"127.0.0.1\",\"port\":$WARP_PORT}]}}"
  PROBE=(--socks5-hostname "127.0.0.1:$WARP_PORT")
}

# Новая регистрация WARP — новый IPv6. Google ставит капчу на адрес, с которого много спрашивали;
# на новом адресе Gemini снова отвечает (проверено 26.11: капча, после перерегистрации ответ за 10 с).
warp_rereg() {
  local w=(warp-cli --accept-tos) i
  "${w[@]}" registration delete >/dev/null 2>&1
  "${w[@]}" registration new >/dev/null 2>&1 || return 1
  "${w[@]}" mode proxy >/dev/null; "${w[@]}" proxy port "$WARP_PORT" >/dev/null; "${w[@]}" connect >/dev/null
  for i in $(seq 1 20); do grep -q Connected <<<"$("${w[@]}" status 2>/dev/null)" && return 0; sleep 2; done
  return 1
}

exit_dns() {
  curl -s --max-time 10 -o /dev/null --doh-url "$MAGIC_DOH" https://gemini.google.com/ 2>/dev/null \
    || warn "curl не смог спросить MagicDNS (нет поддержки DoH?), проверка будет неточной"
  # Xray сам спрашивает MagicDNS только про домены Gemini и идёт на его посредника.
  OUT_JSON='{"tag":"gemini-out","protocol":"freedom","settings":{"domainStrategy":"UseIPv4"}}'
  PROBE=(--doh-url "$MAGIC_DOH")
}

PSI_POOL="$PSIPHON_POOL_DEFAULT"
exit_psiphon() {
  if ! command -v docker >/dev/null; then apt_install docker.io; systemctl enable --now docker >/dev/null 2>&1; fi
  if ! command -v vps-psiphon >/dev/null; then
    say "ставлю Psiphon через vps-psiphon (github.com/Chara-Freedom/vps-psiphon), страны выхода: $PSI_POOL"
    bash <(curl -fsSL "https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/$PSIPHON_REF/psiphon_install.sh") \
      --region "$PSI_POOL" || die "vps-psiphon не поставился"
  fi
  [ -r /etc/default/vps-psiphon ] || die "нет /etc/default/vps-psiphon"
  local BIND SOCKS_PORT
  BIND="$(sed -n 's/^BIND=//p' /etc/default/vps-psiphon | tail -1)"; BIND="${BIND:-127.0.0.1}"
  SOCKS_PORT="$(sed -n 's/^SOCKS_PORT=//p' /etc/default/vps-psiphon | tail -1)"; SOCKS_PORT="${SOCKS_PORT:-1080}"
  OUT_JSON="{\"tag\":\"gemini-out\",\"protocol\":\"socks\",\"settings\":{\"servers\":[{\"address\":\"$BIND\",\"port\":$SOCKS_PORT}]}}"
  PROBE=(--socks5-hostname "$BIND:$SOCKS_PORT")
  note "Psiphon работает как прокси $BIND:$SOCKS_PORT, только TCP"
}

SOCKS_ARG=""
exit_socks() {
  local h p u w
  IFS=: read -r h p u w <<<"$SOCKS_ARG"
  [ -n "$h" ] && [[ "$p" =~ ^[0-9]+$ ]] || die "нужно так: gemini-fix socks HOST:PORT или HOST:PORT:USER:PASS"
  if [ -n "${u:-}" ]; then
    OUT_JSON="$(jq -nc --arg h "$h" --argjson p "$p" --arg u "$u" --arg w "$w" \
      '{tag: "gemini-out", protocol: "socks", settings: {servers: [{address: $h, port: $p, users: [{user: $u, pass: $w}]}]}}')"
    PROBE=(--socks5-hostname "$h:$p" --proxy-user "$u:$w")
  else
    OUT_JSON="$(jq -nc --arg h "$h" --argjson p "$p" '{tag: "gemini-out", protocol: "socks", settings: {servers: [{address: $h, port: $p}]}}')"
    PROBE=(--socks5-hostname "$h:$p")
  fi
}

try_exit() {  # $1 — режим. Поднимает выход и проверяет его
  say "пробую: $(mode_name "$1")"
  case "$1" in
    direct) exit_direct ;; dns) exit_dns ;; socks) exit_socks ;;
    warp)
      exit_warp
      judge "${PROBE[@]}" || return 1
      [ "$JUDGE" = captcha ] || return 0
      say "на этот адрес WARP Google отвечает капчей — беру у WARP новый адрес"
      warp_rereg || { warn "WARP не перерегистрировался, оставляю как есть"; return 0; }
      judge "${PROBE[@]}"; return $? ;;
    psiphon)
      exit_psiphon
      local t
      for t in 1 2 3 4 5; do
        judge "${PROBE[@]}" && return 0
        [ $t -lt 5 ] || break
        say "этот выход Psiphon не подошёл, беру новый ($t из 4)"; vps-psiphon rotate >/dev/null 2>&1
      done
      return 1 ;;
  esac
  judge "${PROBE[@]}"
}

mode_name() {
  case "$1" in
    direct) echo "адрес самого сервера";; warp) echo "Cloudflare WARP по IPv6";; dns) echo "умный DNS (MagicDNS)";;
    psiphon) echo "Psiphon";; socks) echo "свой прокси (SOCKS)";; *) echo "$1";;
  esac
}

# ---------------------------------------------------------------- команды
save_state() {
  mkdir -p "$STATE_DIR"
  printf 'MODE=%s\nKIND=%s\nDNS_CREATED=%s\nDATE=%s\n' "$MODE" "$KIND" "$DNS_CREATED" "$(date -u +%FT%TZ)" > "$STATE"
}

install_self() {
  [ -x /usr/local/bin/gemini-fix ] && [ "$0" = /usr/local/bin/gemini-fix ] && return
  if [ -f "$0" ] && [ -r "$0" ] && [[ "$0" != /dev/fd/* ]] && [[ "$0" != /proc/* ]]; then
    install -m 755 "$0" /usr/local/bin/gemini-fix 2>/dev/null
  elif [ -n "$SELF_URL" ]; then
    curl -fsSL "$SELF_URL" -o /usr/local/bin/gemini-fix 2>/dev/null && chmod 755 /usr/local/bin/gemini-fix
  fi
}

cmd_fix() {  # $1 — режим или auto
  need_root; apt_install curl jq
  detect; doms_json
  say "Xray: $(kind_name)"
  [ "$KIND" = 3xui ] && apt_install sqlite3
  [ "$KIND" = marzban ] && [ -z "$MZ_CTR" ] && warn "контейнер Marzban не запущен"
  local rwtmp=""
  if [ "$KIND" = remnawave ]; then
    [ "$RW_NODE" = 1 ] || die "здесь панель Remnawave без ноды. Запустите скрипт на ноде (где контейнер remnanode): выход ставится там, где работает Xray"
    rw_need; rwtmp="$(mktemp -d)"; rw_pick_profile "$rwtmp"; rm -rf "$rwtmp"
  fi
  local want="$1" m
  if [ "$want" = auto ]; then
    MODE=""
    for m in direct warp dns psiphon; do
      if try_exit "$m"; then MODE="$m"; break; fi
      [ "$m" = warp ] && command -v warp-cli >/dev/null && warp-cli --accept-tos disconnect >/dev/null 2>&1
    done
    [ -n "$MODE" ] || die "ни один выход не прошёл. Остаётся резидентский IP: gemini-fix socks HOST:PORT:USER:PASS"
  else
    MODE="$want"
    try_exit "$MODE" || {
      [ -t 0 ] || die "выход «$(mode_name "$MODE")» не прошёл проверку"
      read -r -p "Выход не прошёл проверку. Всё равно прописать его в Xray? [y/N] " a
      [[ "$a" =~ ^[YyДд] ]] || die "ничего не менял"
    }
  fi
  say "выход для Gemini: $(mode_name "$MODE")"

  if [ "$KIND" = none ]; then print_snippet; exit 0; fi
  # DNS-блок, которого не было, при откате убираем целиком
  if [ "$MODE" = dns ]; then
    local src="$CFG"; [ "$KIND" = 3xui ] && src=<(xui_template)
    if [ "$KIND" = remnawave ]; then
      local r; r="$(mktemp)"; rw_api GET "/api/config-profiles/$RW_UUID" "$r"; rw_ok "чтение профиля" "$r"
      jq -e '.response.config.dns' "$r" >/dev/null 2>&1 && DNS_CREATED=0 || DNS_CREATED=1; rm -f "$r"
    else
      jq -e '.dns' "$src" >/dev/null 2>&1 && DNS_CREATED=0 || DNS_CREATED=1
    fi
  fi
  backup
  say "дописываю в Xray: выход gemini-out, правила для ${#DOMAINS[@]} доменов первыми, блок QUIC, sniffing"
  apply_config apply
  save_state
  install_self

  if [ "$KIND" = remnawave ] && [ -n "$RW_NODES" ]; then
    note "выход ($(mode_name "$MODE")) должен стоять на КАЖДОЙ ноде этого профиля: $RW_NODES."
    note "на остальных нодах запустите тот же режим — профиль уже готов, ноды лишний раз не перезапустятся"
  fi
  say "проверяю уже через Xray (вход 127.0.0.1:$TEST_PORT)"
  test_path
  if judge "${TP[@]}"; then
    if [ "$JUDGE" = ok ]; then echo; say "${B}Готово. Gemini через этот сервер работает.${N}"
    else echo; say "${B}Готово. Google видит правильную страну.${N} Запрос без браузера получил капчу, в браузере Gemini должен открыться"; fi
  else
    echo; warn "Правила стоят, но через Xray Gemini не ответил. Посмотрите: gemini-fix check"
  fi
  if [ -x /usr/local/bin/gemini-fix ]; then
    note "проверить ещё раз: gemini-fix check   убрать всё: gemini-fix remove"
  else
    note "проверить ещё раз или убрать всё — запустите скрипт снова и выберите пункт в меню"
  fi
}

cmd_check() {
  detect
  say "Xray: $(kind_name)"
  [ -r "$STATE" ] && { . "$STATE"; note "скрипт настроил: $(mode_name "${MODE:-?}") ($DATE)"; }
  say "сам сервер, напрямую"
  judge || true
  if grep -q "127.0.0.1:$TEST_PORT " <<<"$(ss -lnt 2>/dev/null)"; then
    say "через Xray, как пойдёт клиент"
    test_path; judge "${TP[@]}" || true
  fi
}

cmd_remove() {
  need_root; apt_install curl jq
  detect; doms_json
  [ -r "$STATE" ] && . "$STATE"
  DNS_CREATED="${DNS_CREATED:-0}"
  case "$KIND" in
    xray|3xui|marzban|remnawave)
      [ "$KIND" = 3xui ] && apt_install sqlite3
      if [ "$KIND" = remnawave ]; then local rwtmp; rw_need; rwtmp="$(mktemp -d)"; rw_pick_profile "$rwtmp"; rm -rf "$rwtmp"; fi
      backup; say "убираю из Xray всё, что добавил скрипт"; apply_config clean
      note "sniffing на входах оставил включённым: он ничему не мешает" ;;
    *) warn "Xray не найден, конфиг не трогаю" ;;
  esac
  if [ "${1:-}" = --purge ]; then
    command -v warp-cli >/dev/null && { say "удаляю WARP"; warp-cli --accept-tos disconnect >/dev/null 2>&1
      DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq cloudflare-warp >/dev/null 2>&1
      rm -f /etc/apt/sources.list.d/cloudflare-client.list; }
    command -v vps-psiphon >/dev/null && { say "удаляю Psiphon"; vps-psiphon uninstall >/dev/null 2>&1; }
  fi
  rm -f "$STATE"
  say "готово, копии конфигов остались в $STATE_DIR/backup"
}

menu() {
  echo
  echo "${B}Чиним Gemini — ZepVPN${N}  (версия $VERSION)"
  echo "  1) Авто: подобрать выход самому"
  echo "  2) WARP по IPv6"
  echo "  3) Умный DNS (MagicDNS)"
  echo "  4) Psiphon"
  echo "  5) Свой прокси (SOCKS, например резидентский IP)"
  echo "  6) Проверить, что сейчас"
  echo "  7) Убрать всё"
  read -r -p "Выберите [1]: " c
  case "${c:-1}" in
    1) cmd_fix auto ;; 2) cmd_fix warp ;; 3) cmd_fix dns ;; 4) cmd_fix psiphon ;;
    5) read -r -p "SOCKS в виде HOST:PORT или HOST:PORT:USER:PASS: " SOCKS_ARG; cmd_fix socks ;;
    6) cmd_check ;; 7) cmd_remove ;;
    *) die "нет такого пункта" ;;
  esac
}

main() {
  local args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --panel)   RW_PANEL="${2:-}"; shift 2 ;;
      --token)   RW_TOKEN="${2:-}"; shift 2 ;;
      --profile) RW_PROFILE="${2:-}"; shift 2 ;;
      *)         args+=("$1"); shift ;;
    esac
  done
  set -- "${args[@]+"${args[@]}"}"
  case "${1:-}" in
    "")       [ -t 0 ] && menu || cmd_fix auto ;;
    auto|warp|dns|direct) cmd_fix "$1" ;;
    psiphon)  [ -n "${2:-}" ] && PSI_POOL="$2"; cmd_fix psiphon ;;
    socks)    SOCKS_ARG="${2:-}"; cmd_fix socks ;;
    check)    cmd_check ;;
    remove)   cmd_remove "${2:-}" ;;
    -h|--help|help) sed -n '2,31p' "$0" 2>/dev/null || echo "gemini-fix auto|warp|dns|psiphon|socks|direct|check|remove" ;;
    *)        die "не знаю команду «$1». Помощь: gemini-fix help" ;;
  esac
}
main "$@"
