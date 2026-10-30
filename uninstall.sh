#!/bin/bash
# Остановка стека мониторинга: контейнеры, служба экспортёра, остаточные процессы.
# Конфигурации, appsettings планировщика и сам планировщик НЕ трогаются.
#
# Ключи:
#   --dry-run       показать, что будет сделано, ничего не делая
#   --with-data     удалить ещё и тома (дашборды, правила, история метрик)
#   --with-images   удалить ещё и образы наших четырёх контейнеров

set -u
cd "$(dirname "$0")" || exit 1

DRY=0; WITH_DATA=0; WITH_IMAGES=0
for a in "$@"; do
    case "$a" in
        --dry-run)     DRY=1 ;;
        --with-data)   WITH_DATA=1 ;;
        --with-images) WITH_IMAGES=1 ;;
        *) echo "неизвестный ключ: $a"; exit 1 ;;
    esac
done

run() {
    if [ "$DRY" = "1" ]; then echo "  [would] $*"; else echo "  [run]   $*"; "$@"; fi
}

EXPORTER_PORT=9101
[ -f stack.env ] && EXPORTER_PORT=$(grep -E '^EXPORTER_PORT=' stack.env | cut -d= -f2 | tr -d '"' || echo 9101)

echo "=== 1. Что сейчас работает"
docker compose ps 2>/dev/null | tail -n +2 | sed 's/^/  /' || echo "  docker compose не отвечает"
systemctl is-active task-exporter >/dev/null 2>&1 \
    && echo "  task-exporter: active" || echo "  task-exporter: не запущена"

echo
echo "=== 2. Служба экспортёра"
if systemctl list-unit-files 2>/dev/null | grep -q '^task-exporter.service'; then
    run systemctl stop task-exporter
    run systemctl disable task-exporter
    run rm -f /etc/systemd/system/task-exporter.service
    run systemctl daemon-reload
else
    echo "  юнит task-exporter не установлен"
fi

echo
echo "=== 3. Остаточные процессы экспортёра"
FOUND=0
for pid in $(pgrep -f 'task_exporter\.py' 2>/dev/null); do
    [ "$pid" = "$$" ] && continue
    [ "$pid" = "$PPID" ] && continue
    exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null)
    case "$exe" in
        *python*) ;;
        *) continue ;;
    esac
    cmd=$(tr '\0\n' '  ' < "/proc/$pid/cmdline" 2>/dev/null | cut -c1-90)
    echo "  найден процесс $pid: $cmd"
    run kill "$pid"
    FOUND=1
done
[ "$FOUND" = "0" ] && echo "  посторонних процессов task_exporter.py нет"

echo
echo "=== 4. Контейнеры стека"
if [ "$WITH_DATA" = "1" ]; then
    echo "  ВНИМАНИЕ: с ключом --with-data будут удалены тома с дашбордами, правилами и историей"
    if [ "$DRY" = "0" ]; then
        printf "  напишите DELETE для подтверждения: "
        read -r answer
        [ "$answer" = "DELETE" ] || { echo "  отменено, тома сохранены"; WITH_DATA=0; }
    fi
fi
if [ "$WITH_DATA" = "1" ]; then
    run docker compose down -v
else
    run docker compose down
fi

echo
echo "=== 4б. Контейнеры, оставшиеся от неполной установки"
LEFT=0
for c in monitoring-prometheus monitoring-grafana monitoring-blackbox monitoring-mailpit; do
    if docker inspect "$c" >/dev/null 2>&1; then
        echo "  найден $c (compose его не убрал)"
        run docker rm -f "$c"
        LEFT=1
    fi
done
[ "$LEFT" = "0" ] && echo "  остатков нет"

echo
echo "=== 5. Образы"
if [ "$WITH_IMAGES" = "1" ]; then
    echo "  проверяю, можно ли будет скачать образы заново"
    if timeout 10 curl -s -o /dev/null "https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/alpine:pull"; then
        echo "  [ ok ] реестр отвечает"
    else
        echo "  [ !! ] реестр Docker Hub недоступен с этой машины."
        echo "         Удалив образы, вы не сможете поднять стек обратно,"
        echo "         пока не перенесёте их файлом (docker save / docker load)."
        if [ "$DRY" = "0" ]; then
            printf "  напишите DELETE для подтверждения удаления образов: "
            read -r answer
            [ "$answer" = "DELETE" ] || { echo "  отменено, образы сохранены"; WITH_IMAGES=0; }
        fi
    fi
fi
if [ "$WITH_IMAGES" = "1" ]; then
    for img in prom/prometheus:latest grafana/grafana:latest prom/blackbox-exporter:latest axllent/mailpit:latest; do
        run docker rmi "$img"
    done
    echo "  образы wsks и pgsqlks не затронуты"
else
    echo "  образы оставлены (ключ --with-images их удалит)"
fi

[ "$DRY" = "1" ] && { echo; echo "сухой прогон: ничего не изменено"; exit 0; }

echo
echo "=== 6. Проверка"
echo "  остались контейнеры:"
docker ps --format '    {{.Names}}  {{.Status}}' 2>/dev/null
echo "  порты стека:"
for p in 3000 9090 8025 "$EXPORTER_PORT"; do
    if ss -ltn 2>/dev/null | grep -qE ":$p\b"; then echo "    $p всё ещё занят"; else echo "    $p свободен"; fi
done
echo "  планировщики (не трогали):"
systemctl list-units --type=service --no-pager --plain 2>/dev/null | grep -iE 'schks|taskschedul' | sed 's/^/    /' || echo "    юнитов не найдено"

echo
echo "Уведомления остановлены. Конфигурации и appsettings планировщика не изменены."
echo "Вернуть всё обратно: bash install.sh"
