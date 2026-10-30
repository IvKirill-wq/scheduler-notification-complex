#!/usr/bin/env python3
"""Группировка уведомлений: по письму на задачу, а не одно письмо на все.

Grafana по умолчанию складывает все экземпляры алерта одного правила в одну
группу и шлёт одно письмо на всех. Этот скрипт проставляет правилам
группировку по задаче, после чего каждая задача получает своё письмо.

Запускается из setup_grafana.sh, можно и отдельно:
    python3 sh/set_group_by.py [пароль] [точка контакта]
"""
import base64
import json
import os
import sys
import urllib.error
import urllib.request

GROUP_BY = {
    "Задача планировщика завершилась ошибкой": ["alertname", "grafana_folder", "scheduler", "task"],
    "Планировщик не отвечает": ["alertname", "grafana_folder", "scheduler"],
    "Мониторинг задач ослеп": ["alertname", "grafana_folder", "instance"],
    "Массовое падение задач": ["alertname", "grafana_folder", "scheduler"],
}


def env(name, default=""):
    return os.environ.get(name, default)


def api(path, user, password, method="GET", payload=None):
    url = env("GRAF", "http://localhost:" + env("GRAFANA_PORT", "3000")) + path
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    token = base64.b64encode(f"{user}:{password}".encode()).decode()
    req.add_header("Authorization", "Basic " + token)
    req.add_header("Content-Type", "application/json")
    req.add_header("X-Disable-Provenance", "true")
    with urllib.request.urlopen(req, timeout=15) as resp:
        body = resp.read()
        return json.loads(body) if body else None


def main():
    password = sys.argv[1] if len(sys.argv) > 1 else env("GRAFANA_PASSWORD")
    receiver = sys.argv[2] if len(sys.argv) > 2 else env("CONTACT_POINT", "dezhurnye")
    user = env("USER_GRAF", "admin")
    if not password:
        print("не задан пароль Grafana")
        return 1

    try:
        rules = api("/api/v1/provisioning/alert-rules", user, password)
    except urllib.error.URLError as exc:
        print(f"  Grafana недоступна: {exc}")
        return 1

    touched = 0
    for rule in rules or []:
        wanted = GROUP_BY.get(rule.get("title"))
        if not wanted:
            continue
        settings = rule.get("notification_settings") or {"receiver": receiver}
        if settings.get("group_by") == wanted:
            print(f"  «{rule['title']}» — группировка уже задана")
            continue
        settings["group_by"] = wanted
        rule["notification_settings"] = settings
        try:
            api(f"/api/v1/provisioning/alert-rules/{rule['uid']}", user, password,
                method="PUT", payload=rule)
            print(f"  «{rule['title']}» — группировка по {', '.join(wanted)}")
            touched += 1
        except urllib.error.HTTPError as exc:
            print(f"  «{rule['title']}» — ошибка {exc.code}: {exc.read().decode()[:200]}")

    if touched:
        print(f"  обновлено правил: {touched}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
