#!/usr/bin/env python3
"""Короткие письма вместо стандартного полотна Grafana.

Создаёт шаблон уведомлений и прописывает его точке контакта. После этого
письмо выглядит так:

    ❌ Firing. Задача alert завершилась с ошибкой: 42703: column ... not exist
    ✅ Resolved. Задача alert выполнилась после предыдущих ошибок.

Запуск:
    python3 sh/set_email_template.py [пароль] [точка контакта]
    python3 sh/set_email_template.py --reset [пароль] [точка контакта]

Ключ --reset возвращает стандартное оформление Grafana.
"""
import base64
import json
import os
import sys
import urllib.error
import urllib.request

NAME = "scheduler"

TEMPLATE = """{{ define "scheduler.subject" }}{{ if .Alerts.Firing }}❌ Ошибка: {{ with .GroupLabels.scheduler }}{{ . }} - {{ end }}{{ range $i, $a := .Alerts.Firing }}{{ if $i }}, {{ end }}{{ if $a.Labels.task }}{{ $a.Labels.task }}{{ else }}{{ $a.Labels.alertname }}{{ end }}{{ end }}{{ else }}✅ Восстановлено: {{ with .GroupLabels.scheduler }}{{ . }} - {{ end }}{{ range $i, $a := .Alerts.Resolved }}{{ if $i }}, {{ end }}{{ if $a.Labels.task }}{{ $a.Labels.task }}{{ else }}{{ $a.Labels.alertname }}{{ end }}{{ end }}{{ end }}{{ end }}

{{ define "scheduler.message" }}{{ range .Alerts.Firing }}❌ Firing. {{ if .Labels.task }}Задача {{ .Labels.task }} завершилась с ошибкой: {{ if .Labels.text }}{{ .Labels.text }}{{ else }}текст ошибки недоступен{{ end }}{{ else }}{{ .Annotations.summary }}{{ end }}
{{ end }}{{ range .Alerts.Resolved }}✅ Resolved. {{ if .Labels.task }}Задача {{ .Labels.task }} выполнилась после предыдущих ошибок.{{ else }}{{ .Annotations.summary }} — восстановлено.{{ end }}
{{ end }}{{ end }}
"""


def env(name, default=""):
    return os.environ.get(name, default)


def api(path, user, password, method="GET", payload=None):
    url = env("GRAF", "http://localhost:" + env("GRAFANA_PORT", "3000")) + path
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", "Basic " + base64.b64encode(
        f"{user}:{password}".encode()).decode())
    req.add_header("Content-Type", "application/json")
    req.add_header("X-Disable-Provenance", "true")
    with urllib.request.urlopen(req, timeout=15) as resp:
        body = resp.read()
        return json.loads(body) if body else None


def main():
    args = sys.argv[1:]
    reset = "--reset" in args
    args = [a for a in args if a != "--reset"]
    password = args[0] if args else env("GRAFANA_PASSWORD")
    receiver = args[1] if len(args) > 1 else env("CONTACT_POINT", "dezhurnye")
    user = env("USER_GRAF", "admin")

    if not password:
        print("не задан пароль Grafana")
        return 1

    if not reset:
        try:
            api(f"/api/v1/provisioning/templates/{NAME}", user, password,
                method="PUT", payload={"name": NAME, "template": TEMPLATE})
            print(f"  шаблон «{NAME}» записан")
        except urllib.error.HTTPError as exc:
            print(f"  шаблон не записан, ошибка {exc.code}: {exc.read().decode()[:300]}")
            return 1

    try:
        points = api("/api/v1/provisioning/contact-points", user, password) or []
    except urllib.error.URLError as exc:
        print(f"  Grafana недоступна: {exc}")
        return 1

    found = 0
    for point in points:
        if point.get("name") != receiver:
            continue
        found += 1
        settings = point.setdefault("settings", {})
        if reset:
            settings.pop("subject", None)
            settings.pop("message", None)
        else:
            settings["subject"] = '{{ template "scheduler.subject" . }}'
            settings["message"] = '{{ template "scheduler.message" . }}'
        try:
            api(f"/api/v1/provisioning/contact-points/{point['uid']}", user, password,
                method="PUT", payload=point)
            print("  точка контакта «%s» — %s" % (
                receiver, "стандартное оформление" if reset else "короткие письма"))
        except urllib.error.HTTPError as exc:
            print(f"  точка контакта не обновлена, ошибка {exc.code}: {exc.read().decode()[:300]}")
            return 1

    if not found:
        print(f"  точка контакта «{receiver}» не найдена")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
