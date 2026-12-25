# A/A smoke suite (iOS)

Runs the P0 No paywall A/A cases (`HeliumAASmokeUITests`) through the example app, pulls the
app's event log, reconciles it with analytics (case 20), and writes `report.md`.

## Lanes

| lane | where | config source | counts as |
|---|---|---|---|
| `live` | signed iPhone or simulator | Testing Org, via `HELIUM_API_KEY` | live-assignment evidence (real-device only when run with `--device`) |
| `fixture` | simulator only | `fixture_server.py` on `https://127.0.0.1:8743`, via `customAPIEndpoint` | harness and SDK behaviour only; never live or real-device evidence |

Every report states its lane and whether it ran on a device or the simulator.

## Real device (developer Mac)

1. Plug in and unlock the iPhone; Developer Mode on; Settings > Display & Brightness > Auto-Lock: Never.
2. Xcode signed in with an account on the example app's team (or pass `--team <ID>`).
3. Start Control Center > Screen Recording on the phone (the simulator lane records itself).
4. Run:

```sh
export HELIUM_API_KEY=<Testing Org API key>
export CLICKHOUSE_URL=https://<host>:8443 CLICKHOUSE_USER=<read-only user> CLICKHOUSE_PASSWORD=<password>
scripts/device-aa-smoke.sh --device "<iPhone name or UDID>" --iterations 3
```

Preflight stops before building if the device is missing, unpaired, locked, there is no Apple
Development identity, the tree is dirty (`--allow-dirty` to override), or the live key is missing.

## Simulator

```sh
scripts/device-aa-smoke.sh --simulator booted --lane fixture --allow-dirty
```

## Triggers

Defaults are `aa_np_control`, `aa_np_treatment`, `aa_show_only`, `aa_flag_off_trigger`,
`aa_legacy_holdout`, and `aa_second_try`; override with `AA_TRIGGER_*` (see `--help`). Case 4 can
use a separate org with `AA_FLAG_OFF_API_KEY`. Case 7 taps the paywall button labelled
`AA_SECOND_TRY_BUTTON` (default `Second try`).

Arms are never forced. Each launch uses a fresh user ID, records the arm it was given, and asserts
the behaviour for that arm. Cases 7 and 8 skip (not fail) if the needed arm was not reached.

## Output (`build/aa-smoke/<run-id>/`)

- `report.md`: coverage label, environment, per-case results, arms per launch
- `AASmoke.xcresult` and `attachments/`: per-launch event logs and failure screenshots
- `events/` and `event-timeline.json`: event logs pulled from the app container
- `reconciliation/`: case 20 device vs analytics counts
- `screen-recording.mp4` (simulator) or the device recording you add

## Case 20

`reconcile.py` compares, per smoke user, device counts of `userAllocated`, `paywallSkipped`,
`paywallOpen`, `paywallClose`, and `paywallsDownloadSuccess` with analytics rows, and requires a
non-empty environment for users in the No paywall arm. The live lane queries ClickHouse
`default.events` read-only and waits up to 10 minutes for ingestion.
