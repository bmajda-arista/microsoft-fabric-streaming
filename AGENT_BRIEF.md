# Agent brief: EOS streaming telemetry → Azure (Network Data Lake PoC on AVD 6.5)

## 1. What this project is (read first)

This lab rebuilds the Proof-of-Concept from my postgraduate thesis
("Observability platform architecture based on the Network Data Lake concept and Azure AI").
The thesis showed that an **open Network Data Lake (NDL)** can be built on Microsoft Azure / Fabric
and fed with streaming telemetry from Arista EOS, as a flexible complement to CloudVision.

The original lab was AVD 5.7, `l3ls-evpn`, 6 cEOS nodes, mgmt 172.16.100.0/24
(repo: `bamaconsulting/arista-lab-ceos`). **This rebuild uses AVD 6.5 and the official
`single-dc-l3ls` example, which is already deployed and running.** Your job is to add the
telemetry pipeline on top of it, not to rebuild the fabric.

The end result will be demoed in a 30-min technical talk to Arista engineers, focused on
telemetry **as data**: data shapes, encodings, transport, storage, querying. Optimise for a
pipeline that is clean, reproducible, and easy to explain/demo — not for production scale.

### Terminology (do not mix these up in code comments, docs, or commit messages)
- **NetDB**: the per-device EOS state database (source of all telemetry)
- **NetDL™**: Arista's commercial data lake inside CloudVision
- **NDL**: the open architectural pattern this project implements

## 2. Target data flow

```
EOS (NetDB) ──gNMI/gRPC :6030, VRF MGMT──▶ Telegraf (collector, Docker)
   │  OpenConfig + EOS-native paths             │  inputs.gnmi → metric model → JSON
   │  SAMPLE 30s + ON_CHANGE                     ▼
   │                                  Azure Event Hub (Kafka-compatible endpoint :9093, SASL_SSL/PLAIN)
   │                                             ▼
   │                                  Fabric Eventstream → Eventhouse (KQL DB) → OneLake (Delta Parquet)
   │                                             ▼
   └───────────────────────────────▶  Real-Time Dashboard / KQL queries
```

Key architectural fact: **EOS cannot send telemetry directly to Event Hub.** gNMI (gRPC/Protobuf,
YANG paths) and the Kafka protocol are incompatible, and no managed Azure/GCP service ingests gNMI
natively. Telegraf is the mandatory translation layer. Don't try to remove it.

## 3. The fabric you are working with (verify, don't assume)

Default `single-dc-l3ls` example values (the user may have changed them):

| Node | Role | Mgmt IP (example default) |
|---|---|---|
| dc1-spine1 / dc1-spine2 | spine | 172.16.1.11 / .12 |
| dc1-leaf1a / dc1-leaf1b | L3 leaf (MLAG pair) | 172.16.1.101 / .102 |
| dc1-leaf2a / dc1-leaf2b | L3 leaf (MLAG pair) | 172.16.1.103 / .104 |
| dc1-leaf1c / dc1-leaf2c | L2 leaf | 172.16.1.151 / .152 |

Groups: `FABRIC` > `DC1` > `DC1_SPINES`, `DC1_L3_LEAVES`, `DC1_L2_LEAVES`. Mgmt VRF: `MGMT`.

**Phase 0: discovery (do this before changing anything), and report back:**
1. Locate the project dir, `inventory.yml`, `group_vars/`, playbooks (`build.yml`/`deploy.yml` or equivalent),
   and the containerlab topology file. Confirm AVD version (`ansible-galaxy collection list arista.avd`).
2. Confirm real node names, mgmt IPs, mgmt subnet, and the containerlab mgmt Docker network name.
   Note: cEOS uses `Management0`, the example's docs assume vEOS `Management1`; check what the deployed config uses.
3. Confirm reachability from the host: eAPI (https) and later gNMI :6030 to every node.
4. Check whether the old repo's `telemetry/` directory is available locally to reuse (Telegraf config,
   docker-compose, `.env.example`, validation playbooks). Reuse > rewrite, but adapt to new names/IPs.
5. Summarise findings and the plan; wait for my confirmation before Phase 1.

## 4. Phases

