# JSON Output Schemas

Read when: consuming or editing `Home Assistant` `MQTT` discovery/telemetry payloads, `on::event` envelopes,
`synonotify` payloads, `--output json` stdout contracts, or the `restic backup --json` stream filter.

All schemas match current runtime behavior verbatim. Payloads are compact single-line JSON unless noted otherwise.
Synthetic, pretty-printed example outputs live under [`docs/json-schemas/`](json-schemas/) for readability (runtime
discovery `config` payloads match the 2-space `jq -n` formatting verbatim; all other runtime payloads are compact).

> [!IMPORTANT]
> **Upstream `restic` JSON passthrough (no wrapper envelope):** `restic-fleet stats --output json` and
> `restic-fleet check --output json` intentionally have different shapes because they pass upstream `restic` JSON
> through directly so CLI `--output json` stays identical `1:1` to the `Home Assistant` `MQTT` payloads (`stats` emits
> `restic stats --mode raw-data --json`; `check` emits the `summary` object plus `last_checked`). Only
> `restic-fleet units --output json` uses a `restic-fleet`-native envelope because it has no upstream `restic` JSON.

## Inventory

All `MQTT` `homeassistant/device/...` topics below are abbreviated to `restic-{repo,backup}-<id>/...`.

| Payload                       | Producer (`src/`)                          | Channel / Topic                    | Notes                                    |
| :---------------------------- | :----------------------------------------- | :--------------------------------- | :--------------------------------------- |
| `on::event` envelope          | `_common::emit_event` (`restic-fleet`)     | In-process `$1` (`on::event`)      | 9 keys; skipped on `--dry-run`           |
| Repo discovery `config`       | `mqtt::build-repo-discovery` (`mqtt.sh`)   | `restic-repo-<id>/config`          | Retained, `jq -n`, 14 components         |
| Backup discovery `config`     | `mqtt::build-backup-discovery` (`mqtt.sh`) | `restic-backup-<id>/config`        | Retained, `jq -n`, 13 components         |
| Backup `state`                | `_mqtt::on_event` (`mqtt.sh`)              | `restic-backup-<id>/state`         | Retained, `{"state":"..."}`              |
| Repo op `*_state`             | `_mqtt::on_event` (`mqtt.sh`)              | `restic-repo-<id>/*_state`         | Retained, `{check,stats,prune}_state`    |
| Backup `stats`                | `_backup::run` -> `_mqtt::on_event`        | `restic-backup-<id>/stats`         | Retained, merged `summary + stats`       |
| Repo `stats`                  | `_stats::cmd` -> `_mqtt::on_event`         | `restic-repo-<id>/stats`           | Retained, `stats --mode raw-data`        |
| Backup `next_start`           | `_stats::cmd` -> `_mqtt::on_event`         | `restic-backup-<id>/next_start`    | Retained, UTC ts or literal `null`       |
| Repo `state` (check summary)  | `_check::run` -> `_mqtt::on_event`         | `restic-repo-<id>/state`           | Retained, check `summary`+`last_checked` |
| `MQTT` alert                  | `_mqtt::on_alert` (`mqtt.sh`)              | `${REPO_NOTIFY_MQTT_TOPIC}`        | Non-retained, `{"title","message"}`      |
| Synology `synonotify`         | `_notify::synology` (`notify.sh`)          | `synonotify` argv `$2`             | `err`, `{"%SUBJECT%","%CONTENT%"}`       |
| `stats --output json`         | `_stats::cmd` (`restic-fleet`)             | `stdout`                           | Compact; matches Repo `stats`            |
| `check --output json`         | `_check::run` (`restic-fleet`)             | `stdout`                           | Compact; matches Repo `state`            |
| `backup` live `--json` filter | `_backup::run{,_with_progress}`            | Capture + optional `stderr`        | `verbose_status` only w/ flag            |
| `units <cmd> --output json`   | `_units::cmd_*` / `run_live_action`        | `stdout` (`manage.sh`)             | Compact via `POSIX` `awk` (no `jq`)      |

