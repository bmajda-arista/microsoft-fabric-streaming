# Presentation Brief: EOS Streaming Telemetry to Microsoft Fabric

## What We Built

A proof-of-concept demonstrating three distinct approaches to streaming network telemetry from an Arista EOS data center fabric to Microsoft Fabric (Real-Time Analytics), comparing their architecture, data formats, and trade-offs.

The lab runs on ContainerLab with 8 Arista cEOS-lab switches (2 spines, 4 L3 leaves with MLAG, 2 L2 leaves) managed by Arista AVD 6.5.0 (Infrastructure as Code). All three telemetry variants use the same fabric, same gNMI subscriptions, and stream to the same Microsoft Fabric workspace — making them directly comparable.

## The Three Approaches

### 1. Dial-In (Telegraf)

**Architecture:** An external Telegraf container connects to each switch on gNMI port 6030 (VRF MGMT) and subscribes to OpenConfig + EOS-native paths. Telegraf serializes the data into a flat JSON format (fields + tags) and publishes to a Kafka-compatible Fabric Eventstream endpoint.

**What worked well:**
- Straightforward setup — Telegraf's `inputs.gnmi` plugin is mature and well-documented
- Flat JSON format (one key-value per record) is easy to query in KQL
- Source identification is clean — each record has the switch's management IP as `source`
- Supports EOS-native paths (`/Sysdb/mlag/status`) for MLAG telemetry
- `outputs.kafka` with SASL_SSL to Event Hub works out of the box — `$$ConnectionString` escape for Telegraf's env var interpolation

**Key detail:** Telegraf uses `${ENV_VAR}` syntax in its config, resolved from a `.env` file loaded via docker-compose `env_file`. Secrets never touch git.

### 2. Dial-Out (gnmic tunnel-server)

**Architecture:** Each switch initiates a gRPC tunnel to an external gnmic tunnel-server container (static IP 172.16.1.200, port 57401). Once the tunnel is established, gnmic subscribes to paths over it. The switch identifies itself by serial number (configured via AVD: `target serial-number`).

**What worked well:**
- Demonstrates the reverse connectivity model — firewall/NAT friendly, switches dial out
- AVD 6.5 has full schema support for `grpc_tunnels` in `management_api_gnmi` (verified via avd-skill)
- All 8 switches auto-discovered by the tunnel server within seconds
- gnmic's Kafka output connected to Azure Event Hubs with auto-detection ("Connecting to Azure Event Hubs, forcing version to V1_0_0_0 for compatibility")

**Challenges:**
- **SASL username `$ConnectionString`**: gnmic interprets `$ConnectionString` as an environment variable (empty → SASL user empty → auth failure). Solved by setting `SASL_USER='$ConnectionString'` in `.env` and referencing `${SASL_USER}` in gnmic config
- **EOS-native paths don't work through gRPC tunnels**: `/Sysdb/mlag/status` fails with "path invalid: failed to access node Sysdb" — this is a known limitation of the gRPC tunnel transport. We removed the MLAG subscription from dial-out
- **gnmic doesn't support `${ENV_VAR}` interpolation in YAML config keys** (only in values), so secrets had to be hardcoded in `gnmic.yml` (file is gitignored, `gnmic.yml.example` committed as template)

### 3. On-Box (gnmic as EOS daemon)

**Architecture:** gnmic binary (linux-arm64, statically linked) runs as a native EOS daemon inside each switch. It connects to localhost:6030 (gNMI) within the MGMT VRF network namespace and exports directly to Kafka. No external collector container needed.

**What worked well:**
- AVD's `daemons` schema (`custom_structured_configuration_daemons`) generates clean EOS config: `daemon gnmic / exec ... / no shutdown`
- Binary delivery via ContainerLab `binds` to `/mnt/flash/` — simple and reproducible
- Shell wrapper script (`gnmic-wrapper.sh`) loads secrets from `/mnt/flash/gnmic.env` and exports them as OS environment variables — gnmic then resolves `${VAR}` in its YAML config
- Successfully connected to Kafka from inside the switch — "Successfully initialized new client" on all 8 nodes

