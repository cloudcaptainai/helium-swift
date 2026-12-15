#!/usr/bin/env python3
"""Case 20: reconcile the device event logs from an A/A smoke run with the analytics that arrived.

Device logs are the per-case JSON files the example app writes under Documents/aa-smoke/<run-id>/.
Analytics come from ClickHouse (live lane) or from the fixture server's capture file (fixture lane).
For every smoke user, the count of each reconciled event type on the device must equal the count
in analytics, and users that were assigned the No paywall arm must have analytics rows with a
non-empty environment.
"""
import argparse
import base64
import glob
import json
import os
import sys
import time
import urllib.parse
import urllib.request

RECONCILED = ["userAllocated", "paywallSkipped", "paywallOpen", "paywallClose", "paywallsDownloadSuccess"]


def load_device_logs(events_dir):
    users = {}
    for path in sorted(glob.glob(os.path.join(events_dir, "**", "*.json"), recursive=True)):
        with open(path) as f:
            try:
                log = json.load(f)
            except ValueError:
                continue
        user_id = log.get("userId")
        if not user_id:
            continue
        counts = {name: 0 for name in RECONCILED}
        no_paywall = any(probe.get("a") == "noPaywall" for probe in (log.get("probe") or {}).values())
        for event in log.get("events", []):
            name = event.get("e")
            if name in counts:
                counts[name] += 1
            if name == "paywallSkipped" or event.get("a") == "noPaywall":
                no_paywall = True
        users[user_id] = {"case": log.get("case"), "file": os.path.basename(path), "device": counts,
                          "noPaywall": no_paywall}
    return users


def fixture_analytics(capture_path, user_ids):
    rows = {}
    if os.path.exists(capture_path):
        with open(capture_path) as f:
            for line in f:
                record = json.loads(line)
                if record.get("kind") != "analytics" or record.get("userId") not in user_ids:
                    continue
                key = (record["userId"], record.get("heliumEventType") or "")
                entry = rows.setdefault(key, {"n": 0, "environments": set()})
                entry["n"] += 1
                if record.get("environment"):
                    entry["environments"].add(record["environment"])
    return rows, "fixture capture %s" % capture_path


def clickhouse_query(sql):
    url = os.environ.get("CLICKHOUSE_URL")
    if not url:
        raise SystemExit("CLICKHOUSE_URL (https://host:8443) plus CLICKHOUSE_USER / CLICKHOUSE_PASSWORD are required for the live lane")
    if not url.lower().startswith("https://"):
        raise SystemExit("CLICKHOUSE_URL must use https:// so credentials are not sent in clear text")
    query = urllib.parse.urlencode({"readonly": "1", "default_format": "JSONEachRow"})
    request = urllib.request.Request(url.rstrip("/") + "/?" + query, data=sql.encode(), method="POST")
    user = os.environ.get("CLICKHOUSE_USER", "default")
    token = base64.b64encode(("%s:%s" % (user, os.environ.get("CLICKHOUSE_PASSWORD", ""))).encode()).decode()
    request.add_header("Authorization", "Basic " + token)
    with urllib.request.urlopen(request, timeout=60) as response:
        return [json.loads(line) for line in response.read().decode().splitlines() if line.strip()]


def clickhouse_analytics(args, user_ids):
    quoted = ", ".join("'%s'" % u.replace("\\", "\\\\").replace("'", "\\'") for u in sorted(user_ids))
    sql = (
        "SELECT {user} AS user_id, {etype} AS event_type, groupUniqArray({env}) AS environments, count() AS n\n"
        "FROM {table}\n"
        "PREWHERE {ts} >= now() - toIntervalHour({hours})\n"
        "WHERE type = 'track' AND {user} IN ({users})\n"
        "GROUP BY user_id, event_type"
    ).format(user=args.user_column, etype=args.type_column, env=args.env_column, table=args.table,
             ts=args.time_column, hours=int(args.lookback_hours), users=quoted)
    rows = {}
    for row in clickhouse_query(sql):
        rows[(row["user_id"], row["event_type"])] = {
            "n": int(row["n"]), "environments": {e for e in row.get("environments", []) if e}}
    return rows, sql