## 1. Internal `on::event` Hook Envelope

`_common::emit_event` (`src/bin/restic-fleet`) streams `data` via `stdin` (avoiding `ARG_MAX`) and passes a compact
JSON object as `$1` to every registered `on::event` callback. Returns `0` with no emission when `_RF_DRY_RUN=1`, no
`on::event` handler is registered, or `jq` is missing.

| Key         | Type | Value / Source                                                        |
| :---------- | :--- | :-------------------------------------------------------------------- |
| `type`      | str  | `"state"\|"backup_stats"\|"repo_stats"\|"check_summary"\|"next_run"`  |
| `command`   | str  | `"backup"\|"check"\|"prune"\|"stats"` (`copy` emits none)             |
| `host`      | str  | `restic-fleet::common::host-name`                                     |
| `env`       | str  | `RESTIC_FLEET_ENV_NAME` (or `""`)                                     |
| `conf`      | str  | `RESTIC_FLEET_CONF_NAME` (or `""` on repo-only commands)              |
| `job_label` | str  | `_RF_JOB_LABEL` (or `""`)                                             |
| `exit_code` | int  | Default `0`, or exit code (`3`, `11`, `143`, gate exit, etc.)         |
| `timestamp` | str  | UTC ISO-8601 `YYYY-MM-DDTHH:MM:SSZ` (`date -u`)                       |
| `data`      | obj  | Event-specific object below                                           |

`data` schemas by `type`:
- `state`: `{"state":"<enum>","phase":"job|preflight|exit","scope":"backup|repo_check|repo_stats|repo_prune"}`
- `backup_stats`: merged `summary + stats latest` object (Section 4.2)
- `repo_stats`: validated raw-data `restic stats` object (Section 4.3)
- `check_summary`: enriched `restic check` `summary` object with `last_checked` (Section 4.5)
- `next_run`: `{"next_run":"YYYY-MM-DDTHH:MM:SSZ"}` or `{"next_run":null}`

Example: [on-event.json](json-schemas/on-event.json) (`state` event).

## 2. Home Assistant Repo Discovery `config`

Retained on `homeassistant/device/restic-repo-<id>/config` (`src/lib/extensions/mqtt.sh`, `jq -n` pretty JSON;
full example: [ha-repo-discovery.json](json-schemas/ha-repo-discovery.json)).
`<id>` is `RESTIC_FLEET_ENV_NAME` with `_` -> `-`; `<prefix>` is `restic_repo_<RESTIC_FLEET_ENV_NAME>` with `-` -> `_`.
Top-level keys (no `via_device`):

- `device`: `{"ids":"restic-repo-<id>","name":"Restic Repository: <env>"}`
- `origin`: `{"name":"<MQTT_ORIGIN_NAME|launchd|systemd|restic-fleet>"}`
- `state_topic`: `"homeassistant/device/restic-repo-<id>/stats"`
- `components`: exact `14` entries keyed `<prefix>_<suffix>` (`unique_id` equals the key).

Each sets `platform` (`sensor` unless noted), `name`, and `value_template`:
`{{ <expr> if value_json is defined and value_json.<key> is defined else none }}`.
`diag/meas` = `entity_category: "diagnostic"`, `state_class: "measurement"`.
`binary_sensor` rows add `payload_on: true`, `payload_off: false`.
`enum` rows add `options: ["Running", "Idle", "Failure", "Skipped"]`.

