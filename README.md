# Opgewekt Home Assistant add-on

The agent that runs on every Opgewekt box: a Raspberry Pi 5 with Home
Assistant OS. It connects the home's energy devices to the Opgewekt
platform, follows the platform's plans and enforces the safety limits
locally.

- Plan: `docs/briefs/edge-agent-phase-3.md` in the platform repository
  (`opgewekt/app`).
- Protocol with the platform: `docs/wiki/box-protocol.md` in the platform
  repository.

## Layout

| Path | What |
|------|------|
| `lib/` | The agent (Elixir, application `opgewekt_agent`) |
| `addon/` | Home Assistant add-on metadata: `config.yaml`, translations, `DOCS.md` |
| `Dockerfile` | The add-on image: an Elixir release for aarch64 (Alpine) |
| `.forgejo/` | CI on jorge: tests and the image build; the release workflow |
| `repository.yaml` | Makes the GitHub repository a Home Assistant add-on repository |

## Control configurations

The add-on controls a battery through one Home Assistant script per mode
(brief section 13.5 in the platform repository). `control/` holds a
ready-made configuration per inverter family, to put in Home Assistant's
`/config/packages/` next to the vendor's own (read-only) integration:

| File | Inverter | Modes |
|------|----------|-------|
| `control/sma-smart-energy.yaml` | SMA Sunny Tripower Smart Energy (hybrid), Modbus TCP | normal, hold_discharge, charge (to a grid target), hold_charge, discharge (to an export target) |
| [`control/sma-sunny-boy-smart-energy.yaml`](docs/sunny-boy.md) | SMA Sunny Boy Smart Energy (SBSE), Modbus TCP and P1 | normal (local self-consumption), hold_discharge, charge, hold_charge, discharge |
| `control/solinteg.yaml` | Solinteg hybrid (MHT series), through an existing Modbus hub | normal, hold_discharge, charge (to a grid target), discharge (at a set power) |

A `charge` script that holds a grid import target takes it as the field
`grid_w` (W); the add-on passes it when the battery's specs have
`charges_to_grid_target` set, and resends it with the keep-alive and when
it moves by 250 W or more. The `sma_sbse` adapter instead passes
`setpoint_w` to every mode (negative charges, positive discharges).
Other charge scripts are run without fields.

The scripts are named `script.opgewekt_*`; only scripts with that prefix
are reported in the inventory. Writing tests (`battery_modes` and
`ev_current_limit`) and the control loop run only with the add-on option
`control` set to `on`. Only one writing test can own the box at a time.
An unresolved test restore blocks further writing tests and keeps the
corresponding controller paused across restarts. For SBSE, see the
[power reporting requirements](docs/sunny-boy.md#supervised-commissioning).

## Development

Elixir and Erlang versions are pinned in `mise.toml` and must match the
`ARG`s in `Dockerfile` and `.forgejo/ci/Dockerfile`.

```sh
mix test
mix precommit                     # before every commit
iex -S mix                        # state goes to tmp/data
docker build --platform linux/arm64 -t opgewekt-addon .
```

State lives in `/data` on the Pi (`OPGEWEKT_DATA_DIR` overrides it), with
the add-on options in `/data/options.json`.

### Against a local platform

Start the platform (`~/Projects/opgewekt/app`, `mix phx.server` on port
4013, seeds run), then point the agent at it with the seeded development
secret:

```sh
# HA_URL and HA_TOKEN (a long-lived token) point the agent at a Home
# Assistant of your own; in the add-on the Supervisor provides the token
mkdir -p tmp/data
echo '{"provisioning_secret":"opw_dev-elektro-demo","platform_url":"http://localhost:4013"}' > tmp/data/options.json
mix run --no-halt
open http://localhost:8099        # the status page with the claim code
```

## Structure

| Module | Does |
|--------|------|
| `OpgewektAgent.Store` | Persistent state in `/data/state`, atomic writes |
| `OpgewektAgent.Options` | The add-on options |
| `OpgewektAgent.Identity` | The hardware id (Pi serial number, else random; stored) |
| `OpgewektAgent.Platform.Registration` | `POST /api/boxes/register` with the provisioning secret |
| `OpgewektAgent.Platform.Session` | The box protocol, pure (what to send, store, show) |
| `OpgewektAgent.Platform.Link` | The Phoenix Channels connection (Slipstream), heartbeats, retries |
| `OpgewektAgent.HA` | Home Assistant's websocket API: states (live), registries, the inventory and updates |
| `OpgewektAgent.HA.Inventory` | Which entities are reported to the platform (energy-related only) |
| `OpgewektAgent.Backup` | Backups for the platform: Supervisor backup, upload in parts with resume (`.SupervisorAPI`, `OpgewektAgent.HTTP`) |
| `OpgewektAgent.HA.SolarForecast`, `OpgewektAgent.SolarForecast` | Home Assistant's solar forecast (`energy/solar_forecast`), polled every 15 minutes, for the platform's planning |
| `OpgewektAgent.HA.Updates` | Home Assistant's `update.*` entities (Core, OS, add-ons, firmware) for the platform's version history |
| `OpgewektAgent.UpdateInstall` | Installs an update the platform asks for (`update.install`, with a backup when supported) |
| `OpgewektAgent.HA.Reading` | Single states or two same-unit sensors (`entity_ids`, `add` or `subtract`) to platform units; scale and invert after arithmetic, missing either input means no reading |
| `OpgewektAgent.Control.SunnyBoy` | [Sunny Boy: 2 s P1 checks, export correction and plan limits](docs/sunny-boy.md) |
| `OpgewektAgent.Status`, `.Status.Page` | The status page through Home Assistant ingress (port 8099) |

## Releasing

Development happens on jorge (`origin`); releases are public on GitHub.

1. Raise the version in `mix.exs` and `addon/config.yaml` (a test checks
   they're equal), merge to `master`.
2. Tag the merge commit `vX.Y.Z` and push the tag to jorge.
3. `.forgejo/workflows/release.yml` builds the image, pushes it to
   `ghcr.io/opgewekt/aarch64-addon-opgewekt:X.Y.Z`, then pushes `master`
   and the tag to `github.com/opgewekt/ha-addon`. Home Assistant shows the
   update.

Installers add `https://github.com/opgewekt/ha-addon` as an add-on
repository in Home Assistant once.

The first time, make the package public on GitHub (organisation opgewekt →
Packages → `aarch64-addon-opgewekt` → Package settings → Change
visibility), or Home Assistant can't pull it.
