#!/usr/bin/env python3
"""Local on-launch fixture for the A/A smoke suite (simulator fixture lane only).

Serves an on-launch config with the A/A triggers, the paywall bundles they reference, and
captures the analytics batches the SDK sends, so the harness and the reconciliation can be
exercised without the live Testing Org. Results from this lane never count as live-assignment
or real-device evidence.
"""
import argparse
import gzip
import hashlib
import json
import ssl
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ORG_ID = "aa-fixture-org"
WRITE_KEY = "aa-fixture-write-key"

BUNDLE_HTML = """<!DOCTYPE html>
<html><head><meta charset="UTF-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no"/>
<title>{title}</title>
<style>body{{font-family:-apple-system;background:#f4f5f7;padding:48px 24px}}button{{display:block;width:100%;margin:12px 0;padding:16px;font-size:18px}}</style>
</head><body>
<h1>{title}</h1>
<p>A/A smoke fixture paywall for trigger {trigger}</p>
<button onclick="send('subscribe', {{product: 'com.test.product'}})">Subscribe</button>
<button onclick="send('show-secondary-paywall', {{}})">Second try</button>
<button onclick="send('dismiss', {{}})">Close</button>
<script>
function send(type, data) {{
  window.webkit.messageHandlers.paywallHandler.postMessage({{type: type, messageId: String(Date.now()) + Math.random(), data: data}});
}}
</script>
</body></html>
"""

# Each experiment trigger lists its arms in allocation order with their share of 100 buckets.
EXPERIMENTS = {
    "aa_np_control": {
        "experimentId": "aa-fixture-np-control",
        "hasNoPaywallArm": True,
        "arms": [
            {"variant_type": "control", "show_paywall": False, "percentage": 50},
            {"variant_type": "treatment", "show_paywall": True, "percentage": 50},
        ],
    },
    "aa_np_treatment": {
        "experimentId": "aa-fixture-np-treatment",
        "hasNoPaywallArm": True,
        "arms": [
            {"variant_type": "control", "show_paywall": True, "percentage": 50},
            {"variant_type": "treatment", "show_paywall": False, "percentage": 50},
        ],
    },
    "aa_show_only": {
        "experimentId": "aa-fixture-show-only",
        "hasNoPaywallArm": True,
        "arms": [
            {"variant_type": "control", "show_paywall": True, "percentage": 100},
            {"variant_type": "treatment", "show_paywall": False, "percentage": 0},
        ],
    },
    "aa_second_try": {
        "experimentId": "aa-fixture-second-try",
        "hasNoPaywallArm": True,
        "arms": [
            {"variant_type": "control", "show_paywall": True, "percentage": 100},
            {"variant_type": "treatment", "show_paywall": False, "percentage": 0},
        ],
    },
    "aa_legacy_holdout": {
        "experimentId": "aa-fixture-legacy-holdout",
        "hasNoPaywallArm": None,
        "arms": [
            {"variant_type": "control", "holdout": True, "percentage": 100},
        ],
    },
}

PLAIN_TRIGGERS = ["aa_flag_off_trigger", "aa_second_try_second_try"]


def bucket_for(user_id, experiment_id):
    digest = hashlib.sha256((user_id + ":" + experiment_id).encode()).hexdigest()
    return int(digest[:8], 16) % 100 + 1


def choose_arm(arms, bucket):
    upper = 0
    for index, arm in enumerate(arms):
        upper += arm["percentage"]
        if bucket <= upper:
            return index, arm
    return len(arms) - 1, arms[-1]


