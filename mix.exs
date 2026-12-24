defmodule Hemoplague.MixProject do
  use Mix.Project

  @version "0.1.1"
  @source_url "https://github.com/c2bw/hemoplague"

  def project do
    [
      app: :hemoplague,
      version: @version,
      elixir: "~> 1.17",
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      test_ignore_filters: [~r|test/support/|],
      name: "Hemoplague",
      description: "Write Elixir NIFs in the Blood programming language",
      source_url: @source_url,
      package: package(),
      docs: docs(),
      deps: [{:ex_doc, "~> 0.40", only: :dev, runtime: false}],
      aliases: [
        check: [
          "format --check-formatted",
          "compile --warnings-as-errors",
          "test --warnings-as-errors"
        ]
      ]
    ]
  end

  def cli, do: [preferred_envs: [check: :test]]

  # Only for downloading precompiled libraries while compiling. Releases do not get them from here.
  def application do
    optional = for app <- [:crypto, :inets, :public_key, :ssl], do: {app, :optional}
    [extra_applications: optional]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md",
        "Blood" => "https://blood-lang.org"
      },
      files:
        ~w(lib priv/blood priv/include guides .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: [
        "README.md",
        "guides/getting_started.md",
        "guides/types.md",
        "guides/safety.md",
        "guides/precompiled.md",
        "guides/architecture.md",
        "guides/troubleshooting.md",
        "CHANGELOG.md",
        LICENSE: []
      ],
      groups_for_extras: [Guides: ~r/guides\//]
    ]
  end
end
