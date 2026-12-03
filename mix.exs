defmodule OpgewektAgent.MixProject do
  use Mix.Project

  # Must equal `version` in addon/config.yaml (checked by a test)
  @version "0.14.0"

  def project do
    [
      app: :opgewekt_agent,
      version: @version,
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      releases: releases()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :inets, :ssl, :public_key],
      mod: {OpgewektAgent.Application, []}
    ]
  end

  defp deps do
    [
      # Phoenix Channels client for the platform link (phase 2 decision 1)
      {:slipstream, "~> 1.3"},
      # Home Assistant's websocket API (already a dependency of Slipstream)
      {:mint_web_socket, "~> 1.0"}
    ]
  end

  defp aliases do
    [
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "format", "test"]
    ]
  end

  def cli do
    [preferred_envs: [precommit: :test]]
  end

  defp releases do
    [
      opgewekt_agent: [
        include_executables_for: [:unix],
        # The add-on's image only runs on the Pi (aarch64, musl)
        strip_beams: true
      ]
    ]
  end
end
