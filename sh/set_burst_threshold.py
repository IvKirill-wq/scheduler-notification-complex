#!/usr/bin/env python3
"""Порог шквала: при каком числе одновременно упавших задач слать одно
письмо на всех вместо письма на каждую.

Логика на стороне запросов, а не группировки:

  упало меньше порога → правила по задачам шлют письмо на каждую;
  упало порог и больше → правила по задачам молчат, срабатывает отдельное
                          правило «Массовое падение задач», у которого
                          группировка без метки task, то есть одно письмо
                          со списком всех упавших.

Порог считается отдельно по каждому планировщику: авария на 42001 не
заглушает одиночное падение на 42002.

Запуск:
    python3 sh/set_burst_threshold.py [порог] [пароль] [точка контакта] [окно]
"""
import base64
import json
import os
import sys
import urllib.error
import urllib.request

SINGLE = "Задача планировщика завершилась ошибкой"
BURST = "Массовое падение задач"

FAILING = "scheduler_task_last_result == 2"
WITH_TEXT = " * on(scheduler, task) group_left(text) scheduler_task_last_error_info"


def expressions(n, window):
    return {
        SINGLE: (f"({FAILING}){WITH_TEXT} and on(scheduler) "
                 f"(count by (scheduler) ({FAILING}) < {n})"),
        BURST: f"{FAILING} and on(scheduler) (count by (scheduler) ({FAILING}) >= {n})",
    }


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


def burst_rule(folder_uid, receiver, expr):
    return {
        "title": BURST,
        "ruleGroup": "1m_group",
        "folderUID": folder_uid,
        "condition": "C",
        "for": "1m",
        "noDataState": "OK",
        "execErrState": "Error",
        "isPaused": False,
        "annotations": {
            "summary": "Массовое падение задач на планировщике {{ $labels.scheduler }}",
            "description": "Одновременно упало несколько задач — список ниже. "
                           "Письма по каждой задаче отдельно на время аварии отключены.",
        },
        "labels": {},
        "notification_settings": {
            "receiver": receiver,
            "group_by": ["alertname", "grafana_folder", "scheduler"],
        },
        "data": [
            {"refId": "A",
             "relativeTimeRange": {"from": 600, "to": 0},
             "datasourceUid": "prometheus",
             "model": {"refId": "A", "editorMode": "code", "expr": expr,
                       "instant": True, "range": False,
                       "intervalMs": 1000, "maxDataPoints": 43200}},
            {"refId": "C",
             "relativeTimeRange": {"from": 0, "to": 0},
             "datasourceUid": "__expr__",
             "model": {"refId": "C", "type": "threshold", "expression": "A",
                       "datasource": {"type": "__expr__", "uid": "__expr__"},
                       "conditions": [{"evaluator": {"type": "gt", "params": [1]},
                                       "operator": {"type": "and"},
                                       "query": {"params": ["C"]},
                                       "reducer": {"type": "last", "params": []},
                                       "type": "query"}],
                       "intervalMs": 1000, "maxDataPoints": 43200}},
        ],
    }


def main():
    args = sys.argv[1:]
    n = int(args[0]) if args and args[0].isdigit() else int(env("BURST_THRESHOLD", "5"))
    password = args[1] if len(args) > 1 else env("GRAFANA_PASSWORD")
    receiver = args[2] if len(args) > 2 else env("CONTACT_POINT", "dezhurnye")
    window = args[3] if len(args) > 3 else env("BURST_WINDOW", "10m")  # не используется, оставлено для совместимости вызова
    user = env("USER_GRAF", "admin")

    if not password:
        print("не задан пароль Grafana")
        return 1
    if n < 2:
        print("порог должен быть не меньше 2")
        return 1

    want = expressions(n, window)
    print(f"порог шквала: {n} задач на планировщик, окно повторов {window}")

    try:
        rules = api("/api/v1/provisioning/alert-rules", user, password)
    except urllib.error.URLError as exc:
        print(f"  Grafana недоступна: {exc}")
        return 1

    found = {}
    folder_uid = ""
    for rule in rules or []:
        if rule.get("title") in want:
            found[rule["title"]] = rule
            folder_uid = folder_uid or rule.get("folderUID", "")

    for title in (SINGLE,):
        rule = found.get(title)
        if not rule:
            print(f"  «{title}» — правила нет, пропускаю")
            continue
        if rule["data"][0]["model"].get("expr") == want[title]:
            print(f"  «{title}» — запрос уже с порогом {n}")
            continue
        rule["data"][0]["model"]["expr"] = want[title]
        try:
            api(f"/api/v1/provisioning/alert-rules/{rule['uid']}", user, password,
                method="PUT", payload=rule)
            print(f"  «{title}» — запрос обновлён")
        except urllib.error.HTTPError as exc:
            print(f"  «{title}» — ошибка {exc.code}: {exc.read().decode()[:200]}")

    rule = found.get(BURST)
    if rule:
        if rule["data"][0]["model"].get("expr") == want[BURST]:
            print(f"  «{BURST}» — запрос уже с порогом {n}")
        else:
            rule["data"][0]["model"]["expr"] = want[BURST]
            try:
                api(f"/api/v1/provisioning/alert-rules/{rule['uid']}", user, password,
                    method="PUT", payload=rule)
                print(f"  «{BURST}» — запрос обновлён")
            except urllib.error.HTTPError as exc:
                print(f"  «{BURST}» — ошибка {exc.code}: {exc.read().decode()[:200]}")
    else:
        if not folder_uid:
            folders = api("/api/folders", user, password) or []
            folder_uid = folders[0]["uid"] if folders else ""
        if not folder_uid:
            print(f"  «{BURST}» — не нашёл папку для правила")
            return 1
        try:
            api("/api/v1/provisioning/alert-rules", user, password,
                method="POST", payload=burst_rule(folder_uid, receiver, want[BURST]))
            print(f"  «{BURST}» — правило создано")
        except urllib.error.HTTPError as exc:
            print(f"  «{BURST}» — ошибка {exc.code}: {exc.read().decode()[:200]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
