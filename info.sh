#!/bin/bash
# Состояние связки «планировщик — Prometheus — Grafana — почта».
# Только чтение. Запуск: ./info.sh [каталог планировщика] [каталог monitoring]

SCHED_DIR="${1:-/opt/schks-6.0.9/schks_42001}"
MON_DIR="${2:-/opt/monitoring}"

HOST_IP=$(hostname -I | awk '{print $1}')
PROM="http://localhost:9090"
GRAF="http://localhost:3000"
MAIL="http://localhost:8025"

ok()   { echo "  [ ok ] $*"; }
bad()  { echo "  [ !! ] $*"; PROBLEMS+=("$*"); }
info() { echo "         $*"; }
head_() { echo; echo "=== $* ==="; }
PROBLEMS=()

jq_() { python3 -c "import json,sys;
try: d=json.load(sys.stdin)
except Exception as e: print('не JSON:', e); sys.exit(0)
$1" 2>/dev/null; }

head_ "0. Исходные данные"
info "каталог планировщика: $SCHED_DIR"
info "каталог мониторинга:  $MON_DIR"
info "адрес машины:         $HOST_IP"

# ---------- настройки планировщика ----------
head_ "1. Настройки планировщика"
APP="$SCHED_DIR/appsettings.json"
if [ ! -f "$APP" ]; then
    bad "нет файла $APP"
else
    python3 -m json.tool "$APP" >/dev/null 2>&1 && ok "appsettings.json — валидный JSON" \
        || bad "appsettings.json битый: $(python3 -m json.tool "$APP" 2>&1 | tail -1)"
    eval "$(python3 - "$APP" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
m = d.get("Monitoring", {}).get("GrafanaSettings", {})
a = d.get("AlertingSettings", {})
def q(s): return "'" + str(s).replace("'", "'\\''") + "'"
print("G_ADDR=" + q(m.get("Address", "")))
print("G_AUTH=" + q(m.get("Auth", "")))
print("A_ENABLED=" + q(a.get("Enabled", "")))
print("A_UID=" + q(a.get("Uid", "")))
print("A_PROM=" + q(a.get("PrometheusAddress", "")))
print("A_RECV=" + q(",".join(a.get("ReceiverTypes", []))))
print("A_MAILS=" + q(a.get("EmailSettings", {}).get("EmailAddresses", "")))
print("A_HOOK=" + q(a.get("WebHookSettings", {}).get("Url", "")))
print("A_REPEAT=" + q(a.get("RepeatInterval", "")))
PY
)"
    [ "$A_ENABLED" = "True" ] && ok "AlertingSettings.Enabled = true" || bad "AlertingSettings.Enabled = $A_ENABLED (нужно true)"
    info "Grafana:        $G_ADDR  (Auth: $G_AUTH)"
    info "Prometheus:     $A_PROM"
    info "Uid источника:  $A_UID"
    info "каналы:         $A_RECV"
    info "получатели:     $A_MAILS"
    info "вебхук:         $A_HOOK"
    info "RepeatInterval: $A_REPEAT"
    case "$G_ADDR$A_PROM$A_HOOK" in
        *localhost*|*127.0.0.1*) bad "в адресах есть localhost — Grafana из контейнера так до хоста не достучится" ;;
    esac
fi

PORT=$(python3 - "$SCHED_DIR" <<'PY'
import json, os, re, sys
for f in ("appsettings.Production.json", "appsettings.json"):
    p = os.path.join(sys.argv[1], f)
    if os.path.exists(p):
        m = re.search(r'https?://[^"]*?:(\d{2,5})', open(p, encoding="utf-8-sig").read())
        if m:
            print(m.group(1)); break
PY
)
info "порт планировщика:    ${PORT:-не определён}"

# ---------- служба ----------
head_ "2. Служба планировщика"
if [ -n "$PORT" ]; then
    UNIT=$(systemctl list-units --type=service --no-pager --plain 2>/dev/null \
           | grep -oE "[A-Za-z0-9._-]*${PORT}[A-Za-z0-9._-]*\.service" | head -1)
else
    UNIT=""
fi
if [ -z "$UNIT" ]; then
    bad "юнит планировщика не найден${PORT:+ по порту $PORT}"
