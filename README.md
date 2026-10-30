## 1. При наличии выхода в интернет 

Нужен каталог файлов monitiring с собранными образами

## 1.1 Docker-compose именно v2, для разворачивания контейнеров из образов архива:
```bash
root@ivanov-kd:/opt/schks-6.0.9/schks_42001# apt install docker-compose-v2
```

## 1.2 Проверка конфига compose
```bash
docker compose config >/dev/null && echo "файл корректен"
```
## 1.3 Получение образов при наличии интернета
```bash
docker compose pull
```

# 1. При отсутствии выхода в интернет

## 1.1 Получение образов на машине с интернетом и Docker:
```bash
docker pull prom/prometheus:latest
docker pull grafana/grafana:latest
docker pull prom/blackbox-exporter:latest
docker pull axllent/mailpit:latest
docker save prom/prometheus grafana/grafana prom/blackbox-exporter axllent/mailpit \
     -o monitoring-images.tar
```

## 1.2 Файл ~700 МБ, перенести на сервер

## 1.3 Распаковать образы
```bash
docker load -i monitoring-images.tar
docker images | grep -E 'prometheus|grafana|blackbox|mailpit'
```

# 2. Запуск контейнеров в сети monitoring

Ожидается статус up на все контейнеры
```bash
cd /opt/monitoring
docker compose up -d
docker compose ps
```

## Если с какими-то контейнерами есть ошибки - чекнуть лог:
```bash
docker compose logs --tail=50 <имя контейнера>
```

## Проверка соседствующих контейнеров КС
```bash
docker ps --format '{{.Names}}\t{{.Status}}'
```

# 3. Проверка состояния служб
## 3.1  Сбор данных об ошибках уже запущен по адресу
http://<HOST_IP>:9090/targets

```bash
# HOST_IP=
hostname -I
```
Scheduler в состоянии DOWN - это нормально

## 3.2 Графана запущена по адресу
http://<HOST_IP>:3000

# 4. Сервис поддержания скрипта чтения eventlog.db3
```bash
cp /opt/monitoring/task-exporter.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now task-exporter
curl -s http://localhost:9101/metrics | head -20
```