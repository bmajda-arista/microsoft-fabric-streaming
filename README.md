# EOS Streaming Telemetry to Microsoft Fabric

Three approaches to streaming network telemetry from Arista EOS to Microsoft Fabric (Eventhouse / KQL Database), built on top of an AVD 6.5 single-dc-l3ls fabric.

## Fabric Topology

```
                    +-----------+   +-----------+
                    | dc1-spine1|   | dc1-spine2|
                    | .11       |   | .12       |
                    +-----+-----+   +-----+-----+
                     /  |   \          /  |   \
                    /   |    \        /   |    \
         +---------+ +--+------+ +---+----+ +---------+
         |dc1-leaf1a| |dc1-leaf1b| |dc1-leaf2a| |dc1-leaf2b|
         |.101      | |.102      | |.103      | |.104      |
         +----+-----+ +----+-----+ +----+-----+ +----+-----+
              |             |           |             |
         +----+-----+ +----+-----+
         |dc1-leaf1c| |dc1-leaf2c|
         |.151      | |.152      |
         +-----------+ +-----------+

         Mgmt subnet: 172.16.1.0/24 (VRF MGMT)
         ContainerLab network: custom_mgmt
         AVD: 6.5.0 | cEOS: 4.36.2F | eBGP underlay + overlay
```

## Three Telemetry Approaches

### 1. Dial-In (`dial-in/`)

External collector connects TO each switch and subscribes to gNMI paths.

```
 Telegraf (Docker container)
    |
    |  gNMI subscribe (port 6030, VRF MGMT)
    |
    +-------> dc1-spine1
    +-------> dc1-spine2
    +-------> dc1-leaf1a       ---->  outputs.file (local JSON)
    +-------> dc1-leaf1b       ---->  outputs.kafka (Fabric Eventstream)
    +-------> dc1-leaf2a
    +-------> dc1-leaf2b
    +-------> dc1-leaf1c
    +-------> dc1-leaf2c

    Collector: Telegraf 1.33-alpine
    Network:   custom_mgmt (external Docker network)
    Config:    dial-in/telemetry/telegraf.conf
    Secrets:   dial-in/telemetry/.env
```

**Key files:**

| File | Purpose |
|------|---------|
| `dial-in/telemetry/telegraf.conf` | gNMI subscriptions + Kafka output |
| `dial-in/telemetry/docker-compose.yml` | Telegraf container on custom_mgmt network |
| `dial-in/telemetry/.env.example` | Template for secrets (EOS creds + Event Hub) |
| `dial-in/group_vars/FABRIC/fabric_variables.yml` | AVD: `custom_structured_configuration_management_api_gnmi` |

---

### 2. Dial-Out (`dial-out/`)

Each switch initiates a gRPC tunnel TO the collector. The collector subscribes over the tunnel.

```
 gnmic tunnel-server (Docker, IP 172.16.1.200)
    ^
    |  gRPC tunnel (port 57401, VRF MGMT)
    |
    +------- dc1-spine1  (serial: AECC1E...)
    +------- dc1-spine2  (serial: 91A7BE...)
    +------- dc1-leaf1a  (serial: 8CC12C...)      stdout (JSON)
    +------- dc1-leaf1b  (serial: 2FE551...)  --> + Kafka (Eventstream)
    +------- dc1-leaf2a  (serial: 7A8775...)
    +------- dc1-leaf2b  (serial: AFB41A...)
    +------- dc1-leaf1c  (serial: 650837...)
    +------- dc1-leaf2c  (serial: 1C5A87...)

    Collector: gnmic 0.50.0 (tunnel-server mode)
    Network:   custom_mgmt, static IP 172.16.1.200
    Config:    dial-out/telemetry/gnmic.yml (gitignored, contains secrets)
    Template:  dial-out/telemetry/gnmic.yml.example
```

**Key files:**

| File | Purpose |
|------|---------|
| `dial-out/telemetry/gnmic.yml.example` | gnmic tunnel-server config template |
| `dial-out/telemetry/docker-compose.yml` | gnmic container with static IP |
| `dial-out/telemetry/.env.example` | Template for secrets |
| `dial-out/group_vars/FABRIC/fabric_variables.yml` | AVD: `management_api_gnmi` with `grpc` + `grpc_tunnels` |