| Suffix                     | `name`                      | Meta                          | `icon`                  | Topic             | `value_json` Key                |
| :------------------------- | :-------------------------- | :---------------------------- | :---------------------- | :---------------- | :------------------------------ |
| `total_size`               | `Total Size`                | `diag/meas,GiB,data_size,p=2` | -                       | top               | `total_size` (GiB)              |
| `total_uncompressed_size`  | `Total Uncompressed Size`   | `diag/meas,GiB,data_size,p=2` | `mdi:database-sync`     | top               | `total_uncompressed_size` (GiB) |
| `compression_ratio`        | `Compression Ratio`         | `diag/meas,p=2`               | -                       | top               | `compression_ratio`             |
| `compression_progress`     | `Compression Progress`      | `diag/meas,%,p=2`             | `mdi:progress-upload`   | top               | `compression_progress`          |
| `compression_space_saving` | `Compression Space Savings` | `diag/meas,%,p=2`             | `mdi:percent-circle`    | top               | `compression_space_saving`      |
| `total_blob_count`         | `Total Blob Count`          | `diag/meas`                   | `mdi:database-settings` | top               | `total_blob_count`              |
| `snapshots_count`          | `Snapshots Count`           | `diag/meas`                   | `mdi:history`           | top               | `snapshots_count`               |
| `num_errors`               | `Number Of Errors`          | `diag/meas`                   | `mdi:alert-circle`      | `.../state`       | `num_errors`                    |
| `suggest_repair_index`     | `Index Repair Suggested`    | `binary_sensor,problem`       | -                       | `.../state`       | `suggest_repair_index`          |
| `suggest_prune`            | `Pruning Suggested`         | `binary_sensor,problem`       | -                       | `.../state`       | `suggest_prune`                 |
| `last_checked`             | `Last Checked`              | `timestamp`                   | -                       | `.../state`       | `last_checked`                  |
| `check_state`              | `Check State`               | `enum`                        | -                       | `.../check_state` | `state`                         |
| `stats_state`              | `Stats State`               | `enum`                        | -                       | `.../stats_state` | `state`                         |
| `prune_state`              | `Prune State`               | `enum`                        | -                       | `.../prune_state` | `state`                         |

Exact `(GiB)` template: `{{ (value_json.<key> / 1073741824) | round(3) if value_json is defined and value_json.<key> is
defined else none }}` (single line). `p=2` means `suggested_display_precision: 2`.

## 3. Home Assistant Backup Discovery `config`

Retained on `homeassistant/device/restic-backup-<id>/config` (`src/lib/extensions/mqtt.sh`, `jq -n` pretty JSON;
full example: [ha-backup-discovery.json](json-schemas/ha-backup-discovery.json)).
`<id>` is `<host>_<conf>_<env>` with `_` -> `-`; `<prefix>` is `restic_backup_<host>_<conf>_<env>` with `-` -> `_`.
Top-level keys:

- `device`: `{"ids":"restic-backup-<id>","name":"Restic Backup: <conf>/<env>@<host>","via_device":"restic-repo-<env>"}`
- `origin`: `{"name":"<MQTT_ORIGIN_NAME|launchd|systemd|restic-fleet>"}`
- `state_topic`: `"homeassistant/device/restic-backup-<id>/stats"`
- `components`: exact `13` `sensor` entries keyed `<prefix>_<suffix>` (`unique_id` equals the key):

| Suffix                  | `name`                   | Meta                          | `icon`               | Topic            | `value_json` Key          |
| :---------------------- | :----------------------- | :---------------------------- | :------------------- | :--------------- | :------------------------ |
| `last_backup_start`     | `Last Backup Start`      | `timestamp`                   | -                    | top              | `backup_start`            |
| `last_backup_end`       | `Last Backup End`        | `timestamp`                   | -                    | top              | `backup_end`              |
| `files_new`             | `New Files`              | `diag/meas`                   | `mdi:file-upload`    | top              | `files_new`               |
| `files_changed`         | `Changed Files`          | `diag/meas`                   | `mdi:file-edit`      | top              | `files_changed`           |
| `files_unmodified`      | `Unmodified Files`       | `diag/meas`                   | `mdi:file-check`     | top              | `files_unmodified`        |
| `total_files_processed` | `Total Files Processed`  | `diag/meas`                   | `mdi:file-find`      | top              | `total_files_processed`   |
| `total_file_count`      | `Total File Count`       | `diag/meas`                   | `mdi:file-multiple`  | top              | `total_file_count`        |
| `dirs_new`              | `New Directories`        | `diag/meas`                   | `mdi:folder-upload`  | top              | `dirs_new`                |
| `dirs_changed`          | `Changed Directories`    | `diag/meas`                   | `mdi:folder-edit`    | top              | `dirs_changed`            |
| `dirs_unmodified`       | `Unmodified Directories` | `diag/meas`                   | `mdi:folder-check`   | top              | `dirs_unmodified`         |
| `total_size`            | `Total Size`             | `diag/meas,GiB,data_size,p=2` | -                    | top              | `total_size` (GiB)        |
| `backup_state`          | `Backup State`           | `enum`                        | -                    | `.../state`      | `state` (see below)       |
| `next_backup_start`     | `Next Backup Start`      | `timestamp`                   | `mdi:calendar-clock` | `.../next_start` | `value != 'null'` (below) |

