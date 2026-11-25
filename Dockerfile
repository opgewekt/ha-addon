# The add-on image: an Elixir release for the Raspberry Pi 5 (aarch64,
# musl). Keep the versions in sync with mise.toml and
# .forgejo/ci/Dockerfile.
#
#   docker build --platform linux/arm64 --build-arg BUILD_VERSION=0.1.0 -t opgewekt-addon .

ARG ELIXIR_VERSION=1.19.7
ARG OTP_VERSION=28.4.3
ARG ALPINE_VERSION=3.24.4

FROM docker.io/hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-alpine-${ALPINE_VERSION} AS build

RUN apk add --no-cache build-base git
WORKDIR /build
ENV MIX_ENV=prod

RUN mix local.hex --force && mix local.rebar --force

COPY mix.exs mix.lock* ./
RUN mix deps.get --only prod && mix deps.compile

COPY config config
COPY lib lib
RUN mix release

FROM docker.io/alpine:${ALPINE_VERSION}

RUN apk add --no-cache libstdc++ libgcc ncurses-libs openssl ca-certificates tzdata

ARG BUILD_VERSION=dev
LABEL io.hass.type="addon" \
      io.hass.arch="aarch64" \
      io.hass.version="${BUILD_VERSION}" \
      io.hass.name="Opgewekt"

COPY --from=build /build/_build/prod/rel/opgewekt_agent /app

# No Erlang distribution: nothing connects to the agent from outside
ENV HOME=/app LANG=C.UTF-8 RELEASE_DISTRIBUTION=none

CMD ["/app/bin/opgewekt_agent", "start"]
