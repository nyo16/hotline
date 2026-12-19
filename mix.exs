defmodule Hotline.MixProject do
  use Mix.Project

  @version "0.3.0"
  @source_url "https://github.com/nyo16/hotline"

  def project do
    [
      app: :hotline,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      name: "Hotline",
      description: "Telegram Bot API client and framework for Elixir",
      source_url: @source_url,
      docs: docs(),
      package: package(),
      dialyzer: dialyzer()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Hotline.Application, []}
    ]
  end

  defp deps do
    [
      # 0.7.2+ accepts string multipart field names; 0.x minors are breaking.
      {:req, "~> 0.7.5"},
      {:plug, "~> 1.16"},
      {:phoenix_pubsub, "~> 2.1"},
      {:mime, "~> 2.0"},
      {:broadway, "~> 1.0", optional: true},
      {:ex_doc, "~> 0.35", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      "hotline.gen": ["run priv/generator/generate.exs"]
    ]
  end

  defp docs do
    [
      main: "Hotline",
      source_ref: "v#{@version}",
      extras: ["README.md", "CHANGELOG.md", "LICENSE"]
    ]
  end

  defp dialyzer do
    [
      plt_core_path: "_build/plts",
      plt_local_path: "_build/plts",
      ignore_warnings: ".dialyzer_ignore.exs"
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib examples .formatter.exs mix.exs README.md LICENSE CHANGELOG.md)
    ]
  end
end