else
    STATE=$(systemctl is-active "$UNIT")
    [ "$STATE" = "active" ] && ok "$UNIT — $STATE" || bad "$UNIT — $STATE"
    for p in /healthz /metrics; do
        code=$(curl -o /dev/null -s -m 5 -w '%{http_code}' "http://localhost:$PORT$p")
        case "$p:$code" in
            /healthz:200) ok "$p → 200" ;;
            /healthz:*)   bad "$p → $code (ожидалось 200)" ;;
            /metrics:200) ok "$p → 200, метрики публикуются" ;;
            /metrics:*)   info "$p → $code — метрики не публикуются (известное поведение сборки)" ;;
        esac
    done
    N=$(journalctl -u "$UNIT" --since -10min 2>/dev/null | grep -c 'Unauthorized')
    [ "$N" -eq 0 ] && ok "ошибок авторизации в Grafana за 10 минут: 0" \
                   || bad "ошибок Unauthorized за 10 минут: $N — пароль в Auth не совпадает с паролем Grafana"
    E=$(journalctl -u "$UNIT" --since -10min 2>/dev/null | grep -icE 'provisioning error|error validating|exception')
    [ "$E" -eq 0 ] && ok "ошибок алертинга за 10 минут: 0" || bad "ошибок алертинга за 10 минут: $E"
fi

# ---------- контейнеры ----------
head_ "3. Контейнеры мониторинга"
for c in monitoring-prometheus monitoring-grafana monitoring-blackbox monitoring-mailpit; do
    st=$(docker inspect -f '{{.State.Status}} restarts={{.RestartCount}}' "$c" 2>/dev/null)
    [ -n "$st" ] || { bad "контейнер $c не найден"; continue; }
    case "$st" in
        running*) ok "$c — $st" ;;
        *)        bad "$c — $st" ;;
    esac
done
info "чужие контейнеры на машине:"
docker ps --format '         {{.Names}}  {{.Status}}' 2>/dev/null | grep -v '^ *monitoring-'

# ---------- prometheus ----------
head_ "4. Prometheus"
T=$(curl -s -m 5 "$PROM/api/v1/targets?state=any")
if [ -z "$T" ]; then
    bad "Prometheus не отвечает на $PROM"
else
    ok "Prometheus отвечает"
    echo "$T" | jq_ "
for t in d['data']['activeTargets']:
    print('         %-18s %-52s %s %s' % (t['scrapePool'], t['scrapeUrl'], t['health'], t.get('lastError','')[:60]))"
    DOWN=$(echo "$T" | jq_ "print(sum(1 for t in d['data']['activeTargets'] if t['health']!='up'))")
    [ "${DOWN:-0}" -eq 0 ] && ok "все цели UP" || info "целей не UP: $DOWN (цель scheduler/metrics ожидаемо down)"
    V=$(curl -s -m 5 --data-urlencode 'query=probe_success' "$PROM/api/v1/query" \
        | jq_ "print(' '.join('%s=%s' % (r['metric'].get('instance','?'), r['value'][1]) for r in d['data']['result']) or 'нет данных')")
    [ -n "$V" ] && [ "$V" != "нет данных" ] && ok "probe_success: $V" || bad "probe_success: нет данных — blackbox не отработал"
fi

# ---------- grafana ----------
head_ "5. Grafana"
GP=$(grep -E '^GRAFANA_PASSWORD=' "$MON_DIR/.env" 2>/dev/null | cut -d= -f2-)
GU=admin
[ -n "$GP" ] && info ".env: GRAFANA_PASSWORD=$GP" || bad "в $MON_DIR/.env нет GRAFANA_PASSWORD"
if [ -n "$G_AUTH" ]; then
    [ "$G_AUTH" = "$GU:$GP" ] && ok "Auth в appsettings совпадает с .env" \
        || bad "Auth в appsettings ($G_AUTH) не совпадает с admin:$GP из .env"
fi
H=$(curl -s -m 5 "$GRAF/api/health" | jq_ "print(d.get('database','?'), d.get('version','?'))")
[ -n "$H" ] && ok "Grafana отвечает (database=$H)" || bad "Grafana не отвечает на $GRAF"
CODE=$(curl -o /dev/null -s -m 5 -w '%{http_code}' -u "$GU:$GP" "$GRAF/api/folders")
[ "$CODE" = "200" ] && ok "API пускает по admin:$GP" || bad "API вернул $CODE на admin:$GP"

if [ "$CODE" = "200" ]; then
    echo "  папки:"
    curl -s -u "$GU:$GP" "$GRAF/api/folders" | jq_ "
for f in d: print('         %-24s uid=%s' % (f['title'], f['uid']))"
    echo "  источники данных:"
    curl -s -u "$GU:$GP" "$GRAF/api/datasources" | jq_ "
