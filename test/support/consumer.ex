defmodule Hemoplague.Test.Consumer do
  @moduledoc false
  # A Mix application outside this repository's build that depends on Hemoplague.

  def create!(directory) do
    files = %{
      "mix.exs" => """
      defmodule Consumer.MixProject do
        use Mix.Project
        def project, do: [app: :consumer, version: "0.1.0", deps: [{:hemoplague, path: #{inspect(File.cwd!())}}]]
        def application, do: [extra_applications: [:logger]]
      end
      """,
      "config/config.exs" => "import Config\n",
      "priv/keep.txt" => "An app with a priv directory\n",
      "native/math.blood" => "namespace math\n\npub fn add(a: i64, b: i64) -> i64 { a + b }\n",
      "lib/consumer.ex" => """
      defmodule Consumer do
        use Hemoplague, source: "native"

        @doc "Adds."
        native :add, [:i64, :i64], :i64

        def twice(a), do: add(a, a) + 0
      end
      """
    }

    for {path, content} <- files, do: write!(directory, path, content)
    directory
  end

  def write!(directory, path, content) do
    path = Path.join(directory, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  @doc "A compiler that works like the real one but reports `banner` as its version."
  def fake_blood!(directory, banner) do
    {:ok, blood} = Hemoplague.Toolchain.blood()
    script = Path.join(directory, "blood")

    File.write!(script, """
    #!/bin/sh
    case "$*" in *--version*) echo '#{banner}';; *) exec #{blood.path} "$@";; esac
    """)

    File.chmod!(script, 0o755)
    [{"HEMOPLAGUE_BLOOD", script}]
  end

  # Settings of the machine that would change what a test does.
  @unset for name <- ~w(http_proxy https_proxy no_proxy hemoplague_target hemoplague_build),
             name <- [name, String.upcase(name)],
             do: {name, nil}

  def mix(directory, args, env \\ []) do
    env = @unset |> Map.new() |> Map.merge(Map.new(env)) |> Map.to_list()

    System.cmd("mix", args,
      cd: directory,
      stderr_to_stdout: true,
      env: [{"MIX_ENV", "dev"}, {"MIX_BUILD_PATH", nil}, {"ERL_CRASH_DUMP", "/dev/null"}] ++ env
    )
  end

  def run(directory, code, env \\ []) do
    {output, status} = mix(directory, ["run", "-e", code], env)
    {output |> String.split("\n", trim: true) |> List.last(), output, status}
  end

  def libraries(directory),
    do: Path.wildcard(Path.join(directory, "_build/dev/lib/consumer/ebin/*.so"))
end
