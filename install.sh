#!/bin/bash
# Установка стека мониторинга планировщиков по параметрам из stack.env.
# Ставится только на чистую машину: если элементы стека уже есть, скрипт
# отказывается работать и требует сначала выполнить uninstall.sh.
# Ключи: --dry-run — только сгенерировать файлы и показать, ничего не применяя.

set -u
cd "$(dirname "$0")" || exit 1
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

[ -f stack.env ] || { echo "нет stack.env — скопируйте stack.env.example и заполните"; exit 1; }
# shellcheck disable=SC1091
. ./stack.env

: "${HOST_IP:?не задан HOST_IP}"
: "${GRAFANA_PASSWORD:?не задан GRAFANA_PASSWORD}"
GRAFANA_PORT="${GRAFANA_PORT:-3000}"
PROM_PORT="${PROM_PORT:-9090}"
MAILPIT_PORT="${MAILPIT_PORT:-8025}"
EXPORTER_PORT="${EXPORTER_PORT:-9101}"
SCHEDULER_ROOT="${SCHEDULER_ROOT:-/opt/schks-6.0.9}"
SCHEDULER_PORTS="${SCHEDULER_PORTS:-}"
REMOTE_EXPORTERS="${REMOTE_EXPORTERS:-}"
REMOTE_HEALTH="${REMOTE_HEALTH:-}"
VENDOR_TARGETS="${VENDOR_TARGETS:-}"
case "$SMTP_FROM" in *@*.*) : ;; *) echo "SMTP_FROM='$SMTP_FROM' без точки в домене — Grafana не стартует"; exit 1;; esac

echo "=== 1. Параметры"
echo "  машина:        $HOST_IP"
echo "  порты стека:   grafana $GRAFANA_PORT, prometheus $PROM_PORT, mailpit $MAILPIT_PORT, экспортёр $EXPORTER_PORT"
echo "  планировщики:  ${SCHEDULER_PORTS:-нет на этой машине} (в $SCHEDULER_ROOT)"
echo "  удалённые:     ${REMOTE_EXPORTERS:-нет}"

echo
echo "=== 2. Проверка, что стек ещё не установлен"
EXISTING=()
for c in monitoring-prometheus monitoring-grafana monitoring-blackbox monitoring-mailpit; do
    docker inspect "$c" >/dev/null 2>&1 && EXISTING+=("контейнер $c")
done
PROJ=$(docker ps -aq --filter "label=com.docker.compose.project=monitoring" 2>/dev/null | wc -l)
[ "${PROJ:-0}" -gt 0 ] && EXISTING+=("контейнеры проекта monitoring: $PROJ шт.")
[ -f /etc/systemd/system/task-exporter.service ] && EXISTING+=("юнит /etc/systemd/system/task-exporter.service")
systemctl is-active task-exporter >/dev/null 2>&1 && EXISTING+=("запущенная служба task-exporter")

