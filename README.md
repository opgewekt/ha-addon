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
| `.forgejo/` | CI on jorge: tests and the image build |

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