---

### 3. On-Box (`on-box/`)

gnmic runs as an EOS daemon inside each switch. No external collector needed.

```
 +---------------------------+
 | dc1-spine1                |
 |                           |
 |  daemon gnmic             |
 |    |                      |
 |    | gNMI localhost:6030   |
 |    v                      |
 |  gnmic subscribe          |-----> /mnt/flash/gnmic-output.json
 |    |                      |-----> Kafka (Fabric Eventstream)
 |    | VRF MGMT (ip netns)  |
 +---------------------------+

    x8 switches (each runs its own gnmic instance)

    Binary:  gnmic 0.50.0 linux-arm64 (bind-mounted to /mnt/flash/)
    Config:  on-box/clab/gnmic-onbox.yml (env vars from gnmic.env)
    Wrapper: on-box/clab/gnmic-wrapper.sh (loads .env, fixes DNS)
    Daemon:  /usr/sbin/ip netns exec ns-MGMT /mnt/flash/gnmic-wrapper.sh
```

**Key files:**

| File | Purpose |
|------|---------|
| `on-box/clab/gnmic-onbox.yml` | gnmic config with `${ENV_VAR}` references |
| `on-box/clab/gnmic-wrapper.sh` | Shell wrapper: loads env, fixes DNS, runs gnmic |
| `on-box/clab/gnmic.env.example` | Template for secrets |
| `on-box/clab/topology.clab.yml` | ContainerLab topology with binary bind-mounts |
| `on-box/group_vars/FABRIC/fabric_variables.yml` | AVD: `management_api_gnmi` + `daemons` (gnmic) |

---

## Comparison

| | **Dial-In** | **Dial-Out** | **On-Box** |
|---|---|---|---|
| Direction | Collector --> Switch | Switch --> Collector | Switch --> itself --> Cloud |
| Collector | Telegraf (external) | gnmic tunnel-server (external) | gnmic daemon (on switch) |
| Extra container | Yes | Yes | No |
| EOS config | `transport grpc MGMT` | `transport grpc MGMT` + `grpc-tunnel` | `transport grpc MGMT` + `daemon gnmic` |
| Source ID in data | IP address (172.16.1.x) | Serial number | localhost:6030 |
| Data format | Telegraf JSON (flat: fields + tags) | gnmic JSON (updates array) | gnmic JSON (updates array) |
| MLAG (EOS-native paths) | Yes | No (gRPC tunnel limitation) | Yes |
| NAT/firewall friendly | No (needs inbound :6030) | Yes (switch initiates) | Yes (outbound only) |

## Data Flow to Microsoft Fabric

```
 EOS (gNMI)
    |
    v
 Collector (Telegraf / gnmic / on-box gnmic)
    |
    | Kafka protocol (SASL_SSL, port 9093)
    v
 Fabric Eventstream (custom endpoint, Kafka-compatible)
    |
    v
 Eventhouse (KQL Database)
    |
    v
 Real-Time Dashboard / KQL Queries
```

Each variant has its own Eventstream in the `ndl-thesis-poc` workspace:

| Variant | Eventstream | Eventhouse |
|---------|-------------|------------|
| dial-in | `es-network-telemetry` | `eh-network-telemetry` |
| dial-out | `es-dial-out` | `eh-network-telemetry` |
| on-box | `es-on-box` | `eh-network-telemetry` |

## gNMI Subscriptions

All three variants collect the same telemetry paths:

| Subscription | Path | Mode |
|---|---|---|
| Interface counters | `/interfaces/interface/state/counters` | SAMPLE 30s |
| Interface oper-status | `/interfaces/interface/state/oper-status` | ON_CHANGE |
| BGP neighbors | `/network-instances/.../bgp/neighbors/neighbor/state` | ON_CHANGE |
| System memory | `/system/memory/state` | SAMPLE 30s |
| System CPU | `/system/cpus/cpu/state` | SAMPLE 30s |
| MLAG status | `/Sysdb/mlag/status` (EOS-native) | ON_CHANGE |