- `backup_state` sets `options: ["Running", "Idle", "Failure", "Partial"]`, `json_attributes_topic: ".../state"`, and
  `json_attributes_template`: `{{ { 'hostname': '<host>', 'configuration': '<conf>', 'environment': '<env>' } | tojson
  }}` (single line; escapes `\`, `'`, CR, LF, `}}`, `{%`, `{#`).
- `next_backup_start` sets `value_template`: `{{ value if value is defined and value != 'null' else none }}`.

## 4. `MQTT` State, Telemetry & Alert Payloads

### 4.1 Backup `state` and Repo `*_state`

- Backup `state` (`homeassistant/device/restic-backup-<id>/state`, retained):
  `{"state":"Running"}`, `{"state":"Idle"}`, `{"state":"Failure"}`, or `{"state":"Partial"}`.
- Repo op state (`homeassistant/device/restic-repo-<id>/{check_state,stats_state,prune_state}`, retained):
  `{"state":"Running"}`, `{"state":"Idle"}`, `{"state":"Failure"}`, or `{"state":"Skipped"}`.
- `_mqtt::on_event` accepts all five enum strings uniformly across all four scopes and silently ignores unknown states
  or scopes; core emits only the subsets above.
- Discovery `config` is re-published retained before `state` on `state == "Running"` or `phase == "preflight"` with
  `state == "Skipped"` (for `repo_stats` pre-flight `Skipped`, only repo discovery is re-published).

### 4.2 Backup `stats`

Retained on `homeassistant/device/restic-backup-<id>/stats` (`_backup::run` -> `_mqtt::on_event`;
example: [backup-stats.json](json-schemas/backup-stats.json)):

```jq
(.[0] + .[1]) | .backup_start //= $start | .backup_end //= $end
```

- `.[0]` is the last `message_type == "summary"` object from `restic backup --json`.
- `.[1]` is the single JSON object from `restic --no-lock stats latest --json`.
- **Passthrough semantics**: All upstream keys are preserved (not stripped to 11 keys). Colliding keys in
  `stats latest` overwrite `summary`. `backup_start` and `backup_end` fall back to UTC ISO-8601 (`date -u`) only when
  missing or `null`.
- HA sensor keys: `backup_start` (str), `backup_end` (str), `files_new`, `files_changed`, `files_unmodified`,
  `total_files_processed`, `total_file_count`, `dirs_new`, `dirs_changed`, `dirs_unmodified`, and `total_size`
  (numbers; `total_size` in bytes). Other upstream keys (such as `message_type`, `data_blobs`, `tree_blobs`,
  `data_added`, `data_added_packed`, `total_bytes_processed`, `total_duration`, `snapshot_id`, `snapshots_count`) pass
  through unchanged.

### 4.3 Repo `stats` and `restic-fleet stats --output json`

Retained on `homeassistant/device/restic-repo-<id>/stats` and printed as one compact line on `stdout` with
`--output json` / `--output=json` (example: [repo-stats.json](json-schemas/repo-stats.json)). Validated via:

```jq
if length == 1 and (.[0] | type == "object") then .[0] else empty end
```

No keys are added, stripped, or rounded in JSON mode (human mode rounds floats to `<= 2` decimals). Typical keys:
`total_size`, `total_uncompressed_size`, `compression_ratio`, `compression_progress`, `compression_space_saving`,
`total_blob_count`, `snapshots_count`. Non-JSON, empty, array, or multi-object stdout fails closed without publishing
or printing.

### 4.4 Backup `next_start`

Retained on `homeassistant/device/restic-backup-<id>/next_start` when `RESTIC_FLEET_CONF_NAME` is set and
`scheduler.sh` is installed and enabled. `_stats::cmd` emits internal event `next_run` with
`{"next_run":"YYYY-MM-DDTHH:MM:SSZ"}` or `{"next_run":null}`. `_mqtt::on_event` runs
`jq -r '.data.next_run // "null"'`, publishing an unquoted UTC timestamp or literal unquoted JSON `null` (never
quoted `"null"`).

### 4.5 Repo `state` (Check Summary) and `restic-fleet check --output json`

Retained on `homeassistant/device/restic-repo-<id>/state` and printed as one compact line on `stdout` with
`--output json` / `--output=json` (example: [check-summary.json](json-schemas/check-summary.json)).
`_check::run_stream` keeps the last JSON object line with
`.message_type == "summary"` (`S:`); non-`summary` non-empty lines (`L:`) stream live to `stderr` only when
`--restic-verbose <1|2>` is set and `-q` is off (dropped otherwise, leaving `stdout` and `MQTT` unchanged).
`_check::run` enriches the summary via `. + {last_checked: $ts}` (UTC `YYYY-MM-DDTHH:MM:SSZ` from `date -u`).

- Typical keys: `message_type` (`"summary"`), `num_errors` (num), `broken_packs` (str[] or `null`),
  `suggest_repair_index` (bool), `suggest_prune` (bool), plus added `last_checked` (str). Extra upstream keys pass
  through unchanged.
- Skipped on `exit 11` or when no `summary` object appears (`stdout` empty). On non-11 failure (or `exit 0` with
  `num_errors > 0`), both `/state` and `--output json` still emit when a `summary` exists.

### 4.6 `MQTT` Alert Payload

Non-retained on `${REPO_NOTIFY_MQTT_TOPIC}` (`_mqtt::on_alert`) when `REPO_MQTT_ENABLED="true"`, `REPO_NOTIFY_BACKENDS`
includes `mqtt`, and severity matches `REPO_NOTIFY_MQTT_SEVERITIES` (default `err`). Exact compact object (no
`severity` key): `{"title":"<str>","message":"<str>"}`.

## 5. Synology `synonotify` Payload

Argv `$2` to `synonotify DSMSupportFormCustomFailure <payload>` (`_notify::synology` -> `_notify::build_kv_json`) on
`err` alerts only. Exact compact object: `{"%SUBJECT%":"<str>","%CONTENT%":"<str>"}`.

## 6. `restic-fleet backup` Live `--json` Stream Handling

`restic-fleet backup` filters `restic backup --json` line-by-line in constant memory (`jq`) and never prints raw
`restic` JSON to `stdout`:

- Without `RESTIC_PROGRESS_FPS` or `--restic-verbose`: keeps only `type == "object" and .message_type == "summary"`;
  captures the last line.
- With positive numeric `RESTIC_PROGRESS_FPS` or CLI `--restic-verbose <1|2>` and quiet off
  (`_backup::run_with_progress`): routes `summary` (`S:`) to capture, formats `status` (`P:`) as `Progress: ...` on
  `stderr` only when `RESTIC_PROGRESS_FPS` is active (omitting `current_files`), and formats `verbose_status` (`V:`) as
  `verbose: ...` on `stderr` only when `--restic-verbose` is active.
- Drops `error` plus blank, malformed, primitive, and array lines in both modes, and drops `verbose_status` whenever
  `--restic-verbose` is unset or `-q` is active. `MQTT` `/stats` remains unchanged.
- `restic-fleet -v` / `--verbose` enables timestamped `[scope]` lines on `stderr` only; never forwarded to `restic`.

## 7. `restic-fleet units <subcmd> --output json`

One compact line on `stdout` (`src/lib/commands/units/manage.sh`), encoded via `POSIX` `awk` (`_units::json_escape`
escapes `\`, `"`, and control bytes `0x01..0x1f`; `_units::json_array` formats string arrays). When `--destdir` is set,
`unit_dir` is prefixed with `destdir`:

- `render` ([units-render.json](json-schemas/units-render.json)): `command:"render"`, `ok:true`, `backend:str`,
  `unit_dir:str`, `output_dir:str`, `rendered:int`, `files:str[]`.
- `install` ([units-install.json](json-schemas/units-install.json)): `command:"install"`, `ok:true`, `backend:str`,
  `unit_dir:str`, `manifest:str`, `destdir:str`, `changed:bool`, `installed:int`, `removed:int`, `unchanged:int`,
  `manifest_updated:bool`, `reloaded:bool`, `installed_files:str[]`, `removed_files:str[]`.
- `enable` / `disable` (live, [units-enable.json](json-schemas/units-enable.json)): `command`, `ok:true`,
  `backend:str`, `unit_dir:str`, `skipped:false`, `jobs:int` (`destdir`, `reason` omitted).
- `enable` / `disable` (`--destdir`, [units-enable-destdir.json](json-schemas/units-enable-destdir.json)): `command`,
  `ok:true`, `backend:str`, `unit_dir:str`, `destdir:str`, `skipped:true`, `reason:"destdir"`, `jobs:int`.
- `status` (live, [units-status.json](json-schemas/units-status.json)): `command:"status"`, `ok:bool`, `backend:str`,
  `unit_dir:str`, `skipped:false`, `jobs:int`, `exit_code:int`, `output:str` (`destdir`, `reason` omitted).
- `status` (`--destdir`, [units-status-destdir.json](json-schemas/units-status-destdir.json)): `command:"status"`,
  `ok:true`, `backend:str`, `unit_dir:str`, `destdir:str`, `skipped:true`, `reason:"destdir"`, `jobs:int`, `output:""`
  (`exit_code` omitted).
- `uninstall` ([units-uninstall.json](json-schemas/units-uninstall.json)): `command:"uninstall"`, `ok:true`,
  `backend:str`, `unit_dir:str`, `manifest:str`, `destdir:str`, `removed:int`, `manifest_removed:bool`, `reloaded:bool`,
  `removed_files:str[]`.
- `check` ([units-check.json](json-schemas/units-check.json)): `command:"check"`, `ok:bool`, `backend:str`,
  `unit_dir:str`, `manifest:str`, `unit_count:int`, `errors:str[]`.

## 8. Consumed Upstream JSON Inputs

- `_backup::run{,_with_progress}` <- `restic backup --json`: JSONL; keeps last `summary`, optional `status` /
  `verbose_status` (on `stderr` only).
- `_backup::run` <- `restic --no-lock snapshots --json`: JSON array or `null`; sorts by `.time`, takes last 2 IDs.
- `_backup::run` <- `restic --no-lock stats latest --json`: single JSON object; non-object fails closed.
- `_check::run_stream` <- `restic check --json`: JSONL or noisy text; keeps last `summary` object; non-`summary` lines
  stream to `stderr` only with `--restic-verbose` (schemas unchanged).
- `_stats::cmd` <- `restic --no-lock stats --mode raw-data --json`: strictly 1 JSON object; else fails closed.
- `_scheduler::extract_json_earliest` <- `systemctl [--user] list-timers --all --output=json --no-pager`: JSON array
  of `{unit, next}` (usec); non-array fails closed.
