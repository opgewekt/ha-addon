# Project memory

Opgewekt Home Assistant add-on: the agent on every box (Raspberry Pi 5,
Home Assistant OS). The plan is `docs/briefs/edge-agent-phase-3.md` in the
platform repository (`~/Projects/opgewekt/app`); the protocol is
`docs/wiki/box-protocol.md` there.

## Constraints

- Devices are read and controlled only through Home Assistant entities;
  device credentials stay in Home Assistant, except inside the encrypted
  backups the add-on uploads to the platform (`OpgewektAgent.Backup`).
- The add-on uses only the Supervisor's backup endpoints
  (`hassio_role: backup`); the backup password is never logged or stored.
- Safety limits from the config are enforced locally, whatever the plan says
  and also when the platform is unreachable.
- The provisioning secret and the box token are never logged.
- State lives in the data directory (`/data` on the Pi), written atomically
  through `OpgewektAgent.Store`.

## Conventions

- Elixir/Erlang versions in `mise.toml` match the `ARG`s in `Dockerfile` and
  `.forgejo/ci/Dockerfile`.
- The version in `mix.exs` equals `version` in `addon/config.yaml` (tested).
- Run `mix precommit` before committing. One branch and pull request per
  milestone, into `develop`, on Forgejo (jorge, `origin`).
- Distribution (decision 2 of the brief): released images and the add-on
  repository go public on GitHub (`ghcr.io`); development stays on jorge.
