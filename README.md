# ANX asset-node IPC (Linux)

GitHub-ready Docker Compose example for running **one** [anx-assets-node](https://github.com/assetsnexus) instance on a Linux industrial PC or Raspberry Pi, next to OEM hardware or a custom control app (Node-RED, etc.).

**Topology: one asset per IPC.** For 3+ assets of different blueprint types, clone this directory (or run the same steps) on each machine. Several `anx-assets-node` processes on one host are unsupported here (USB watcher takes the first init folder; BLE can only advertise one `ANX-NEW` per adapter).

**Mode: solo asset (default).** `./up.sh` sets `OPERATION_MODE=single_asset`. `prepare.sh` writes `data/config/general.yml` with `mode: SingleAsset` (it rewrites a lowercase `single_asset` if that is what is on disk). `assetsRegistry.enabled: true` in the pairing file means this node registers with a registry. This process is a registry only when `regionNode.assetsRegistryId` is set. That is not what this example starts. See [Region, registry, and advertised endpoints](#region-registry-and-advertised-endpoints).

Windows is untested.

## Ship (one command)

OEM state, no env edits: **single-asset** node, databases, Mosquitto, and **anx-inference** (Mongo, Redis, MinIO, JWT, local trust token filled by `./up.sh`). Services are running and **waiting for pairing**.

```bash
git clone https://github.com/assetsnexus/nexus-asset-example-docker-dev.git
cd nexus-asset-example-docker-dev
./up.sh
```

Then start the robot sidecar (`./up.sh` in [asset-demo-pirobot-sidecar](https://github.com/assetsnexus/nexus-asset-pirobot-sidecar)), then pair with **one** of the four methods below.

`./up.sh` writes `.env` from the example when it is missing, generates secrets, starts the stack, and exits only after every service is up (a one-shot init that exits 0 is fine). `./up.sh -r` runs `docker compose down` first, which removes containers and networks and keeps `./data` and `./volumes`. Defaults are `OPERATION_MODE=single_asset` and profiles `registry-db,oem,inference`. Lab dashboards stay off unless you add `observe`.

`./down.sh` stops the containers. It does not delete `./data` or `./volumes`. A `-v` argument is ignored.

**Full Edge AI** (asset node + Mongo/Redis + on-device `anx-inference` sidecar):

```bash
./prepare.sh --with-inference
docker compose -f docker-compose.yml -f docker-compose.inference.yml up -d
```

Then register the asset with **one** of the four init paths below.

Pulls `eu1.dockerreg.sdk.assetsnexus.org/anx.asset.node:latest` (multi-arch amd64/arm64). That tag must be built from an asset-node tree that includes the `asset-jobs` crate (in-process lifecycle loop and `/api/asset-jobs/*`). This example does not vendor that source. Do **not** set `DOCKER_DEFAULT_PLATFORM` unless you are cross-deploying — forcing `linux/amd64` on a Pi causes `exec format error`.

Edge AI pulls `eu1.dockerreg.sdk.assetsnexus.org/nexus/inference/anx.inference.backend:0.1.3` (`ANX_INFERENCE_IMAGE` / `ANX_INFERENCE_TAG` in `.env`, which is what Compose substitutes). `.env.inference` is only the container environment.

## Kiosk display (host-side browser)

A blueprint can declare `displays` (which output, `main`/`smallest`/`mirror`, borderless, chat). The node serves that UI at `/kiosk/<output>` on the internal port; the **browser runs on the host** because the container has no browser or X11.

`./up.sh` asks once whether this host should show the kiosk UI and remembers the answer in `.env` (`ANX_KIOSK_ENABLED`). Re-ask with the current value as the default:

```bash
./up.sh -K          # or --reconfigure
```

When enabled, `./up.sh` runs `./kiosk.sh --install`, which:

- installs `chromium` (and `cage`, `xdotool`, `wmctrl`, `libnss3-tools` when available),
- generates a self-signed certificate for `localhost`/`127.0.0.1` and adds its CA to the OS trust store (and the user's NSS DB), so the browser accepts HTTPS without a warning,
- installs and starts `anx-kiosk.service` (systemd, `Restart=always`), so the UI comes up on boot and restarts if it is closed,
- sets `ANX_KIOSK_HOST_LAUNCH=1` so the container does not try to spawn a browser itself.

The supervisor finds the active graphical session (X11 or Wayland) and launches the browser there full-screen on the output the blueprint selected. It follows the dev-bar **Windowed** / **Move display** controls through `/kiosk/outputs` (the OS window is resized/moved, not reloaded).

```bash
./kiosk.sh --status      # unit + browser + node display state
./kiosk.sh --verify      # unit, CA trust, HTTPS, display, browser (exit 1 on failure)
./kiosk.sh --once        # launch once in the current session (no autostart)
./kiosk.sh --uninstall   # stop the unit and remove the trusted CA
```

HTTPS is on by default (`ANX_KIOSK_HTTPS=true`, port `ANX_KIOSK_HTTPS_PORT=28443`). Set `ANX_KIOSK_HTTPS=false` to serve the kiosk over plain loopback HTTP instead.

**Pairing:** the node's REST API is HTTPS on `SERVER_PORT` (28480) with a self-signed loopback cert. Use `./pair.sh '<pairing-link-or-token>'` (prompts if omitted) or `curl -k -sS -X POST https://127.0.0.1:28480/command/anx.asset.pairing.redeem ...`.

**Restarting:** use `./restart.sh` (or `./up.sh`) instead of `docker restart`. `docker restart` reuses the last generated `docker-compose.devices.yml`, which can reference a device that moved (ttyACM numbering swaps across reboots) and then fails with `no such file or directory`.

## Which containers are required vs optional

| Service | Profile | Production? | Notes |
|---------|---------|-------------|--------|
| `anx-assets-node` | *(always)* | **Required** | The asset runtime |
| VictoriaMetrics | *(always)* | **Required** | Local metrics buffer / flush target for the node |
| `anx-bridge-os` | *(always)* | **Required for network/BT contracts** | Privileged OS bridge (Wi-Fi/BT, network contracts, host actions). Runs on the host network, token-authenticated. Disable with `ANX_BRIDGE_OS_DISABLED=1` (see below) |
| Postgres, MongoDB, Redis | `registry-db` | Optional | Safe to omit on small boxes today (node does not require live DB clients at startup). Keep when you want the same data stores as a full portal ZIP, or to share Mongo/Redis with a future inference sidecar |
| Mosquitto (MQTT) | `oem` | Optional | Broker for OEM / plant integrations |
| Node-RED | `oem` | Optional | Prototype / site business logic as a **consumer** of the asset API — not required by the node |
| Grafana | `observe` | **Dev only** | Local dashboards. Production assets use Nexus APIs and **portal** dashboards |
| Prometheus + node-exporter | `observe` | **Dev only** | Scrapes the node `/metrics` endpoint for local Grafana. Not needed in production (same: portal / Nexus) |
| Loki | `logs` | **Dev only** | Local log aggregation. Not required on production assets |
| `anx-inference` | `inference` | Optional (Edge AI) | On-device asset_edge sidecar. Needs `registry-db`. Start via `./prepare.sh --with-inference` |

**Production tip:** run with `COMPOSE_PROFILES=registry-db` (or empty) — omit `observe` and `logs`. Add `oem` only if you need MQTT and/or Node-RED on the box. For Edge AI without lab dashboards: `COMPOSE_PROFILES=registry-db,inference`.

Default in `.env.example` includes `observe` for a convenient lab/dev box:

```bash
COMPOSE_PROFILES=registry-db,observe
```

Minimal / production-lean:

```bash
# in .env
COMPOSE_PROFILES=registry-db
# or COMPOSE_PROFILES= for node + VictoriaMetrics only
./prepare.sh
docker compose up -d
```

`prepare.sh` writes `data/config/database.yaml` with `enabled: true` only for profiles that will run.

## Privileged OS bridge (`anx-bridge-os`)

The bridge is the **only** privileged component; `anx-assets-node` stays
unprivileged and reaches the bridge over TCP with a shared token. It is included
by default (image `eu1.dockerreg.sdk.assetsnexus.org/anx.asset.bridge.os`).

- **Disable it** (e.g. a node with no network/BT contracts): set
  `ANX_BRIDGE_OS_DISABLED=1` in `.env` before `./prepare.sh`, or remove the
  `anx-bridge-os` service from `docker-compose.yml`. The node then runs without
  the bridge (network commands answer `BRIDGE_UNAVAILABLE`).
- **Capabilities** — the node gates bridge commands by capability. Set
  `ANX_BRIDGE_OS_CAPABILITIES` (default `bridge_network,bridge_os_system`).
  `bridge_network` covers Wi-Fi/BT/network contracts; `bridge_os_system` is the
  read-only `os.system` diagnosis.
- **Whitelist / blacklist** — the bridge only serves commands on its whitelisted
  modules (see `asset-bridge-os` `config/whitelist.example.json`). To restrict a
  deployment, edit `data/bridge/bridge.json` (`whitelistPath`) and the whitelist
  file; the bridge refuses anything outside it. The node's capability gate is the
  first layer, the bridge whitelist the second.
- **Production hardening** — the container config is dev-mode (no mTLS) but
  token-authenticated. For a hardened host install use the unix socket + mTLS +
  whitelist from the bridge's `deploy/` (systemd unit + AppArmor).
- **Self-build** — see `asset-bridge-os` (GitHub
  `https://github.com/assetsnexus/asset-bridge-os`); set `ANX_BRIDGE_OS_IMAGE`
  to your built image.

## Four init options

After `docker compose up -d`, the node logs `awaiting provisioning` until it has a `region-registration.yaml` with an asset (or registry) id.

### 1. Manual compose / portal ZIP

1. In the ANX portal, create a prototype and download the **manual compose** (or generic) setup ZIP.
2. On the IPC:

   ```bash
   ./prepare.sh
   ./import-asset.sh /path/to/portal-setup.zip
   docker compose up -d
   ```

`import-asset.sh` copies config/certs into `./data`, merges non-secret `.env` keys (e.g. `SINGLE_ASSET_DIR`), and may write `docker-compose.override.yml` for host network / device binds. It **refuses** a second different asset id on the same IPC and **refuses** an unrecognisable ZIP.

### 2. USB

1. Start the stack (`./prepare.sh && docker compose up -d`) so the USB watcher is active.
2. From the portal, download the **USB** registration package for this prototype.
3. Copy `anx-asset-init-<assetId>/` **or** `anx-asset-init-<assetId>.zip` to the **root** of a USB stick mounted at `ANX_USB_ASSET_INIT_ROOT` (default `/media/usb`).
4. Wait for `registration_result.json` (folder) or `*.registration_result.json` (beside the zip) with success, then confirm **online** in the portal.

`prepare.sh` prints whether the USB path exists.

### 3. Bluetooth (ANX app)

1. Host must run `bluetoothd`; adapter at `/sys/class/bluetooth/hci0`. Compose mounts `/run/dbus`; `./up.sh` mounts `/dev/rfkill` when the host exposes it.
2. `./prepare.sh` reports BLE readiness.
3. `docker compose up -d` — node advertises **`ANX-NEW`** until registered, then **`ANX-<code>`**.
4. Pair and provision from the ANX mobile app (blueprint must allow BLE / `bleApp`).

If BLE hardware or D-Bus is missing, the node keeps USB, manual, and pairing-link paths working.

### 4. Pairing link (one-time URL + token)

Use when the stack is already up (`./prepare.sh && docker compose up -d`) and you can reach the region over the network (no USB stick / no BLE).

1. In the portal setup wizard → **Pairing link**. Choose **primary** or **secondary** (forced **primary** if this is the first edge node for the asset). Default expiry **2 hours** (max **48 hours**). Create the link and copy the token (shown once) plus one redeem URL.
2. On the IPC, redeem against the **local** asset-node command port (`SERVER_PORT`, default **28480**). Pick **one** registry redeem URL per curl (wizard lists assets-registry HTTPS origins — not region hosts — do not spam health checks; re-run with another listed URL only if the first fails):

```bash
curl -sS -X POST http://127.0.0.1:28480/command/anx.asset.pairing.redeem \
  -H 'content-type: application/json' \
  -d '{"command":"anx.asset.pairing.redeem","payload":{"url":"https://REGISTRY_URL/api/public/asset-pairing/redeem","token":"TOKEN","role":"primary"}}'
```

Replace `REGISTRY_URL` with one **public HTTPS origin** of the assets registry from the wizard (the origin only, then `/api/public/asset-pairing/redeem`). That origin is the registry `publicEndpoints` URL, not the registry process REST listen port and not a region host. Replace `TOKEN` with the one-time secret. Use `"role":"secondary"` only when pairing an HA replica after a primary already exists.

If the registry HTTPS certificate is signed by your own CA, copy that PEM to `data/certs/registry-ca.crt` and add optional `caFile` (path inside the container). Pass `caPem` instead when you want the PEM inline. Use one of the two, not both. On success the node stores it as `data/certs/custom-ca.crt` and points `assetsRegistry.caCert` at that file. To skip verification instead, add `"ignoreSslErrors":true`. That is stored as `assetsRegistry.ignoreSslErrors` for later registry calls. See the anx-assets-node README section **Custom CAs**.

```bash
curl -sS -X POST http://127.0.0.1:28480/command/anx.asset.pairing.redeem \
  -H 'content-type: application/json' \
  -d '{"command":"anx.asset.pairing.redeem","payload":{"url":"https://REGISTRY_URL/api/public/asset-pairing/redeem","token":"TOKEN","role":"primary","caFile":"/app/local_data/certs/registry-ca.crt"}}'
```

The node pulls the **full init bundle** (same writer as USB/BLE: `region-registration.yaml`, `general.yml`, `certs/region-ca.crt`) then the normal registration loop runs. The token is sent to the region (Authorization header), not used as a local admin password. Links are **one-time**; expired or reused tokens are rejected.

## GitHub edge example: nexus-asset-example-docker-dev

Public mirror: [assetsnexus/nexus-asset-example-docker-dev](https://github.com/assetsnexus/nexus-asset-example-docker-dev).  
In this workspace the same tree is `anx-public-examples/asset-node-ipc-docker` (same `prepare.sh` / `import-asset.sh` / compose layout).

Copy-paste start as an edge node:

```bash
git clone https://github.com/assetsnexus/nexus-asset-example-docker-dev.git
cd nexus-asset-example-docker-dev
./up.sh
```

`prepare.sh` is the init shell script that writes local secrets and readiness checks (including whether the USB path / BLE adapter exist). Then pair with **one** of the four options above.

**Pairing-link example** (after portal create; substitute real values):

```bash
# REGISTRY_URL: public HTTPS origin of the assets registry from the portal
# (not a region host, not the registry process listen port)
# TOKEN: one-time secret shown once at link creation
curl -sS -X POST http://127.0.0.1:28480/command/anx.asset.pairing.redeem \
  -H 'content-type: application/json' \
  -d '{"command":"anx.asset.pairing.redeem","payload":{"url":"https://REGISTRY_URL/api/public/asset-pairing/redeem","token":"TOKEN","role":"primary"}}'
```

If that URL fails, re-run the same curl with another registry alternative listed in the portal (do not invent URLs or use region public URLs). Role `primary` is required for the first edge node; use `secondary` only for an additional replica. Add `"caFile":"/app/local_data/certs/registry-ca.crt"` when the registry certificate is signed by a CA you placed in `data/certs/`.

## Region, registry, and advertised endpoints

Pairing writes `data/config/region-registration.yaml`. Day to day you do not type a region URL. The portal ZIP, the USB init folder, and Bluetooth provisioning all carry the same list. Placeholders below are documentation only. Do not commit real hostnames, tokens, or certificates.

### Where this solo node connects

`regionNode.assetId` is this asset. A solo file has no `regionNode.assetsRegistryId`.

`regionNode.endpoints` is every public origin of the region: the region node’s `publicEndpoints`, plus `publicUrl` and `alternativeUrls`.

`assetsRegistry.enabled: true` means “register with a registry”. It does not mean this process is the registry. `assetsRegistry.endpoints` is every registry `publicEndpoints` entry plus every **enabled** `endpointConfigs` URL (the public HTTPS origin and intranet URLs). The pairing redeem URL is one of those public HTTPS origins. A box that must point at an intranet registry and an online region at the same time is the exception: edit those two lists after import. Leave them alone after a normal pair.

The node picks the lowest-latency origin that answers `GET /health`. While that origin stays up, it probes the full list **once every 5 minutes** (`endpointProbeIntervalSec`, default 300). Heartbeats (60s) go only to the winner and do not fan out. If the winner fails, it probes immediately and fails over. A URL that appears only inside a health response is used when its certificate chains to `caCert` (`../certs/region-ca.crt` from the pairing bundle). Health JSON cannot send the node to an arbitrary host.

### Point an edge at a local registry and region

A normal pair points the node at the registry and region that issued the pairing bundle. To make a box use a **local** registry and region (for example a dev stack on the LAN) while still falling back to the paired origins when they are offline, edit the two endpoint lists in `data/config/region-registration.yaml` after import:

```yaml
assetsRegistry:
  endpoints:
    - host: registry.lan.example
      port: 8443
      tls: true
      mode: rest
    # ... paired origins stay below as fallback ...

regionNode:
  endpoints:
    - host: region.lan.example
      port: 3005
      tls: true
      mode: rest
    # ... paired origins stay below as fallback ...
```

Keep the asset's own `assetId`, `registrationCode`, and `assetToken` — only add origins. Use the LAN hostname or IP the edge can actually reach; `ignoreSslErrors: true` (already set by pairing) accepts a self-signed local certificate. The file is read at startup, so restart the node after editing (`docker compose restart anx-assets-node`).

The endpoint picker then probes each REST origin's `GET /health`, uses the lowest-latency one, re-sweeps every `endpointProbeIntervalSec` (default 300s), and fails over immediately if the winner drops. So the local origins are used while they answer, and the paired origins take over when they do not.

The credentials must be valid for the registry/region you point at. If the local registry does not know this `assetId`, re-pair instead of editing the file.

### What this solo node advertises

Register and heartbeat send `endpointUrls` for enabled `rest`, `grpc`, and `websocket` rows in `data/config/endpoints.yaml`. The portal ZIP, USB init, and pairing write that file. When it is absent, the node synthesizes the same names from `general.yml` listen ports. `internal`, `prometheus`, and `bluetooth` are not advertised.

The host clients see, in order:

1. `publicHost` on that row, when set (the public name).
2. Otherwise `host`, when it is not a bind-all address.
3. Otherwise the machine hostname (the usual intranet name).

`0.0.0.0` is never advertised. The node does not invent `localhost`. The scheme follows `ssl.enabled`. The port in the advertised URL is the listen port on that row (REST is `SERVER_PORT`, default **28480**). `publicHost` is a hostname, not a URL, so a TLS gateway on 443 is not implied by the listen port.

Leave `publicHost` unset to advertise the IPC hostname on the LAN. Set it when clients should use a public name. This sketch is not loaded by `./up.sh`; pairing overwrites `endpoints.yaml`:

```yaml
endpoints:
  - name: rest
    enabled: true
    host: "0.0.0.0"
    publicHost: asset.example.com
    port: 28480
    ssl:
      enabled: false
  - name: grpc
    enabled: true
    host: "0.0.0.0"
    publicHost: asset.example.com
    port: 25051
  - name: websocket
    enabled: true
    host: "0.0.0.0"
    publicHost: asset.example.com
    port: 28482
  - name: internal
    enabled: true
    host: "0.0.0.0"
    port: 28481
```

### Optional: this process as the registry

Not started by `./up.sh`. Use a separate checkout if you run multi-tenant registry mode: `OPERATION_MODE=multi_tenant`, `general.yml` `mode: MultiTenant`, and `regionNode.assetsRegistryId` set. In that file `assetsRegistry.enabled` stays false.

`publicBaseUrl` is the public HTTPS origin clients use (`https://registry.example.com`). It wins over the process REST listen port, which is often plain HTTP behind a TLS gateway. Default port 443 is omitted. Do not put the internal listen port here. `intranetBaseUrls` are extra LAN origins (full `http`/`https` URLs, non-default ports kept, at most 8). Paths are rejected.

```yaml
regionNode:
  assetsRegistryId: CHANGE_ME
  publicBaseUrl: https://registry.example.com
  intranetBaseUrls:
    - https://registry.lan.example:8443
  endpointProbeIntervalSec: 300
  endpoints:
    - host: region.example.com
      port: 443
      tls: true
      mode: rest
```

Do not set `assetsRegistryId` on the solo IPC this example starts.

## After pairing: blueprint sync from the registry

Pairing / init only boots identity and region (or assets-registry) connectivity. Once the asset is registered and online it **pulls its blueprint configuration and other relevant instance data** from the region / assets registry on the normal heartbeat / config-sync path (`clonedConfigs`, endpoints, `asset_jobs`, offerings, and the other known config keys). You do not hand-maintain a full config tree on the IPC for day-to-day operation — the digital twin on Nexus is the source of truth; Force Sync in the portal can push an immediate pull.

## Asset jobs (inside the node)

The asset-node process starts an asset-jobs lifecycle loop at boot, inside the existing `anx-assets-node` container. After pairing, config sync stores the job document under `asset_jobs` (registry mode: `asset_jobs@<assetId>`). The loop reads that document and proposes prices for unpriced blueprint-auto drafts. The region stays the authority; failed writes go to the node outbox.

The command REST listener (`SERVER_PORT`, default **28480**) serves loopback `/api/asset-jobs/*` for the on-box edge agent. Callers send `Authorization: Bearer` with the local trust token (`data/edge/local-trust.token`). A missing or wrong token is rejected with 401. Offer ids travel in the JSON body or query string (`/offers/cancel`, `/bids/respond`, `/comments`).

| Method | Path |
|--------|------|
| GET | `/api/asset-jobs/blueprint` |
| POST | `/api/asset-jobs/blueprint/propose` |
| POST | `/api/asset-jobs/job-blueprint` |
| GET, POST | `/api/asset-jobs/offers` |
| POST | `/api/asset-jobs/offers/propose` |
| POST | `/api/asset-jobs/offers/cancel` |
| POST | `/api/asset-jobs/offers/reschedule` |
| GET | `/api/asset-jobs/offers/:offer_id` |
| GET | `/api/asset-jobs/bids` |
| POST | `/api/asset-jobs/bids/respond` |
| GET, POST | `/api/asset-jobs/comments` |
| POST | `/api/asset-jobs/attachments` |
| POST | `/api/asset-jobs/issues` |
| POST | `/api/asset-jobs/notify` |

`./prepare.sh --with-inference` already sets `ANX_ASSETS_NODE_URL` to `http://anx-assets-node:${SERVER_PORT}` and points the node and the sidecar at the same token file. With `observe`, Prometheus already scrapes `anx-assets-node:28481/metrics`, which includes `anx_asset_jobs_proposal_total`, `anx_asset_jobs_agent_call_total`, and `anx_asset_jobs_loop_duration_seconds` once the image contains the crate.

## Recovering a destroyed or replaced device

Restoring a wiped IPC or swapping hardware follows the same idea as first-time init (manual ZIP, USB, or BLE), then the twin takes over:

1. **Bring the stack up** on the replacement host (`./prepare.sh` → `docker compose up -d`) and **re-pair** with the existing asset identity (same four init options, using registration material for that prototype / instance).
2. **Quick availability** — after registration the node restores operational config from its **digital twin** (region / registry): blueprint-derived configs and other twin-held state sync down so the asset can come online again without waiting on bulk history.
3. **Background restore** — metrics, recordings, and other bulk history are then restored in the background from **contracted blob / backup storage** (blueprint deployment Restic / storage rules and operator contracts), not from stuffing large archives into the pairing package.

Until identity is re-established the node stays in `awaiting provisioning`. After pairing, watch portal status (online) and sync; bulk backup replay continues asynchronously.

## Dev observability (`observe` + `logs`) — not for production

Grafana, Prometheus, node-exporter, and Loki are **development / lab aids** so you can inspect the node on the IPC without the portal. Production fleets rely on **Nexus APIs and portal dashboards** instead — leave these profiles off.

When `observe` is enabled, `prepare.sh` provisions:

- **ANX asset-node runtime** — gauges from `http://anx-assets-node:28481/metrics` (`INTERNAL_PORT`)
- **ANX VictoriaMetrics / scrape health** — `up` for VM, node, node-exporter

UI: `http://<ipc>:${GRAFANA_PORT:-3001}` (admin password from `.env` after `prepare.sh`).

## On-device Edge AI (anx-inference sidecar)

When the blueprint has **`edge_ai.runtime.enabled`** (or a synonym that enables that flag), the asset node expects a local `anx-inference` sidecar on the IPC.

### One-command full setup

```bash
./prepare.sh --with-inference
docker compose -f docker-compose.yml -f docker-compose.inference.yml up -d
```

`prepare.sh --with-inference` (also when `COMPOSE_PROFILES` already contains `inference`):

1. Ensures `.env.inference` from the example.
2. Sets `COMPOSE_PROFILES` to include `registry-db` and `inference`.
3. Writes a local trust token to `./data/edge/local-trust.token` (gitignored) and points both the asset node and inference at it.
4. Writes `ANX_INFERENCE_MODE=asset_edge`, Mongo/Redis URLs for the compose siblings, and `ANX_ASSETS_NODE_URL=http://anx-assets-node:28480`.
5. Prints: "Edge AI ready — enable edge_ai on the blueprint, pair the asset, then Force Sync."

After pairing: **Force Sync** → portal Asset → Edge AI page should show `runtime: detected` and agents applied once the published image supports `asset_edge`. Asset job tools on that sidecar call the loopback above on `ANX_ASSETS_NODE_URL` with the same local token. The published inference tag must include that client; this example still pins `0.1.3`.

**Images (publish step, not done in this example):**

| Image | Tag | Notes |
|-------|-----|--------|
| `eu1.dockerreg.sdk.assetsnexus.org/anx.asset.node` | `latest` | Must understand `ANX_EDGE_INFERENCE_URL` + local trust file |
| `eu1.dockerreg.sdk.assetsnexus.org/nexus/inference/anx.inference.backend` | `0.1.3` | `ANX_INFERENCE_MODE=asset_edge` (Mongo+Redis+MinIO) |

Host camera/mic for `live_interface` labs: copy `docker-compose.override.inference.example.yml` → `docker-compose.override.yml` (gitignored).

### Acceptance (Edge AI)

| Setup | Pass |
|-------|------|
| `./prepare.sh --with-inference` + blueprint `edge_ai.runtime.enabled` + Force Sync | Heartbeat `edgeAi.state=ok` (or `runtime: detected`) within a few minutes of Force Sync once images are published |

### Troubleshooting (Edge AI)

| Symptom | Likely cause |
|---------|----------------|
| Inference up but `runtime: missing` | `ANX_EDGE_INFERENCE_URL` / token file mismatch between node and inference |
| Asset job tool connection refused or 401 | `ANX_ASSETS_NODE_URL` must be the node REST port (`SERVER_PORT`); the Bearer token must match `data/edge/local-trust.token`. Republish the pinned inference tag if that image has no asset-jobs client |
| Inference exits on start | Mongo/Redis not in profiles — rerun `./prepare.sh --with-inference` |
| `exec format error` on inference | Wrong arch image; same fix as asset node (multi-arch / unset `DOCKER_DEFAULT_PLATFORM`) |
| Placeholder / mode ignored | Published `anx-inference-backend:latest` does not yet include `asset_edge` — wait for the publish step |

## OEM / Node-RED (`oem`)

Enable profile `oem` for **Mosquitto** and **Node-RED** when you want prototype or site business logic next to the asset (flows calling REST/gRPC/WebSocket). Both are optional consumers — the asset node runs without them. You can also point a custom OEM app at `SERVER_PORT` / `GRPC_PORT` / `WEBSOCKET_PORT` without Node-RED.

Profile `oem-io` starts Mosquitto and a separate Node-RED service (`nodered-io`, host port `NODERED_IO_PORT`, default **31881**; the container still listens on 1880) with `flows/port-io.json`. The flow subscribes to `anx/<assetId>/port/<portId>/{active,error}` and publishes `relay_state` plus green and red LED topics. The broker is TLS on `mqtt:8883`. Set the `ipc-mqtt` node user to `anx` and the password from `prepare.sh` in the Node-RED editor — the flow file does not store credentials. The CA is mounted at `/certs/ca.crt`. Unit 10 of the Modbus slave reads `data/protocol_mappings/pm-anx-port-io-v1.json`.

#### Powerstation grid management (optional)

The powerstation blueprint exposes an MQTT control/telemetry binding (`pm-powerstation-mqtt-grid`, added by region migration `2026_12_09_powerstation_mqtt_grid_control.ts`). `anx-assets-node` publishes the grid/PV/battery series on the broker (`anx/powerstation/...`, prefix configurable on the `bus-mqtt` bus):

| Topic | Metric |
|-------|--------|
| `grid/<meter>/<phase>/voltage` | meter phase voltage (3 grid inputs) |
| `grid/<meter>/<phase>/power` | meter phase power (3 grid inputs) |
| `inverter/<inverter>/grid_power` | inverter grid draw |
| `pv/<inverter>/voltage` | PV voltage |
| `pv/<inverter>/current` | PV current |
| `battery/<pack>/soc` | battery SOC |
| `battery/<pack>/current` | battery current |

For control the node subscribes to `anx/powerstation/cmd/grid`; publish one JSON message and the node writes the matching inverter Modbus settings (only the fields you send are written):

```json
{
  "inv1": { "gridMaxCurrentA": 0, "batteryMaxChargeA": 30, "outputPriority": "SBU" },
  "inv2": { "gridMaxCurrentA": 0, "batteryMaxChargeA": 30, "outputPriority": "SBU" },
  "inv3": { "gridMaxCurrentA": 0, "batteryMaxChargeA": 30, "outputPriority": "SBU" }
}
```

`gridMaxCurrentA` = inverter grid input max current (register 333, how much the inverter draws), `batteryMaxChargeA` = battery max charge/load current (register 332), `outputPriority` selects battery/grid/PV priority. The writable inputs are also exposed as metricsIndex entries (`setpoint.inverter.max_mains_charging_current_a`, `setpoint.inverter.max_charging_current_a`, `setpoint.inverter.output_priority`, `setpoint.inverter.battery_charging_priority`) so they render as config metrics in the portal.

The example flow `flows/powerstation-grid-management.json` implements the night/day policy: during the night (and above a SOC reserve) it sets `gridMaxCurrentA=0` and battery priority so the pack drains before sunrise; when PV is short and SOC is below reserve it restores grid draw. Copy it to `volumes/nodered/flows.json` before first start (or import it in the Node-RED editor), and give the Node-RED MQTT broker the `anx` user / `MQTT_PASSWORD` (the compose passes both env vars, the CA is at `/certs/ca.crt`). Tunables: `GRID_NIGHT_START_H` (22), `GRID_NIGHT_END_H` (6), `GRID_RESERVE_SOC` (35), `GRID_MAX_CURRENT_A` (10), `GRID_PV_ENOUGH_W` (800).

#### Two Node-RED modes (`./up.sh` asks once)

`./up.sh` asks once whether this host should run Node-RED and remembers the
answer in `.env` (`ANX_NODERED_ENABLED`, `ANX_NODERED_MODE`,
`ANX_NODERED_COPY_FLOWS`). Re-ask with `./up.sh -N`.

| Mode | What starts | Admin URL for the node |
|------|-------------|------------------------|
| `container` | compose `nodered` + `mqtt` (`oem` profile) | `http://nodered:1880` |
| `native` | compose `mqtt` only; an already-running Node-RED on `127.0.0.1:1880` | `http://host.docker.internal:1880` |
| `disabled` | no Node-RED; `mqtt` still starts when the blueprint uses MQTT | — |

In `native` mode `up.sh` autodetects `127.0.0.1:1880`, asks whether to use it,
and can copy `flows/grid-relais.json` into `~/.node-red/flows.json` (backing up
the existing file and patching the broker to `127.0.0.1:<MQTT_TLS_PORT>`).

The node installs blueprint flows through the Node-RED admin API. The admin
URL must be reachable from the node container, so `up.sh` sets
`ANX_NODERED_ADMIN_ALLOW=host.docker.internal,nodered`; the node still refuses
any host not on that allowlist (loopback is always allowed).

#### Cluster hub Grid Relais (optional)

The cluster hub blueprint (`bp-assets-cluster-hub`) carries the migrated
`flows/grid-relais.json` in its `configurations.node_red` slot. The flow
subscribes to `anx/hub/grid/...` and `anx/hub/port/grid-switch/active`, and
publishes the relay command to `anx/hub/cmd/grid-relay` (`{state: 0|1}`) and
the derived metrics to `anx/hub/flow/telemetry`. Remote-control actions
`grid_relay_toggle` / `grid_reset` publish `{action: toggle|reset}` to
`anx/hub/cmd/grid-relay-flow`. The relay is before the rail-1 3P fuse on the
grid cable (GPIO BCM 4, fail-safe closed). See
`anx-region-node_2/docs/plans/assets_mvp/demo-assets-v2/asset-blueprints/cluster-hub/node-red-new/README.md`.

## Acceptance runbook (init paths)

Use different blueprints (e.g. plain full asset, BLE runtime enabled, serial/OEM custom container). Create one prototype instance each. Use **one IPC (or checkout) per asset**.

| IPC | Init | Steps | Pass criteria |
|-----|------|-------|----------------|
| A | Manual | `./prepare.sh` → `./import-asset.sh <prototype.zip>` → `docker compose up -d` | Portal shows registered → online; Force Sync applies |
| B | USB | `./prepare.sh` → `up -d` (logs awaiting) → put USB init folder on stick | `registration_result.json` success; portal online |
| C | BLE | `./prepare.sh` (hci0 + bluetoothd OK) → `up -d` → ANX app pairs `ANX-NEW` | Advertised name becomes `ANX-<code>`; portal online |
| D | Pairing link | `./prepare.sh` → `up -d` → portal create link → local `anx.asset.pairing.redeem` curl | Portal online; `data/certs/region-ca.crt` present |

On each IPC: portal shows online. With `observe` (dev only): Grafana shows node gauges and VictoriaMetrics scrape up.

## Robot acceptance (two blueprints)

| IPC | Blueprint | Control | Pass |
|-----|-----------|---------|------|
| Robot A | uinput Xbox preset | Node creates a uinput Xbox pad; Python reads it via evdev; telemetry returns on MQTT | `evtest` shows the virtual pad; health dashboard shows `robot.*` metrics; Flask `/video_feed` plays |
| Robot B | RaspTank MQTT (`rasptank-mqtt`) | No `/dev/uinput`. Controller state and commands go over MQTT | Same metrics and camera without a gamepad device |
| Fallback | Either with `ANX_CONTROL_SOURCE=auto` | Unplug USB | Service logs switch to MQTT within 5s and drive still stops on deadman |

Enable `ANX_BRIDGE_ENABLED=true` on the robot service and the compose `oem` profile (Mosquitto password from `prepare.sh`).

Physical phone/USB stick may not be available in CI — confirm with node logs (`awaiting provisioning` / `USB provisioning complete` / `BLE GATT peripheral started`) and the result files above.

## Troubleshooting

| Symptom | Likely cause |
|---------|----------------|
| `exec format error` | Image is wrong arch; rebuild multi-arch or unset `DOCKER_DEFAULT_PLATFORM` |
| BLE never appears | No `hci0`, or host `bluetoothd` down, or D-Bus not mounted |
| USB ignored | Stick not under `ANX_USB_ASSET_INIT_ROOT`; folder not named `anx-asset-init-*` |
| Pairing redeem 401/409 | Token expired (default 2h / max 48h), already used, or wrong Authorization value |
| Pairing redeem HTTP fail | Registry public HTTPS origin failed — retry another origin from the portal list (one attempt per URL). Do not substitute a region host or the registry listen port |
| Grafana empty | Profile `observe` off, or scrape still pointing at `:9090` — regenerate ZIP / re-run `prepare.sh` |
| MQTT `not authorised` / `Connection Refused: not authorised` | `data/mqtt/passwd` is stale (password changed, or an old checkout). Re-run `./prepare.sh` to regenerate it from `MQTT_PASSWORD` in `.env`, then `docker compose up -d mqtt`. A fresh `git pull` alone does not rewrite the gitignored passwd. If the broker is permanently **unhealthy** and `up.sh` keeps recreating it, the container was missing `MQTT_PASSWORD` in its env, so the healthcheck authenticated with an empty password; the compose now passes `MQTT_PASSWORD` to the `mqtt` service |
| `mqtt ingest event loop error … Connection refused (os error 111)` every ~2s | `MQTT_BROKER` points at `127.0.0.1`/`localhost`. The node runs in a bridge-network container, so that is the *container's* loopback, not the host. `prepare.sh` migrates a stale loopback value to `mqtts://mqtt:8883` (the compose service DNS); re-run `./up.sh` so the node container is recreated with the new env. If you set `MQTT_BROKER` to an IP, also set `MQTT_TLS_SERVER_NAME=mqtt` so the broker cert (SAN `DNS:mqtt`) verifies |
| `Failed to decode response frame: Invalid function code 0x..` flood (hundreds/s), then `Batch read failed … modbus read timeout (slave N)` | The Modbus adapter is returning garbage: wrong adapter/baud/parity for that bus, or a non-Modbus device (e.g. an auto-reporting BMS) shares the port. `anx-assets-node` auto-detects and moves the whole bus to the adapter that answers its slave ids; make sure both adapters are actually mounted (`up.sh` prints `serial adapters present` and flags a missing blueprint-expected path — re-run `./up.sh` after (re)plugging). If it persists, force a wiring with a `/dev/serial/by-id/...` assignment in the portal bus-setup wizard or `data/config/serial-port-overrides.json`, and check the bus baud/parity. The per-frame `tokio_modbus::codec::rtu` warnings are dampened by default via `RUST_LOG`; set `tokio_modbus::codec::rtu=warn` to see them again |

## Files

| Path | Role |
|------|------|
| `docker-compose.yml` | Main stack + profiles |
| `docker-compose.inference.yml` | Edge AI `anx-inference` sidecar (`asset_edge`) |
| `docker-compose.override.inference.example.yml` | Optional host camera/mic binds |
| `prepare.sh` | Secrets, database.yaml, Grafana/Prometheus, `--with-inference` |
| `import-asset.sh` | Apply portal ZIP without clobbering secrets |
| `generate-device-override.sh` | Host-side: mount only the devices a blueprint's `deviceRequirements` names (gpiochip/i2c/spi/video/usb-serial) **that exist on this host** into `anx-assets-node`; skips missing nodes instead of failing the stack |
| `.env.example` | Documented defaults (no secrets) |
| `.env.inference.example` | Edge sidecar env template |
| `flows/port-io.json` | Node-RED port-io flow (`oem-io`) |
| `data/protocol_mappings/` | OEM protocol mapping JSON |
| `data/` | Bind-mounted `LOCAL_DATA_PATH` (config, certs, edge trust, grafana) |
| `volumes/` | Bind-mounted persistent data for DBs / Grafana / MQTT / etc. (gitignored content) |

### Device access for native blueprints (`anx-assets-node` runs the hardware)

Blueprints whose edge node talks to hardware directly (`rasptank-native`,
`freenove-hexapod-native`, `powerstation`) declare `deviceRequirements`
(gpiochip / i2c / spi / video / usb-serial). The base compose declares **no**
host devices, because kernel device names differ per board and Docker refuses
to start a container that references a path which does not exist (e.g. a
sysfs-only `gpiochip` with no `/dev/gpiochipN` node, or an unplugged camera).
`./up.sh` generates a host-detected override and adds it to `COMPOSE_FILE`, so
the container sees exactly the buses the blueprint names — and nothing that is
missing. Re-run `./up.sh` after changing hardware. To generate it by hand:

```sh
./generate-device-override.sh requirements.json   # writes docker-compose.devices.yml
docker compose -f docker-compose.yml -f docker-compose.devices.yml up -d
./generate-device-override.sh -                    # no requirements: rfkill only
```

`requirements.json` is the blueprint's `deviceRequirements` (from the portal
ZIP's blueprint config). The script reads `/sys/class/gpio` to map gpiochip
labels to `/dev/gpiochipN` (host-specific), so it must run on the Pi. Sidecar
blueprints (`rasptank-local`) need no device binds here — the sidecar mounts
its own GPIO/I2C/camera.

#### Cameras (generic, no root)

A `kind: camera` requirement (or `kind: video` with **no** explicit `device`)
mounts the whole libcamera stack, whatever the board:

- `/dev/video*`, `/dev/media*`, `/dev/v4l-subdev*` (sensor subdevices),
  `/dev/dri/card*`, `/dev/dri/render*`, `/dev/i2c-*` (sensor probe bus);
- `/dev/dma_heap` as a **directory bind mount** plus a `device_cgroup_rules`
  entry for its char major (bind-mounting alone is visible but cgroup-denied);
- `group_add: video`.

A `kind: video` requirement **with** an explicit `device: /dev/videoN` mounts
just that node (e.g. a USB camera) plus the `video` group. Nothing is hardcoded
to a camera model, and the container stays non-privileged — it only needs the
mounted nodes and their cgroup entries.

Two ways to populate the requirement:

1. **Blueprint-driven (default)** — the blueprint's `hardware_io` names the
   camera; `up.sh` runs the generator and the compose override binds it. Works
   on any board.
2. **OS-bridge detection (optional)** — `anx-bridge-os` can enumerate cameras
   so the blueprint/compose can bind what exists. The node still opens the
   device **directly** (not proxied through the bridge).

#### USB serial adapters (generic)

A `kind: usb-serial` requirement (USB-RS485 meter/battery adapters, OBD-II,
serial sensors — any blueprint, not just the powerstation) mounts **every**
`/dev/ttyACM*` and `/dev/ttyUSB*` node that is present on the host, plus the
`/dev/serial/by-id` directory for stable names. Enumeration swaps
`ttyACM0`/`ttyACM1` across reboots, so the blueprint's `match.device` is a hint,
not a hard requirement: `anx-assets-node` **auto-detects** which adapter is
which. At startup it groups devices by their configured bus, probes each
present adapter at that bus's baud rate for the bus's Modbus slave ids, and
moves the whole bus to the adapter that answers. A path that is not present is
simply not mounted, so the stack still starts; `cannot open /dev/ttyACMn: No
such file` in the node log means the adapter is not visible — check the cable
and re-run `./up.sh`.

This works on a Raspberry Pi with zero manual wiring: the Pi's own PL011 /
Bluetooth UART (`/dev/ttyAMA*`) and SoC UARTs (`/dev/ttyS*`) are **not**
auto-detect candidates, so two USB-RS485 adapters that enumerate as, say,
`ttyACM0` + `ttyACM2` (no `ttyACM1`) are still matched correctly. A built-in
UART is only used when a blueprint explicitly configures it.

Auto-detection is the default. Hard overrides are optional and only needed for
a deliberately fixed wiring:

- **Per instance** — pick the bus port in the portal bus-setup wizard (prefer
  the `/dev/serial/by-id/...` alias; `by-path` ties it to a USB socket).
- **On the edge** — `data/config/serial-port-overrides.json`, a flat map from
  a device id or configured bus path to a port:
  `{ "comp-battery-1": "/dev/ttyACM1", "/dev/ttyACM0": "/dev/ttyUSB0" }`.
  A bus with an override skips probing.

**Security:** automatically switching a bus to a different adapter is only
automatic while the security periphery is **unarmed**. When the asset is armed,
the node will not silently rewire a bus; the detected adapter must be approved
by the asset owner/agent:

```sh
# approve the adapter the node detected (channel id is usb:/dev/ttyACMx)
curl -sS -X POST http://127.0.0.1:${SERVER_PORT:-28480}/command/anx.asset.security.periphery.review \
  -H 'content-type: application/json' \
  -d '{"command":"anx.asset.security.periphery.review","payload":{"channelId":"usb:/dev/ttyACM2","decision":"verify"}}'
```

Until approved, the bus stays on its configured port and the node logs a
`serial bus auto-switch blocked while armed` warning (rate-limited).

Non-root device access (gpiochip / i2c / spi / serial / video) stays on
`anx-assets-node`; root-only operations (network contracts, BT pairing) go
through the privileged `anx-bridge-os`.