for s in d: print('         %-16s uid=%-14s %s' % (s['name'], s['uid'], s['url']))"
    UIDS=$(curl -s -u "$GU:$GP" "$GRAF/api/datasources" | jq_ "print(' '.join(s['uid'] for s in d))")
    if [ -n "$A_UID" ]; then
        case " $UIDS " in
            *" $A_UID "*) ok "AlertingSettings.Uid=$A_UID есть среди источников" ;;
            *)            bad "AlertingSettings.Uid=$A_UID не найден среди источников: $UIDS" ;;
        esac
    fi
    echo "  точки контакта:"
    curl -s -u "$GU:$GP" "$GRAF/api/v1/provisioning/contact-points" | jq_ "
for c in d: print('         %-20s %-8s %s' % (c['name'], c['type'], c.get('settings',{}).get('addresses','')))"
    echo "  правила и их состояние:"
    curl -s -u "$GU:$GP" "$GRAF/api/prometheus/grafana/api/v1/rules" | jq_ "
gs = d.get('data', {}).get('groups', [])
if not gs: print('         правил нет')
for g in gs:
    for r in g['rules']:
        print('         %-28s %-9s %-7s в папке %s' % (r['name'], r.get('state','?'), r.get('health','?'), g.get('file','?')))"
    echo "  запросы в правилах:"
    curl -s -u "$GU:$GP" "$GRAF/api/ruler/grafana/api/v1/rules" | jq_ "
for folder, groups in d.items():
    for g in groups:
        for r in g.get('rules', []):
            ga = r.get('grafana_alert', {})
            for q in ga.get('data', []):
                e = q.get('model', {}).get('expr')
                if e: print('         %-24s %s' % (ga.get('title','?'), e))"
fi

# ---------- доступность изнутри контейнера ----------
head_ "6. Видимость адресов из контейнера Grafana"
probe_in_grafana() {
    docker exec monitoring-grafana wget -q -O /dev/null --timeout=5 "$1" 2>/dev/null && echo ok && return
    docker exec monitoring-grafana curl -s -o /dev/null -m 5 "$1" 2>/dev/null && echo ok
}
URLS=()
[ -n "$A_PROM" ] && URLS+=("$A_PROM/api/v1/status/buildinfo")
[ -n "$PORT" ]   && URLS+=("http://host.docker.internal:$PORT/healthz")
for url in "${URLS[@]}"; do
    [ "$(probe_in_grafana "$url")" = "ok" ] && ok "из контейнера доступен $url" || bad "из контейнера НЕ доступен $url"
done

# ---------- почта ----------
head_ "7. Почта"
SMTP=$(docker exec monitoring-grafana printenv GF_SMTP_HOST 2>/dev/null)
info "GF_SMTP_HOST=$SMTP"
FROM=$(docker exec monitoring-grafana printenv GF_SMTP_FROM_ADDRESS 2>/dev/null)
info "GF_SMTP_FROM_ADDRESS=$FROM"
case "$FROM" in
    *@*.*) ok "адрес отправителя с доменной точкой" ;;
    *)     bad "адрес отправителя '$FROM' без точки в домене — Grafana не стартует с таким" ;;
esac
M=$(curl -s -m 5 "$MAIL/api/v1/messages")
if [ -n "$M" ]; then
    echo "$M" | jq_ "
print('  [ ok ] писем в Mailpit: %s' % d.get('total', 0))
for m in d.get('messages', [])[:5]:
    print('         %s  %s' % (m.get('Created','')[:19], m.get('Subject','')))"
else
    bad "Mailpit не отвечает на $MAIL"
fi
E=$(docker logs monitoring-grafana 2>&1 | grep -icE 'smtp.*(error|failed)')
[ "${E:-0}" -eq 0 ] && ok "ошибок SMTP в логе Grafana нет" || bad "ошибок SMTP в логе Grafana: $E"

# ---------- итог ----------
head_ "ИТОГ"
if [ ${#PROBLEMS[@]} -eq 0 ]; then
    echo "  Расхождений не найдено."
else
    echo "  Найдено расхождений: ${#PROBLEMS[@]}"
    for p in "${PROBLEMS[@]}"; do echo "   - $p"; done
fi
echo
echo "  Напоминание: вендорские правила создаются только для задач,"
echo "  у которых уведомление включено в интерфейсе планировщика."
echo "  Если в разделе «правила» выше только ваши — проверьте настройку задачи."
