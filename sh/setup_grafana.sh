#!/bin/bash
# Подготовка Grafana: папка, точка контакта и правила уведомлений.
# Каждый шаг сначала проверяет, нет ли уже такого объекта, и пропускает его.
# Вызывается из install.sh, но работает и отдельно.
#
# Запуск: ./sh/setup_grafana.sh [пароль] [адрес получателя] [имя папки] [имя точки контакта]

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
cd "$ROOT" || exit 1

[ -f stack.env ] && . ./stack.env

GRAF="${GRAF:-http://localhost:${GRAFANA_PORT:-3000}}"
USER="${USER_GRAF:-admin}"
PASS="${1:-${GRAFANA_PASSWORD:-}}"
EMAIL="${2:-${ALERT_EMAIL:-dezhurny@firma.ru}}"
FOLDER_NAME="${3:-${ALERT_FOLDER:-Scheduler}}"
RECEIVER="${4:-${CONTACT_POINT:-dezhurnye}}"

[ -n "$PASS" ] || { echo "не задан пароль Grafana"; exit 1; }

echo "=== Ожидание Grafana"
for i in $(seq 1 30); do
    code=$(curl -s -o /dev/null -m 3 -w '%{http_code}' "$GRAF/api/health")
    [ "$code" = "200" ] && { echo "  Grafana отвечает"; break; }
    sleep 2
    [ "$i" = "30" ] && { echo "  Grafana не поднялась за 60 секунд"; exit 1; }
done

echo
echo "=== Папка «$FOLDER_NAME»"
UID_FOLDER=$(curl -s -u "$USER:$PASS" "$GRAF/api/folders" | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: d=[]
print(next((f['uid'] for f in d if f.get('title')=='$FOLDER_NAME'), ''))" 2>/dev/null)

if [ -n "$UID_FOLDER" ]; then
    echo "  уже есть, uid=$UID_FOLDER"
else
    UID_FOLDER=$(curl -s -u "$USER:$PASS" -X POST "$GRAF/api/folders" \
        -H 'Content-Type: application/json' \
        -d "{\"title\": \"$FOLDER_NAME\"}" \
      | python3 -c "import json,sys; print(json.load(sys.stdin).get('uid',''))" 2>/dev/null)
    [ -n "$UID_FOLDER" ] && echo "  создана, uid=$UID_FOLDER" || { echo "  не удалось создать папку"; exit 1; }
fi

echo
echo "=== Точка контакта «$RECEIVER» → $EMAIL"
HAS=$(curl -s -u "$USER:$PASS" "$GRAF/api/v1/provisioning/contact-points" | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: d=[]
print(sum(1 for c in d if c.get('name')=='$RECEIVER'))" 2>/dev/null)

if [ "${HAS:-0}" != "0" ]; then
    echo "  уже есть, пропускаю"
else
    CODE=$(curl -s -o /tmp/cp_resp.json -w '%{http_code}' -u "$USER:$PASS" \
        -X POST "$GRAF/api/v1/provisioning/contact-points" \
        -H 'Content-Type: application/json' -H 'X-Disable-Provenance: true' \
        -d "{\"name\": \"$RECEIVER\", \"type\": \"email\", \"settings\": {\"addresses\": \"$EMAIL\"}}")
    case "$CODE" in
        20*) echo "  создана" ;;
        *)   echo "  ошибка HTTP $CODE:"; cat /tmp/cp_resp.json; echo; exit 1 ;;
    esac
fi

echo
echo "=== Правила"
bash "$HERE/create_rule.sh" "$PASS" "$UID_FOLDER" "$RECEIVER"
bash "$HERE/create_rule_scheduler_down.sh" "$PASS" "$UID_FOLDER" "$RECEIVER"
bash "$HERE/create_rule_exporter_down.sh" "$PASS" "$UID_FOLDER" "$RECEIVER"
python3 "$HERE/remove_rule.py" "Новое падение задачи планировщика" "$PASS"

echo
echo "=== Порог шквала"
python3 "$HERE/set_burst_threshold.py" "${BURST_THRESHOLD:-5}" "$PASS" "$RECEIVER" "${BURST_WINDOW:-10m}"

echo
echo "=== Группировка уведомлений"
python3 "$HERE/set_group_by.py" "$PASS" "$RECEIVER"

echo
echo "=== Оформление писем"
python3 "$HERE/set_email_template.py" "$PASS" "$RECEIVER"

echo
echo "=== Что получилось"
curl -s -u "$USER:$PASS" "$GRAF/api/prometheus/grafana/api/v1/rules" | python3 -c "
import json,sys
try: gs=json.load(sys.stdin).get('data',{}).get('groups',[])
except Exception: gs=[]
if not gs: print('  правил нет')
for g in gs:
    for r in g['rules']:
        print('  %-40s %-9s папка %s' % (r['name'][:40], r.get('state','?'), g.get('file','?')))" 2>/dev/null
echo
echo "Проверить письма: http://${HOST_IP:-localhost}:${MAILPIT_PORT:-8025}"
