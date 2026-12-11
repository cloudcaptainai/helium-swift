#!/usr/bin/env python3
"""Writes report.md for an A/A smoke run directory produced by scripts/device-aa-smoke.sh."""
import argparse
import glob
import json
import os

CASES = [
    ("testCase01ColdLaunchImmediateTrigger", "1", "Cold launch, immediate trigger"),
    ("testCase02WarmTrigger", "2", "Warm trigger"),
    ("testCase03BothExperimentRoles", "3", "No paywall as control and as treatment"),
    ("testCase04FlagOff", "4", "Flag off shows next rule"),
    ("testCase05OrdinaryHoldout", "5", "Ordinary targeting holdout unchanged"),
    ("testCase06EmbeddedAndModifierDoNotAllocate", "6", "Embedded and modifier never allocate"),
    ("testCase07SecondTry", "7", "Second try does not allocate again"),
    ("testCase08ShowAfterNoPaywallSkip", "8", "Show after No paywall skip"),
]


def read_env(path):
    values = {}
    if os.path.exists(path):
        with open(path) as f:
            for line in f:
                if "=" in line:
                    key, value = line.rstrip("\n").split("=", 1)
                    values[key] = value
    return values


def walk(nodes, found):
    for node in nodes or []:
        if node.get("nodeType") == "Test Case":
            name = node.get("name", "").split("(")[0].split("/")[-1]
            messages = []
            for child in node.get("children", []) or []:
                if child.get("nodeType") in ("Failure Message", "Skip Message"):
                    messages.append(child.get("name", ""))
            found[name] = {"result": node.get("result", "unknown"), "messages": messages,
                           "duration": node.get("duration", "")}
        walk(node.get("children"), found)


def arms_by_case(events_dir):
    arms = {}
    for path in glob.glob(os.path.join(events_dir, "**", "*.json"), recursive=True):
        try:
            with open(path) as f:
                log = json.load(f)
        except ValueError:
            continue
        seen = sorted({"%s:%s" % (e.get("t"), e.get("a")) for e in log.get("events", [])
                       if e.get("e") == "userAllocated"})
        arms[log.get("case", os.path.basename(path))] = ", ".join(seen) or "no allocation"
    return arms


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run-dir", required=True)
    args = parser.parse_args()
    run = args.run_dir
    env = read_env(os.path.join(run, "run.env"))
    lane = env.get("lane", "unknown")
    mode = env.get("mode", "unknown")

    tests = {}
    results_path = os.path.join(run, "test-results.json")
    if os.path.exists(results_path):
        with open(results_path) as f:
            try:
                walk(json.load(f).get("testNodes"), tests)
            except ValueError:
                pass

    reconciliation = None
    reconciliation_path = os.path.join(run, "reconciliation", "reconciliation.json")
    if os.path.exists(reconciliation_path):
        with open(reconciliation_path) as f:
            reconciliation = json.load(f)

    if mode == "device" and lane == "live":
        coverage = "REAL DEVICE + LIVE Testing Org: counts as real-device, live-assignment evidence."
    elif mode == "device":
        coverage = "REAL DEVICE + %s lane: real-device rendering/lifecycle evidence only; not live-assignment evidence." % lane.upper()
    elif lane == "live":
        coverage = "SIMULATOR + LIVE Testing Org: live-config evidence only; not real-device evidence."
    else:
        coverage = "SIMULATOR + %s lane: harness and SDK-behaviour evidence only; not real-device or live-assignment evidence." % lane.upper()

    lines = [
        "# A/A smoke report: %s" % env.get("run_id", "?"),
        "",
        "**Coverage: %s**" % coverage,
        "",
        "| field | value |",
        "|---|---|",
    ]
    for key in ["mode", "lane", "device_name", "device_model", "ios_version", "udid", "xcode", "git_sha", "git_dirty",
                "sdk_version", "api_endpoint", "iterations", "started_at", "finished_at", "xcodebuild_exit"]:
        lines.append("| %s | %s |" % (key, env.get(key, "")))

    arms = arms_by_case(os.path.join(run, "events"))
    lines += ["", "## P0 cases", "", "| case | test | result | detail |", "|---|---|---|---|"]
    for test, number, title in CASES:
        info = tests.get(test, {"result": "not run", "messages": []})
        detail = "; ".join(m.replace("|", "/") for m in info["messages"])[:300]
        lines.append("| %s | %s | %s | %s |" % (number, title, info["result"], detail))
    if reconciliation is None:
        lines.append("| 20 | Analytics reconciliation | not run | |")
    else:
        result = "Passed" if reconciliation.get("pass") else "Failed"
        lines.append("| 20 | Analytics reconciliation (%s) | %s | see reconciliation/reconciliation.md |" % (
            reconciliation.get("lane"), result))

    lines += ["", "## Arms recorded per launch", "", "| launch | trigger:arm |", "|---|---|"]
    for case in sorted(arms):
        lines.append("| %s | %s |" % (case, arms[case]))

    recording = env.get("recording", "")
    lines += [
        "",
        "## Artifacts",
        "",
        "- `AASmoke.xcresult`: test results, per-launch event-log attachments, failure screenshots",
        "- `events/`: device event timelines (one JSON per launch)",
        "- `reconciliation/`: case 20 output",
        "- `xcodebuild.log`",
        "- Screen recording: %s" % (recording or "none captured"),
        "",
    ]
    with open(os.path.join(run, "report.md"), "w") as f:
        f.write("\n".join(lines))
    print(os.path.join(run, "report.md"))


if __name__ == "__main__":
    main()
