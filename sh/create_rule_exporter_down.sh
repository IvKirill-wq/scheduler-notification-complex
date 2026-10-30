#!/bin/bash
# Правило «мониторинг задач ослеп»: экспортёр не отдаёт метрики либо
# отдаёт, но не может прочитать журнал планировщика.
# Запуск: ./sh/create_rule_exporter_down.sh [пароль] [uid папки] [точка контакта]

GRAF="${GRAF:-http://localhost:3000}"
USER="${USER_GRAF:-admin}"
PASS="${1:-12345678}"
FOLDER="${2:-}"
RECEIVER="${3:-mailpit}"
TITLE="Мониторинг задач ослеп"

if [ -z "$FOLDER" ]; then
    FOLDER=$(curl -s -u "$USER:$PASS" "$GRAF/api/folders" \
        | python3 -c "import json,sys; d=json.load(sys.stdin); print(d[0]['uid'] if d else '')")
    [ -n "$FOLDER" ] || { echo "папок нет"; exit 1; }
fi

EXISTS=$(curl -s -u "$USER:$PASS" "$GRAF/api/v1/provisioning/alert-rules" \
  | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: d=[]
print(sum(1 for r in d if r.get('title')=='Мониторинг задач ослеп'))" 2>/dev/null)
if [ "${EXISTS:-0}" != "0" ]; then
    echo "правило «$TITLE» уже существует, пропускаю"
    exit 0
fi

echo "--- что отдаёт запрос сейчас"
curl -s --data-urlencode 'query=scheduler_exporter_up or up{job="scheduler_tasks"}' \
     "http://localhost:9090/api/v1/query" \
  | python3 -c "
import json,sys
d=json.load(sys.stdin)['data']['result']
if not d: print('  данных нет — цель scheduler_tasks не настроена'); sys.exit(1)
for r in d:
    m=r['metric']
    print('  %-28s %s' % (m.get('scheduler') or m.get('instance','?'), r['value'][1]))
" || exit 1

cat > /tmp/alert_rule3.json <<JSON
{
  "title": "$TITLE",
  "ruleGroup": "1m_group",
  "folderUID": "$FOLDER",
  "condition": "C",
  "for": "2m",
  "noDataState": "Alerting",
  "execErrState": "Error",
  "isPaused": false,
  "annotations": {
    "summary": "Мониторинг не получает метрики задач",
    "description": "Экспортёр {{ \$labels.instance }} не отдаёт метрики или не может прочитать журнал планировщика. Пока это так, падения задач остаются незамеченными."
  },
  "labels": {},
  "notification_settings": {
    "receiver": "$RECEIVER",
    "group_by": [ "alertname", "grafana_folder", "instance" ]
  },
  "data": [
    {
      "refId": "A",
      "relativeTimeRange": { "from": 600, "to": 0 },
      "datasourceUid": "prometheus",
      "model": {
        "refId": "A",
        "editorMode": "code",
        "expr": "scheduler_exporter_up or up{job=\"scheduler_tasks\"}",
        "instant": true,
        "range": false,
        "intervalMs": 1000,
        "maxDataPoints": 43200
      }
    },
    {
      "refId": "C",
      "relativeTimeRange": { "from": 0, "to": 0 },
      "datasourceUid": "__expr__",
      "model": {
        "refId": "C",
        "type": "threshold",
        "expression": "A",
        "datasource": { "type": "__expr__", "uid": "__expr__" },
        "conditions": [
          {
            "evaluator": { "type": "lt", "params": [1] },
            "operator": { "type": "and" },
            "query": { "params": ["C"] },
            "reducer": { "type": "last", "params": [] },
            "type": "query"
          }
        ],
        "intervalMs": 1000,
        "maxDataPoints": 43200
      }
    }
  ]
}
JSON

CODE=$(curl -s -o /tmp/alert_rule3_resp.json -w '%{http_code}' \
  -X POST "$GRAF/api/v1/provisioning/alert-rules" \
  -u "$USER:$PASS" -H 'Content-Type: application/json' -H 'X-Disable-Provenance: true' \
  --data-binary @/tmp/alert_rule3.json)

case "$CODE" in
    20*) echo "  правило создано (HTTP $CODE)";;
    *)   echo "  ОШИБКА HTTP $CODE:"; cat /tmp/alert_rule3_resp.json; echo; exit 1;;
esac
