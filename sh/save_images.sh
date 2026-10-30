#!/bin/bash
# Сохранение образов стека в файл и загрузка обратно.
# Нужен, когда у машины нет доступа к реестру Docker.
#
#   На машине С интернетом:   ./sh/save_images.sh save [файл]
#   На машине БЕЗ интернета:  ./sh/save_images.sh load [файл]

set -u
MODE="${1:-}"
FILE="${2:-monitoring-images.tar}"
IMAGES="prom/prometheus:latest grafana/grafana:latest prom/blackbox-exporter:latest axllent/mailpit:latest"

case "$MODE" in
    save)
        echo "скачиваю образы"
        for img in $IMAGES; do docker pull "$img" || exit 1; done
        echo "сохраняю в $FILE"
        docker save $IMAGES -o "$FILE" || exit 1
        ls -lh "$FILE"
        echo "перенесите файл на целевую машину и выполните: ./sh/save_images.sh load $FILE"
        ;;
    load)
        [ -f "$FILE" ] || { echo "нет файла $FILE"; exit 1; }
        docker load -i "$FILE" || exit 1
        echo
        echo "что получилось:"
        for img in $IMAGES; do
            docker image inspect "$img" >/dev/null 2>&1 && echo "  [ ok ] $img" || echo "  [ !! ] $img отсутствует"
        done
        echo
        echo "дальше: bash install.sh"
        ;;
    *)
        echo "использование: $0 save|load [файл]"
        exit 1
        ;;
esac
