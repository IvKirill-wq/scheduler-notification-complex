#!/usr/bin/env python3
"""Экспортёр метрик планировщиков Keysystems для Prometheus.

Читает журналы запусков taskscheduler/eventlog.db3 и отдаёт их содержимое
на /metrics в текстовом формате Prometheus. Нужен потому, что сама служба
эндпоинт /metrics не публикует.

Обслуживает несколько планировщиков сразу: у каждой метрики есть метка
scheduler с именем экземпляра (например 42001).

Только стандартная библиотека Python — ничего устанавливать не требуется.

Запуск:
    python3 task_exporter.py --scan /opt/schks-6.0.9
    python3 task_exporter.py --db /opt/schks-6.0.9/schks_42001/taskscheduler/eventlog.db3
    python3 task_exporter.py --db 42001=/путь/eventlog.db3 --db 42002=/путь2/eventlog.db3
    python3 task_exporter.py --scan /opt/schks-6.0.9 --once
"""
import argparse
import glob
import time
import os
import re
import sqlite3
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ACTION_FINISH = 1
RESULT_ERROR = 2


def scheduler_name(path):
    for part in reversed(os.path.normpath(path).split(os.sep)):
        if part in ("eventlog.db3", "taskscheduler", ""):
            continue
        m = re.search(r"(\d{3,5})$", part)
        return m.group(1) if m else part
    return "unknown"


def scan(root):
    found = sorted(glob.glob(os.path.join(root, "*", "taskscheduler", "eventlog.db3")))
    if not found:
        found = sorted(glob.glob(os.path.join(root, "taskscheduler", "eventlog.db3")))
    return [(scheduler_name(p), p) for p in found]


def autodiscover():
    for root in ("/opt/schks-6.0.9", "/opt"):
        sources = scan(root)
        if sources:
            return sources
    return []


def parse_date(value):
    if not value:
        return 0.0
    text = str(value).strip()[:26]
    for fmt in ("%Y-%m-%d %H:%M:%S.%f", "%Y-%m-%d %H:%M:%S"):
        try:
            return datetime.strptime(text, fmt).timestamp()
        except ValueError:
            continue
    return 0.0


def escape(text):
    return (str(text).replace("\\", "\\\\").replace('"', '\\"')
            .replace("\n", " ").replace("\r", " "))


def collate_bytes(left, right):
    return (left > right) - (left < right)


def collect(db_path):
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5)
    for name in ("UTF8", "UTF-8", "NOCASE_UTF8", "RUSSIAN"):
        try:
            con.create_collation(name, collate_bytes)
        except sqlite3.ProgrammingError:
            pass
    cur = con.cursor()

    starts, last_event = cur.execute(
        "select sum(case when Action = 2 then 1 else 0 end), max(Date) from Events").fetchone()

    known = """TaskName is not null and TaskName <> '' and TaskName not like '<%'"""

    tasks = {}
    for name, link in cur.execute(
            f"select TaskName, max(TaskLink) from Events where {known} group by TaskName"):
        tasks[name] = {"link": link, "runs": 0, "failures": 0,
                       "last_result": 0, "last_finish": 0.0, "last_error": "",
                       "last_failure": 0.0}

    for name, runs, failures in cur.execute(
            f"""select TaskName,
                       count(*),
                       sum(case when ResultType = {RESULT_ERROR} then 1 else 0 end)
                from Events
                where Action = {ACTION_FINISH} and {known}
                group by TaskName"""):
        t = tasks.setdefault(name, {"link": 0, "runs": 0, "failures": 0,
                                    "last_result": 0, "last_finish": 0.0,
                                    "last_error": "", "last_failure": 0.0})
        t["runs"] = runs or 0
        t["failures"] = failures or 0

    for name, result_type, date, text in cur.execute(
            f"""select e.TaskName, e.ResultType, e.Date, e.ResultText
                from Events e
                join (select TaskName, max(Link) as m
                      from Events
                      where Action = {ACTION_FINISH} and {known}
                      group by TaskName) last
                  on e.Link = last.m"""):
        t = tasks[name]
        t["last_result"] = result_type or 0
        t["last_finish"] = parse_date(date)
        t["last_error"] = ((text or "").strip() or "без текста")[:120] \
            if result_type == RESULT_ERROR else ""

    for name, date in cur.execute(
            f"""select e.TaskName, e.Date
                from Events e
                join (select TaskName, max(Link) as m
                      from Events
                      where Action = {ACTION_FINISH} and ResultType = {RESULT_ERROR} and {known}
                      group by TaskName) last
                  on e.Link = last.m"""):
        tasks[name]["last_failure"] = parse_date(date)

    con.close()
    return tasks, starts or 0, parse_date(last_event)


