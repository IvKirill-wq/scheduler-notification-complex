#!/bin/bash
# Создаёт в Grafana правило «задача планировщика завершилась ошибкой».
# Одно правило на ВСЕ задачи: на каждую задачу Grafana заведёт свой алерт.
# Запуск: ./create_rule.sh [пароль] [uid папки] [точка контакта]

GRAF="${GRAF:-http://localhost:3000}"
USER="${USER_GRAF:-admin}"
PASS="${1:-12345678}"
FOLDER="${2:-}"
RECEIVER="${3:-mailpit}"

if [ -z "$FOLDER" ]; then
    FOLDER=$(curl -s -u "$USER:$PASS" "$GRAF/api/folders" \
        | python3 -c "import json,sys; d=json.load(sys.stdin); print(d[0]['uid'] if d else '')")
    [ -n "$FOLDER" ] || { echo "папок в Grafana нет, создайте любую и передайте её uid"; exit 1; }
fi
echo "папка: $FOLDER, точка контакта: $RECEIVER"

TITLE="Задача планировщика завершилась ошибкой"
EXISTS=$(curl -s -u "$USER:$PASS" "$GRAF/api/v1/provisioning/alert-rules" \
  | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: d=[]
print(sum(1 for r in d if r.get('title')=='Задача планировщика завершилась ошибкой'))" 2>/dev/null)
if [ "${EXISTS:-0}" != "0" ]; then
    echo "правило «$TITLE» уже существует, пропускаю"
    exit 0
fi

echo "--- есть ли данные для правила"
curl -s --data-urlencode 'query=scheduler_task_last_result' \
     "http://localhost:9090/api/v1/query" \
  | python3 -c "
import json,sys
d=json.load(sys.stdin)['data']['result']
if not d:
    print('  данных пока нет — правило всё равно создаю, сработает, когда метрики появятся')
for r in d:
    print('  %-20s = %s' % (r['metric'].get('task','?'), r['value'][1]))
"

cat > /tmp/alert_rule.json <<JSON
{
  "title": "Задача планировщика завершилась ошибкой",
  "ruleGroup": "1m_group",
  "folderUID": "$FOLDER",
  "condition": "C",
  "for": "1m",
  "noDataState": "OK",
  "execErrState": "Error",
  "isPaused": false,
  "annotations": {
    "summary": "Задача {{ \$labels.task }} завершилась ошибкой",
    "description": "Последний запуск задачи {{ \$labels.task }} закончился ошибкой. Текст — в журнале планировщика."
  },
  "labels": {},
  "notification_settings": {
    "receiver": "$RECEIVER",
    "group_by": [ "alertname", "grafana_folder", "scheduler", "task" ]
  },
  "data": [
    {
      "refId": "A",
      "relativeTimeRange": { "from": 600, "to": 0 },
      "datasourceUid": "prometheus",
      "model": {
        "refId": "A",
        "editorMode": "code",
        "expr": "scheduler_task_last_result",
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
            "evaluator": { "type": "gt", "params": [1] },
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

echo "--- создаю правило"
CODE=$(curl -s -o /tmp/alert_rule_resp.json -w '%{http_code}' \
  -X POST "$GRAF/api/v1/provisioning/alert-rules" \
  -u "$USER:$PASS" \
  -H 'Content-Type: application/json' \
  -H 'X-Disable-Provenance: true' \
  --data-binary @/tmp/alert_rule.json)

if [ "$CODE" = "201" ] || [ "$CODE" = "202" ] || [ "$CODE" = "200" ]; then
    echo "  правило создано (HTTP $CODE)"
    python3 -c "
import json
d=json.load(open('/tmp/alert_rule_resp.json'))
print('  uid:', d.get('uid'), '| папка:', d.get('folderUID'), '| группа:', d.get('ruleGroup'))"
else
    echo "  ОШИБКА HTTP $CODE:"
    cat /tmp/alert_rule_resp.json; echo
    exit 1
fi

echo "--- состояние правил через минуту смотреть так:"
echo "curl -s -u $USER:$PASS $GRAF/api/prometheus/grafana/api/v1/rules | python3 -m json.tool | grep -E '\"name\"|\"state\"'"