class Fixture(object):
    def __init__(self, base_url, capture_path):
        self.base_url = base_url.rstrip("/")
        self.capture_path = capture_path
        self.lock = threading.Lock()

    def capture(self, record):
        with self.lock:
            with open(self.capture_path, "a") as f:
                f.write(json.dumps(record, sort_keys=True) + "\n")

    def bundle_url(self, trigger):
        return "%s/bundles/bundle_aa_fixture_%s.html" % (self.base_url, trigger)

    def paywall_entry(self, trigger, paywall_id):
        name = "aa_fixture_" + trigger
        return {
            "paywallID": paywall_id,
            "paywallUUID": "aa-fixture-" + trigger,
            "paywallTemplateName": name,
            "productsOffered": ["com.test.product"],
            "productsOfferedIOS": ["com.test.product"],
            "resolvedConfig": {
                "baseStack": {
                    "id": "aa-fixture-" + trigger,
                    "name": "webView",
                    "type": "webView",
                    "componentProps": {
                        "bundleId": "aa_fixture_" + trigger,
                        "bundleURL": self.bundle_url(trigger),
                        "webviewVersion": 1,
                    },
                }
            },
            "additionalPaywallFields": {},
        }

    def experiment_entry(self, trigger, user_id, paywall_id):
        spec = EXPERIMENTS[trigger]
        bucket = bucket_for(user_id, spec["experimentId"])
        index, arm = choose_arm(spec["arms"], bucket)
        holdout = arm.get("holdout") or arm.get("show_paywall") is False
        if holdout:
            entry = {
                "paywallID": 0,
                "paywallUUID": "aa-fixture-holdout-%s" % index,
                "paywallTemplateName": "No paywall" if arm.get("show_paywall") is False else "Holdout",
                "productsOffered": [],
                "productsOfferedIOS": [],
                "resolvedConfig": {},
                "additionalPaywallFields": {},
                "shouldShow": False,
            }
        else:
            entry = self.paywall_entry(trigger, paywall_id)
        metadata = {
            "paywall_id": entry["paywallUUID"],
            "percentage": arm["percentage"],
            "variant_type": arm["variant_type"],
            "variant_name": entry["paywallTemplateName"],
        }
        if "show_paywall" in arm:
            metadata["show_paywall"] = arm["show_paywall"]
        info = {
            "experimentId": spec["experimentId"],
            "experimentName": "A/A fixture " + trigger,
            "experimentType": "A/B/n test",
            "experimentMetadata": {},
            "experimentVersionId": spec["experimentId"] + "-v1",
            "audienceId": "aa-fixture-audience",
            "audienceData": "{}",
            "chosenVariantDetails": {
                "allocationId": "%s-arm-%d" % (spec["experimentId"], index),
                "allocationName": entry["paywallTemplateName"],
                "allocationIndex": index,
                "allocationMetadata": metadata,
            },
            "hashDetails": {
                "hashedUserId": user_id,
                "hashedUserIdBucket1To100": bucket,
                "hashMethod": "HASH_USER_ID",
            },
        }
        if spec["hasNoPaywallArm"] is not None:
            info["hasNoPaywallArm"] = spec["hasNoPaywallArm"]
        entry["experimentID"] = spec["experimentId"]
        entry["experimentInfo"] = info
        return entry, {"experimentId": spec["experimentId"], "allocationIndex": index, "bucket": bucket,
                       "showPaywall": not holdout}

    def on_launch(self, body):
        user_id = body.get("userId") or "anonymous"
        triggers = {}
        assignments = {}
        for paywall_id, trigger in enumerate(sorted(EXPERIMENTS), start=1):
            triggers[trigger], assignments[trigger] = self.experiment_entry(trigger, user_id, paywall_id)
        for paywall_id, trigger in enumerate(PLAIN_TRIGGERS, start=100):
            triggers[trigger] = self.paywall_entry(trigger, paywall_id)
        self.capture({"kind": "onLaunch", "userId": user_id, "assignments": assignments})
        return {
            "triggerToPaywalls": triggers,
            "segmentBrowserWriteKey": WRITE_KEY,
            "segmentAnalyticsEndpoint": self.base_url.split("://", 1)[1],
            "organizationID": ORG_ID,
            "fetchedConfigID": str(uuid.uuid4()),
            "bundles": {},
        }

    def bundle(self, path):
        name = path.rsplit("/", 1)[-1]
        trigger = name[len("bundle_aa_fixture_"):-len(".html")]
        return BUNDLE_HTML.format(title="AA fixture " + trigger, trigger=trigger)


def make_handler(fixture):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass

        def read_body(self):
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length else b""
            if self.headers.get("Content-Encoding") == "gzip" or raw[:2] == b"\x1f\x8b":
                raw = gzip.decompress(raw)
            try:
                return json.loads(raw or b"{}")
            except ValueError:
                return {}

        def reply(self, status, payload, content_type="application/json"):
            data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path.startswith("/bundles/"):
                self.reply(200, fixture.bundle(self.path).encode(), "text/html; charset=utf-8")
            elif "/settings" in self.path:
                host = fixture.base_url.split("://", 1)[1]
                self.reply(200, {"integrations": {"Segment.io": {"apiKey": WRITE_KEY, "apiHost": host}}})
            elif self.path == "/health":
                self.reply(200, {"ok": True})
            else:
                self.reply(404, {"error": "not found"})

        def do_POST(self):
            body = self.read_body()
            if self.path.rstrip("/").endswith("on-launch"):
                self.reply(200, fixture.on_launch(body))
            elif self.path in ("/b", "/v1/b", "/v1/batch"):
                for item in body.get("batch", []):
                    props = item.get("properties") or {}
                    helium_event = props.get("heliumEvent") or {}
                    traits = props.get("contextTraits") or {}
                    fixture.capture({
                        "kind": "analytics",
                        "event": item.get("event"),
                        "heliumEventType": helium_event.get("type"),
                        "userId": props.get("userId"),
                        "experimentID": props.get("experimentID"),
                        "triggerName": helium_event.get("triggerName") or helium_event.get("trigger"),
                        "isSecondTry": helium_event.get("isSecondTry"),
                        "environment": (traits.get("applicationInfo") or {}).get("environment"),
                        "userTraits": traits.get("additionalParams"),
                    })
                self.reply(200, {"success": True})
            else:
                self.reply(200, {})

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8743)
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    parser.add_argument("--capture", required=True, help="JSONL file for on-launch assignments and analytics")
    args = parser.parse_args()

    base_url = "https://127.0.0.1:%d" % args.port
    fixture = Fixture(base_url, args.capture)
    server = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(fixture))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(args.cert, args.key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    print("A/A fixture listening on %s/on-launch" % base_url, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