HELP = [
    ("scheduler_exporter_up", "gauge", "Экспортёр смог прочитать журнал планировщика"),
    ("scheduler_exporter_read_seconds", "gauge",
     "Сколько заняло чтение журнала на этом опросе"),
    ("scheduler_service_starts_total", "counter", "Сколько раз стартовала служба планировщика"),
    ("scheduler_last_event_timestamp_seconds", "gauge", "Время последней записи в журнале"),
    ("scheduler_task_last_result", "gauge", "Результат последнего завершения: 1 успех, 2 ошибка"),
    ("scheduler_task_last_finish_timestamp_seconds", "gauge", "Время последнего завершения задачи"),
    ("scheduler_task_runs_total", "counter", "Сколько раз задача завершалась"),
    ("scheduler_task_failures_total", "counter", "Сколько раз задача завершалась ошибкой"),
    ("scheduler_task_last_failure_timestamp_seconds", "gauge",
     "Время последнего падения задачи, 0 если не падала ни разу"),
    ("scheduler_task_last_error_info", "gauge", "Текст последней ошибки задачи в метке text"),
]


def render(sources):
    out = []
    for name, typ, help_text in HELP:
        out.append(f"# HELP {name} {help_text}")
        out.append(f"# TYPE {name} {typ}")

    body = {name: [] for name, _, _ in HELP}

    for sched, path in sources:
        s = escape(sched)
        t0 = time.perf_counter()
        try:
            tasks, starts, last_event = collect(path)
        except Exception as exc:
            body["scheduler_exporter_up"].append(
                'scheduler_exporter_up{scheduler="%s",path="%s",error="%s"} 0'
                % (s, escape(path), escape(exc)))
            continue

        body["scheduler_exporter_up"].append(
            'scheduler_exporter_up{scheduler="%s"} 1' % s)
        body["scheduler_exporter_read_seconds"].append(
            'scheduler_exporter_read_seconds{scheduler="%s"} %.4f' % (s, time.perf_counter() - t0))
        body["scheduler_service_starts_total"].append(
            'scheduler_service_starts_total{scheduler="%s"} %d' % (s, starts))
        body["scheduler_last_event_timestamp_seconds"].append(
            'scheduler_last_event_timestamp_seconds{scheduler="%s"} %.0f' % (s, last_event))

        for task, t in sorted(tasks.items()):
            labels = 'scheduler="%s",task="%s"' % (s, escape(task))
            body["scheduler_task_last_result"].append(
                'scheduler_task_last_result{%s,task_link="%s"} %d' % (labels, t["link"], t["last_result"]))
            body["scheduler_task_last_finish_timestamp_seconds"].append(
                'scheduler_task_last_finish_timestamp_seconds{%s} %.0f' % (labels, t["last_finish"]))
            body["scheduler_task_runs_total"].append(
                'scheduler_task_runs_total{%s} %d' % (labels, t["runs"]))
            body["scheduler_task_failures_total"].append(
                'scheduler_task_failures_total{%s} %d' % (labels, t["failures"]))
            body["scheduler_task_last_failure_timestamp_seconds"].append(
                'scheduler_task_last_failure_timestamp_seconds{%s} %.0f' % (labels, t["last_failure"]))
            if t["last_error"]:
                body["scheduler_task_last_error_info"].append(
                    'scheduler_task_last_error_info{%s,text="%s"} 1' % (labels, escape(t["last_error"])))

    lines = []
    for name, typ, help_text in HELP:
        lines.append(f"# HELP {name} {help_text}")
        lines.append(f"# TYPE {name} {typ}")
        lines.extend(body[name])
    return "\n".join(lines) + "\n"


class Handler(BaseHTTPRequestHandler):
    sources = []

    def do_GET(self):
        if self.path.split("?")[0] not in ("/metrics", "/"):
            self.send_error(404)
            return
        payload = render(self.sources).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *args):
        pass


def build_sources(args):
    sources = []
    for item in args.db or []:
        if "=" in item and not os.path.exists(item):
            name, _, path = item.partition("=")
        else:
            name, path = scheduler_name(item), item
        sources.append((name, path))
    for root in args.scan or []:
        sources.extend(scan(root))
    if not sources:
        sources = autodiscover()
    return [(n, p) for n, p in sources if os.path.isfile(p)]


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--db", action="append", help="путь к eventlog.db3 или имя=путь")
    p.add_argument("--scan", action="append", help="каталог установки, например /opt/schks-6.0.9")
    p.add_argument("--port", type=int, default=9101)
    p.add_argument("--addr", default="0.0.0.0")
    p.add_argument("--once", action="store_true", help="напечатать метрики и выйти")
    args = p.parse_args()

    sources = build_sources(args)
    if not sources:
        raise SystemExit("журналы eventlog.db3 не найдены, укажите --db или --scan")

    if args.once:
        for name, path in sources:
            print(f"# источник scheduler={name}: {path}")
        print(render(sources), end="")
        return

    Handler.sources = sources
    for name, path in sources:
        print(f"источник scheduler={name}: {path}", flush=True)
    print(f"экспортёр слушает {args.addr}:{args.port}", flush=True)
    ThreadingHTTPServer((args.addr, args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
