#!/usr/bin/env python3
"""Удаление правила алертинга по заголовку.

Запуск:
    python3 sh/remove_rule.py "Название правила" [пароль]
"""
import base64
import json
import os
import sys
import urllib.error
import urllib.request


def env(name, default=""):
    return os.environ.get(name, default)


def api(path, user, password, method="GET"):
    url = env("GRAF", "http://localhost:" + env("GRAFANA_PORT", "3000")) + path
    req = urllib.request.Request(url, method=method)
    req.add_header("Authorization", "Basic " + base64.b64encode(
        f"{user}:{password}".encode()).decode())
    req.add_header("Content-Type", "application/json")
    req.add_header("X-Disable-Provenance", "true")
    with urllib.request.urlopen(req, timeout=15) as resp:
        body = resp.read()
        return json.loads(body) if body else None


def main():
    if len(sys.argv) < 2:
        print('укажите заголовок: python3 sh/remove_rule.py "Название"')
        return 1
    title = sys.argv[1]
    password = sys.argv[2] if len(sys.argv) > 2 else env("GRAFANA_PASSWORD")
    user = env("USER_GRAF", "admin")
    if not password:
        print("не задан пароль Grafana")
        return 1

    try:
        rules = api("/api/v1/provisioning/alert-rules", user, password)
    except urllib.error.URLError as exc:
        print(f"  Grafana недоступна: {exc}")
        return 1

    removed = 0
    for rule in rules or []:
        if rule.get("title") != title:
            continue
        try:
            api(f"/api/v1/provisioning/alert-rules/{rule['uid']}", user, password,
                method="DELETE")
            print(f"  «{title}» — удалено")
            removed += 1
        except urllib.error.HTTPError as exc:
            print(f"  «{title}» — ошибка {exc.code}: {exc.read().decode()[:200]}")
    if not removed:
        print(f"  «{title}» — такого правила нет")
    return 0


if __name__ == "__main__":
    sys.exit(main())