### Phase 1: enable gNMI on EOS via AVD (not by hand)
- AVD 6.x splits the data models into "AVD Design" (eos_designs) and "EOS Config" (eos_cli_config_gen).
  gNMI is an EOS Config key, so inject it via `custom_structured_configuration` in `group_vars/FABRIC.yml`
  (or the equivalent in the user's layout). Check the AVD 6.5 schema docs for the exact key names.
- Intent:
  ```yaml
  management_api_gnmi:
    provider: eos-native        # needed for EOS-native /Sysdb/ paths (MLAG) besides OpenConfig
    transport:
      grpc:
        - name: default
          vrf: MGMT             # default port 6030
  ```
- Run build → review the diff in `intended/configs/` → deploy (same playbooks the example uses).
- Verify on each node: `show management api gnmi` (enabled, port 6030, VRF MGMT).
- Verify from host with `gnmic` (`capabilities`, then a `get` and a short `subscribe` on interface counters).
- TerminAttr is **not** required (no CloudVision in this lab). Do not add it unless I ask.

### Phase 2: collector (Telegraf) with a local sink first
- Docker Compose service, pinned Telegraf version (thesis used 1.33-alpine; newer stable is fine, pin it).
- Attach it to the containerlab mgmt network so it reaches 172.16.1.0/24 directly.
- `inputs.gnmi`, all fabric nodes on :6030, credentials from env vars. Subscriptions:
  - `/interfaces/interface/state/counters` (OpenConfig), SAMPLE 30s
  - `/interfaces/interface/state/oper-status`, ON_CHANGE
  - BGP neighbor state (OpenConfig network-instances/protocols/bgp/neighbors), ON_CHANGE
  - system CPU / memory (OpenConfig `/system/...`), SAMPLE 30s
  - MLAG via EOS-native `/Sysdb/` path (leaves only), ON_CHANGE
- **First output: `outputs.file` to stdout (JSON).** Prove the data is correct locally before touching Azure.
- Optional (good for offline demos): a local Kafka-compatible broker (e.g. Redpanda) as a second sink,
  so the talk can show the Kafka hop even without Internet.

### Phase 3: Azure / Fabric sink
- **Do not create, modify, or delete any cloud resources yourself.** I create the Event Hub namespace,
  Event Hub, and Fabric workspace. You prepare config, scripts, and step-by-step instructions.
- `outputs.kafka`: broker `<namespace>.servicebus.windows.net:9093`, topic = Event Hub name,
  SASL_SSL + PLAIN, username is the literal string `$ConnectionString`, password = connection string,
  `data_format = "json"`. Check current Telegraf docs for the exact TLS/SASL option names.
- Secrets only in `telemetry/.env` (gitignored). Commit `telemetry/.env.example` with placeholders.
- Prepare KQL: table + JSON ingestion mapping for Telegraf records, plus the demo queries (see §6).

### Phase 4: validation
- An idempotent validation playbook/script that checks: gNMI enabled on all nodes, Telegraf up,
  no gNMI errors in Telegraf logs, messages arriving (local sink count / Event Hub metrics).
- Test scenarios for the talk (scripted, repeatable):
  1. `shutdown`/`no shutdown` on a fabric link → oper-status on-change event visible end-to-end
  2. BGP session reset → `session_state` change visible
  3. End-to-end latency: device timestamp vs KQL `ingestion_time()` (p50/p95)
  4. Sample interval 30s → 5s → 1s: message rate and payload volume
  5. Cut the collector's Internet egress for ~5 min → does Telegraf buffer and backfill (`metric_buffer_limit`)?

### Phase 5 (later, only when I ask)
- gNMI **dial-out** (EOS gRPC tunnel) with a tunnel-server collector (e.g. gnmic), side by side with dial-in.
- CVaaS → Fabric export via CloudVision APIs.

## 5. Known gotchas from the original PoC (expensive to relearn)
- In docker-compose, write `$$ConnectionString` so Compose doesn't interpolate it.
- Each Telegraf JSON record has exactly one key/value in `fields`; in KQL the column is `dynamic`
  → use `parse_json(tostring(fields))` for reliable access.
- On-change data (BGP `session_state`, oper-status) has no periodic samples. Dashboard queries must not
  filter on a time window; use `arg_max(timestamp, *)` over full history per key.
- Azure Synapse Data Explorer is retired (Oct 2025). Use Fabric Eventhouse, never the Synapse variant.
- Wording in docs: Event Hub exposes "an Apache Kafka protocol-compatible endpoint". Kafka is a platform, not a protocol.
- Outbound :9093 may be blocked on some networks; check before blaming Telegraf.

## 6. KQL needed for the demo
- Interface throughput: counters → rate with counter-reset handling, per device/interface
- Current BGP state per neighbor (`arg_max`)
- CPU / memory per device
- Data volume / record count per measurement (supports the "telemetry as data" part of the talk)
- E2E latency distribution (test scenario 3)

## 7. Ground rules
- Work on a git branch; small commits with clear messages. Never commit secrets.
- Ask before: destroying/redeploying the containerlab topology, changing fabric design variables
  (anything beyond the gNMI/telemetry additions), or any cloud action.
- Every change to EOS config goes through AVD (build → review → deploy), never ad-hoc CLI,
  except read-only `show` commands for verification.
- After each phase: short summary of what changed, how it was verified, and what's next.
- Keep a `telemetry/README.md` up to date. It doubles as speaker notes for the talk, so explain
  *why* (data shapes, encodings, modes), not just *how*.

## 8. Definition of done
- gNMI enabled on all fabric nodes via AVD and verified with gnmic.
- Telegraf streams all subscriptions; local JSON sink shows correct data.
- Same data lands in Event Hub → Eventhouse; demo KQL queries return sensible results.
- Validation script passes; the 5 test scenarios are scripted and reproducible.
- README documents the architecture, data flow, and how to run each demo.