def compare(users, rows):
    results = []
    for user_id, info in sorted(users.items()):
        mismatches = []
        for name in RECONCILED:
            device = info["device"][name]
            analytics = rows.get((user_id, name), {}).get("n", 0)
            if device != analytics:
                mismatches.append({"event": name, "device": device, "analytics": analytics})
        environments = set()
        for (row_user, _), entry in rows.items():
            if row_user == user_id:
                environments |= entry["environments"]
        environment_ok = (not info["noPaywall"]) or bool(environments)
        results.append({
            "userId": user_id, "case": info["case"], "noPaywall": info["noPaywall"],
            "device": info["device"],
            "analytics": {name: rows.get((user_id, name), {}).get("n", 0) for name in RECONCILED},
            "environments": sorted(environments), "mismatches": mismatches,
            "pass": not mismatches and environment_ok,
        })
    return results


def write_outputs(out_dir, lane, source, results):
    os.makedirs(out_dir, exist_ok=True)
    passed = all(r["pass"] for r in results) and bool(results)
    summary = {"lane": lane, "source": source, "pass": passed, "users": results}
    with open(os.path.join(out_dir, "reconciliation.json"), "w") as f:
        json.dump(summary, f, indent=2, sort_keys=True)
    lines = ["# Case 20 analytics reconciliation (%s lane)" % lane, "",
             "Result: **%s** for %d smoke users" % ("PASS" if passed else "FAIL", len(results)), "",
             "| case | No paywall | %s | environment | result |" % " | ".join(RECONCILED),
             "|---|---|%s---|---|" % ("---|" * len(RECONCILED))]
    for r in results:
        cells = ["%d/%d" % (r["device"][n], r["analytics"][n]) for n in RECONCILED]
        lines.append("| %s | %s | %s | %s | %s |" % (r["case"], "yes" if r["noPaywall"] else "no", " | ".join(cells),
                                                    ",".join(r["environments"]) or "-", "pass" if r["pass"] else "FAIL"))
    lines += ["", "Cells are device/analytics counts.", "", "Source:", "", "```", source, "```", ""]
    with open(os.path.join(out_dir, "reconciliation.md"), "w") as f:
        f.write("\n".join(lines))
    return passed


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--events", required=True, help="directory of device event JSON files")
    parser.add_argument("--out", required=True)
    parser.add_argument("--lane", choices=["live", "fixture"], required=True)
    parser.add_argument("--capture", help="fixture lane: fixture server capture JSONL")
    parser.add_argument("--wait-seconds", type=int, default=600, help="how long to wait for ingestion to catch up")
    parser.add_argument("--poll-seconds", type=int, default=30)
    parser.add_argument("--table", default="default.events")
    parser.add_argument("--user-column", default="user_id")
    parser.add_argument("--type-column", default="helium_event_type")
    parser.add_argument("--env-column", default="context_traits_application_info_environment")
    parser.add_argument("--time-column", default="timestamp")
    parser.add_argument("--lookback-hours", type=int, default=24)
    args = parser.parse_args()

    users = load_device_logs(args.events)
    if not users:
        print("no device event logs found in %s" % args.events, file=sys.stderr)
        write_outputs(args.out, args.lane, "no device logs", [])
        return 1

    deadline = time.time() + args.wait_seconds
    while True:
        if args.lane == "fixture":
            rows, source = fixture_analytics(args.capture, set(users))
        else:
            rows, source = clickhouse_analytics(args, set(users))
        results = compare(users, rows)
        if all(r["pass"] for r in results) or time.time() >= deadline:
            break
        time.sleep(args.poll_seconds)

    passed = write_outputs(args.out, args.lane, source, results)
    print("case 20 reconciliation: %s (%d users)" % ("PASS" if passed else "FAIL", len(results)))
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
