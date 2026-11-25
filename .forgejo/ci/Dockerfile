# CI image for the Test job of .forgejo/workflows/ci.yml: the add-on's
# Elixir/OTP/Alpine base plus node (actions/checkout needs it) and git.
# Keep the versions in sync with ../../Dockerfile.
ARG ELIXIR_VERSION=1.19.7
ARG OTP_VERSION=28.4.3
ARG ALPINE_VERSION=3.24.4

FROM docker.io/hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-alpine-${ALPINE_VERSION}

RUN apk add --no-cache build-base git nodejs bash

RUN mix local.hex --force && mix local.rebar --force