## Quick Start

### Prerequisites

- Docker + ContainerLab
- cEOS image tagged as `ceos:latest`
- AVD 6.5.0 installed at `~/avd-versions/6.5.0/`
- gnmic binary (for on-box): download `gnmic_0.50.0_Linux_aarch64.tar.gz` from [github.com/openconfig/gnmic/releases](https://github.com/openconfig/gnmic/releases) and place at `on-box/clab/gnmic`

### Commands

```bash
# Build AVD configs
make build-dial-in
make build-dial-out
make build-on-box

# Start/stop ContainerLab
make start-dial-in    # or start-dial-out, start-on-box
make stop-dial-in     # or stop-dial-out, stop-on-box

# Deploy configs to switches
source ~/avd-versions/6.5.0/.venv/bin/activate
cd dial-in && ansible-playbook deploy.yml

# Start collectors (dial-in / dial-out only)
cd dial-in/telemetry && docker compose up -d
cd dial-out/telemetry && docker compose up -d
```

### Secrets Setup

Each variant needs secrets in a `.env` file (gitignored):

**dial-in** (`dial-in/telemetry/.env`):
```
EOS_USERNAME=arista
EOS_PASSWORD=arista
EVENTHUB_BOOTSTRAP_SERVER=<namespace>.servicebus.windows.net:9093
EVENTHUB_TOPIC=<event-hub-name>
EVENTHUB_CONNECTION_STRING=<connection-string-primary-key>
```

**dial-out** (`dial-out/telemetry/gnmic.yml` — copy from `gnmic.yml.example`, fill Kafka section with real values)

**on-box** (`on-box/clab/gnmic.env` — copy from `gnmic.env.example`):
```
EVENTHUB_BOOTSTRAP_SERVER=<namespace>.servicebus.windows.net:9093
EVENTHUB_TOPIC=<event-hub-name>
SASL_USER='$ConnectionString'
EVENTHUB_CONNECTION_STRING='<connection-string-primary-key>'
```

## Project Structure

```
microsoft-fabric-streaming/
+-- Makefile                    # build/start/stop targets for all variants
+-- AGENT_BRIEF.md              # project specification and phases
+-- README.md                   # this file
|
+-- dial-in/                    # Variant 1: Telegraf gNMI dial-in
|   +-- ansible.cfg
|   +-- inventory.yml
|   +-- build.yml / deploy.yml
|   +-- group_vars/FABRIC/      # AVD: gNMI config
|   +-- intended/configs/       # generated EOS configs
|   +-- clab/topology.clab.yml
|   +-- telemetry/
|       +-- telegraf.conf
|       +-- docker-compose.yml
|       +-- .env.example
|
+-- dial-out/                   # Variant 2: gnmic gRPC tunnel dial-out
|   +-- (same AVD structure)
|   +-- telemetry/
|       +-- gnmic.yml.example
|       +-- docker-compose.yml
|       +-- .env.example
|
+-- on-box/                     # Variant 3: gnmic EOS daemon
    +-- (same AVD structure)
    +-- clab/
        +-- gnmic-onbox.yml     # gnmic config with ${ENV_VAR} refs
        +-- gnmic-wrapper.sh    # loads env, fixes DNS, runs gnmic
        +-- gnmic.env.example
        +-- topology.clab.yml   # extra binds: gnmic binary + config
```

## Technology Stack

| Component | Version | Role |
|---|---|---|
| Arista AVD | 6.5.0 | Network config generation (IaC) |
| Arista cEOS-lab | 4.36.2F | Virtual switch (ContainerLab) |
| ContainerLab | 0.79.0 | Lab orchestration |
| Telegraf | 1.33-alpine | gNMI collector (dial-in) |
| gnmic | 0.50.0 | gNMI collector (dial-out + on-box) |
| Microsoft Fabric | Eventstream + Eventhouse | Cloud analytics platform |
| Ansible | core 2.21.7 | Automation (AVD playbooks) |