**Challenges:**
- **VRF isolation**: gNMI listens in VRF MGMT, but EOS daemons run in the default VRF. `localhost:6030` was unreachable → connection refused. Solved with `exec /usr/sbin/ip netns exec ns-MGMT /mnt/flash/gnmic-wrapper.sh` — runs gnmic inside the MGMT network namespace
- **DNS resolution in VRF MGMT**: EOS uses dnsmasq on 127.0.0.1 (default VRF) for DNS. From ns-MGMT, this is unreachable → Kafka hostname couldn't be resolved. Solved by overriding `/etc/resolv.conf` with `8.8.8.8` in the wrapper script
- **EOS requires absolute paths in daemon exec**: `ip netns exec ...` failed with "ip is not an absolute path" — had to use `/usr/sbin/ip`
- **Node identification**: All 8 switches report `source: localhost:6030` in their data — indistinguishable in KQL. We attempted `--instance-name`, `add-target`, `target-template`, and `event-add-tag` in gnmic — none worked as expected (various config format mismatches, gnmic doesn't expand env vars in YAML map keys). This remains unresolved — left for future work
- **OpenTelemetry Collector was the original plan**: We initially wanted to run OTel Collector contrib as the on-box daemon. Downloaded the linux-arm64 binary (365MB). Discovery: the `gnmireceiver` in otelcol-contrib is an **empty skeleton** (added 2024-10, zero implementation — `Config` struct is empty, `Start()` returns nil). The `yanggrpcreceiver` exists but is Cisco-specific (dial-out, KV-GPB encoding). Pivoted to gnmic as the on-box binary instead

## What We Verified About Microsoft Fabric

- **No standalone Azure Event Hub was needed**: The thesis PoC used a Fabric Eventstream custom endpoint, not a standalone Event Hub Namespace. Evidence: auto-generated namespace name, `key_...` SAS key pattern, `.env.example` comments referencing "Fabric Eventstream: Source → Custom endpoint → Kafka → topic"
- **Eventstream custom endpoints are Kafka-compatible**: `*.servicebus.windows.net:9093`, SASL_SSL/PLAIN, `$ConnectionString` auth — identical protocol to standalone Event Hub. Telegraf and gnmic can't tell the difference
- **Direct ingestion vs Event processing**: Eventstream offers two destination modes. Direct ingestion (auto-schema) is simpler; Event processing requires explicit column mapping. Schema mismatches between gnmic JSON format and Eventhouse required using Direct ingestion
- **Trial limitation**: Fabric trial has 15 days — enough for the demo but not for long-term testing

## Data Format Comparison (Key Insight for the Talk)

The same gNMI subscription produces different JSON shapes depending on the collector:

**Telegraf (dial-in)** — flat, metric-oriented:
```json
{"fields": {"in-octets": 87402}, "name": "interface_counters", "tags": {"source": "172.16.1.11", "host": "telegraf-collector"}, "timestamp": 1796556104}
```

**gnmic (dial-out / on-box)** — hierarchical, gNMI-native:
```json
{"source": "SERIAL_NUMBER", "subscription-name": "interface_counters", "timestamp": 1796509553416504955, "time": "2026-12-05T22:25:53Z", "updates": [{"Path": "interfaces/interface[name=Ethernet1]/state/counters/in-octets", "values": {"...": 87402}}]}
```

Key differences: timestamp precision (seconds vs nanoseconds), structure (flat vs nested updates array), source identification (IP vs serial vs localhost), field naming. This matters for KQL queries — different tables need different parsing logic.

## Technology Decisions and Gotchas

1. **AVD `custom_structured_configuration_*` prefix** — the right way to inject eos_cli_config_gen keys (like `management_api_gnmi`, `daemons`) through eos_designs group_vars
2. **ContainerLab `binds`** at `kinds.arista_ceos` level apply to all cEOS nodes — perfect for shared config/binaries
3. **cEOS architecture is arm64** (on this OrbStack/Mac host) — all binaries must be linux-arm64
4. **gnmic `$$ConnectionString`** in docker-compose `.env` — double `$$` prevents docker-compose from interpolating the `$` as a variable
5. **Telegraf vs gnmic env var handling**: Telegraf natively resolves `${VAR}` from OS environment. gnmic resolves `${VAR}` in YAML values but not in YAML keys — and not at all unless the variable is in the OS environment (not just in the YAML file)
6. **avd-skill** (Arista's Claude Code skill for AVD) was used to verify schema correctness for `management_api_gnmi` with `grpc_tunnels` — confirmed the exact YAML structure and resulting EOS config from the Jinja2 template

## What Didn't Work / Remains Open

1. **On-box node identification** — `source: localhost:6030` for all 8 switches. Needs per-node configuration or a gnmic feature that reads the system hostname
2. **OTel Collector as on-box daemon** — gnmireceiver is a stub, no gNMI metrics receiver exists in the OTel ecosystem (as of Dec 2026)
3. **EOS-native paths via gRPC tunnel** — `/Sysdb/` paths are not accessible through the tunnel transport (dial-out limitation)
4. **Fabric Eventstream "Event processing" mode** — schema mismatch errors with gnmic JSON format; Direct ingestion works but loses the ability to transform data before KQL

## Numbers

- 8 cEOS switches, 6 gNMI subscription types per switch
- dial-in: ~6,000 records in first 2 minutes, ~42,000 after 1 hour
- dial-out: 8 tunnel connections established in <1 second
- on-box: gnmic binary 93MB (arm64), starts as daemon in ~2 seconds
- Telegraf image: 69MB, gnmic image: 29MB