if [ ${#EXISTING[@]} -gt 0 ]; then
    echo "  [ !! ] элементы стека уже существуют:"
    for e in "${EXISTING[@]}"; do echo "         - $e"; done
    echo
    echo "  Повторная установка поверх работающей не выполняется."
    echo "  Снимите текущую установку и повторите:"
    echo
    echo "      bash uninstall.sh --dry-run"
    echo "      bash uninstall.sh"
    echo "      bash install.sh"
    echo
    echo "  Тома с дашбордами, правилами и историей при этом сохраняются,"
    echo "  установка вернёт их в прежнем виде."
    if [ "$DRY" = "1" ]; then
        echo
        echo "  (сухой прогон: продолжаю, ничего не меняя)"
    else
        exit 1
    fi
else
    echo "  [ ok ] следов прежней установки нет"
fi

echo
echo "=== 3. Проверка занятости портов"
for p in "$GRAFANA_PORT" "$PROM_PORT" "$MAILPIT_PORT" "$EXPORTER_PORT"; do
    busy=$(ss -ltnp 2>/dev/null | grep -E ":$p\b")
    if [ -n "$busy" ]; then
        echo "  [ !! ] порт $p занят чужим процессом:"
        echo "         $busy"
        BUSY_PORTS=1
    else
        echo "  [ ok ] порт $p свободен"
    fi
done
if [ "${BUSY_PORTS:-0}" = "1" ]; then
    echo
    echo "  Освободите порт или задайте другой в stack.env, затем повторите."
    [ "$DRY" = "1" ] || exit 1
fi

echo
echo "=== 4. Генерация prometheus.yml"
EXPORTERS="$HOST_IP:$EXPORTER_PORT $REMOTE_EXPORTERS"
HEALTH=""
for port in $SCHEDULER_PORTS; do HEALTH="$HEALTH http://$HOST_IP:$port/healthz"; done
HEALTH="$HEALTH $REMOTE_HEALTH"

{
  echo "global:"
  echo "  scrape_interval: 15s"
  echo "  scrape_timeout: 10s"
  echo
  echo "scrape_configs:"
  echo "  - job_name: prometheus"
  echo "    static_configs:"
  echo "      - targets: [\"localhost:9090\"]"
  echo
  echo "  - job_name: scheduler_tasks"
  echo "    metrics_path: /metrics"
  echo "    static_configs:"
  echo "      - targets:"
  for t in $EXPORTERS; do [ -n "$t" ] && echo "          - \"$t\""; done
  if [ -n "$(echo "$HEALTH" | tr -d ' ')" ]; then
    echo
    echo "  - job_name: scheduler_health"
    echo "    metrics_path: /probe"
    echo "    params:"
    echo "      module: [http_2xx]"
    echo "    static_configs:"
    echo "      - targets:"
    for t in $HEALTH; do [ -n "$t" ] && echo "          - \"$t\""; done
    echo "    relabel_configs:"
    echo "      - source_labels: [__address__]"
    echo "        target_label: __param_target"
    echo "      - source_labels: [__param_target]"
    echo "        target_label: instance"
    echo "      - target_label: __address__"
    echo "        replacement: blackbox:9115"
  fi
  if [ -n "$VENDOR_TARGETS" ]; then
    echo
    echo "  - job_name: scheduler_vendor"
    echo "    metrics_path: /metrics"
    echo "    static_configs:"
    echo "      - targets:"
    for t in $VENDOR_TARGETS; do echo "          - \"$t\""; done
  fi
} > prometheus.yml.new

if [ "$DRY" = "1" ]; then
    echo "--- prometheus.yml (не применён)"; cat prometheus.yml.new
else
    mv prometheus.yml.new prometheus.yml; echo "  записан prometheus.yml"
fi

echo
echo "=== 5. Генерация .env для compose"
{
  echo "GRAFANA_PASSWORD=$GRAFANA_PASSWORD"
  echo "SMTP_HOST=$SMTP_HOST"
  echo "SMTP_USER=${SMTP_USER:-}"
  echo "SMTP_PASSWORD=${SMTP_PASSWORD:-}"
  echo "SMTP_FROM=$SMTP_FROM"
  echo "GRAFANA_PORT=$GRAFANA_PORT"
  echo "PROM_PORT=$PROM_PORT"
  echo "MAILPIT_PORT=$MAILPIT_PORT"
} > .env.new
if [ "$DRY" = "1" ]; then
    echo "--- .env (не применён)"; cat .env.new
else
    mv .env.new .env; echo "  записан .env"
fi

echo
echo "=== 6. Юнит экспортёра"
if [ -z "$SCHEDULER_PORTS" ]; then
    echo "  планировщиков на этой машине нет, экспортёр не нужен"
else
    DBS=""
    RWPATHS=""
    for port in $SCHEDULER_PORTS; do
        db=$(ls -d "$SCHEDULER_ROOT"/*"$port"/taskscheduler/eventlog.db3 2>/dev/null | head -1)
        if [ -n "$db" ]; then
            DBS="$DBS --db $port=$db"
            RWPATHS="$RWPATHS $(dirname "$db")"
            echo "  [ ok ] $port → $db"
        else
            echo "  [ !! ] журнал для порта $port не найден в $SCHEDULER_ROOT"
        fi
    done
    {
      echo "[Unit]"
      echo "Description=Экспортёр метрик планировщиков Keysystems"
      echo "After=network.target"
      echo
      echo "[Service]"
      echo "Type=simple"
      echo "ExecStart=/usr/bin/python3 $(pwd)/task_exporter.py$DBS --port $EXPORTER_PORT"
      echo "Restart=always"
      echo "RestartSec=5"
      echo "NoNewPrivileges=yes"
      echo "PrivateTmp=yes"
      echo "ProtectSystem=full"
      echo "ProtectHome=yes"
      for d in $RWPATHS; do echo "ReadWritePaths=$d"; done
      echo
      echo "[Install]"
      echo "WantedBy=multi-user.target"
    } > task-exporter.service
    if [ "$DRY" = "1" ]; then
        echo "--- task-exporter.service (не применён)"; cat task-exporter.service
    else
        cp task-exporter.service /etc/systemd/system/task-exporter.service
        systemctl daemon-reload
        systemctl enable --now task-exporter
        sleep 2
        systemctl is-active task-exporter >/dev/null && echo "  экспортёр запущен" || {
            echo "  экспортёр НЕ запустился:"; journalctl -u task-exporter -n 10 --no-pager; }
    fi
fi

[ "$DRY" = "1" ] && { echo; echo "сухой прогон завершён, ничего не применено"; exit 0; }

echo
echo "=== 7. Образы"
IMAGES="prom/prometheus:latest grafana/grafana:latest prom/blackbox-exporter:latest axllent/mailpit:latest"
MISSING=""
for img in $IMAGES; do
    if docker image inspect "$img" >/dev/null 2>&1; then
        echo "  [ ok ] $img есть локально"
    else
        echo "  [ !! ] $img отсутствует"
        MISSING="$MISSING $img"
    fi
done

if [ -n "$MISSING" ]; then
    echo "  пробую скачать (до 60 секунд)"
    if ! timeout 60 docker compose pull 2>&1 | sed 's/^/         /'; then
        echo
        echo "  Образы скачать не удалось — реестр недоступен."
        echo "  Установка остановлена, стек не поднят; служба экспортёра уже работает."
        echo
        echo "  Доступ к реестру — вопрос сетевой настройки машины."
        echo "  Если его не будет, перенесите образы файлом:"
        echo "      bash sh/save_images.sh save monitoring-images.tar   # где доступ есть"
        echo "      bash sh/save_images.sh load monitoring-images.tar   # здесь"
        echo
        echo "  Когда образы появятся: bash uninstall.sh && bash install.sh"
        exit 1
    fi
fi

echo
echo "=== 8. Контейнеры"
if ! docker compose up -d; then
    echo "  контейнеры не поднялись, смотрите вывод выше"
    exit 1
fi
sleep 5
docker compose ps

echo
echo "=== 9. Проверка"
curl -s -o /dev/null -w "  экспортёр:  %{http_code}\n" "http://localhost:$EXPORTER_PORT/metrics"
curl -s -o /dev/null -w "  prometheus: %{http_code}\n" "http://localhost:$PROM_PORT/-/ready"
curl -s -o /dev/null -w "  grafana:    %{http_code}\n" "http://localhost:$GRAFANA_PORT/api/health"
curl -s -o /dev/null -w "  mailpit:    %{http_code}\n" "http://localhost:$MAILPIT_PORT/"
echo "  цели prometheus:"
curl -s "http://localhost:$PROM_PORT/api/v1/targets?state=any" | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: print('    не отвечает'); raise SystemExit
for t in d['data']['activeTargets']:
    print('    %-18s %-48s %s' % (t['scrapePool'], t['scrapeUrl'][:48], t['health']))" 2>/dev/null

echo
echo "=== 10. Папка, точка контакта и правила в Grafana"
if [ "${GRAFANA_AUTOSETUP:-1}" = "1" ]; then
    bash sh/setup_grafana.sh "$GRAFANA_PASSWORD" "${ALERT_EMAIL:-dezhurny@firma.ru}" \
         "${ALERT_FOLDER:-Scheduler}" "${CONTACT_POINT:-dezhurnye}"
else
    echo "  пропущено: в stack.env задано GRAFANA_AUTOSETUP=0"
    echo "  вручную: bash sh/setup_grafana.sh"
fi
