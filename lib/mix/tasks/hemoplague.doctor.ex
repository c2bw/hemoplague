defmodule Mix.Tasks.Hemoplague.Doctor do
  @shortdoc "Checks that this machine can build Blood NIFs"

  @moduledoc """
  Checks the platform, the Blood compiler, the C compiler and the Erlang headers, and then builds
  a small library with them.

      mix hemoplague.doctor

  The task exits with a non-zero status if a check fails.
  """

  use Mix.Task

  alias Hemoplague.{Builder, Native, Toolchain}

  @impl true
  def run(args) do
    if args != [], do: Mix.raise("Usage: mix hemoplague.doctor")
    # Loads the configuration of the project, such as the path of the compiler.
    if Mix.Project.get(), do: Mix.Task.run("app.config", ["--no-compile"])

    checks = [
      check("Platform", Toolchain.platform(), fn _ ->
        to_string(:erlang.system_info(:system_architecture))
      end),
      check("Blood", Toolchain.blood(), &"#{&1.version} at #{&1.path}"),
      check("C compiler", Toolchain.cc(), &"#{&1.path} (#{&1.banner})"),
      check("Erlang headers", Toolchain.erlang_include(), & &1)
    ]

    results = if Enum.all?(checks), do: [check("Test build", test_build(), & &1)], else: [false]

    if Enum.all?(results) do
      Mix.shell().info("\nReady to build Blood NIFs.")
    else
      Mix.raise("this machine cannot build Blood NIFs yet, see above")
    end
  end

  defp check(name, result, describe) do
    case result do
      {:error, message} ->
        Mix.shell().error("[error] #{name}: #{message}")
        false

      success ->
        value = with {:ok, value} <- success, do: value
        Mix.shell().info("[ok] #{name}: #{describe.(value)}")
        true
    end
  end

  defp test_build do
    work = Path.join(System.tmp_dir!(), "hemoplague-doctor-#{System.pid()}")
    File.mkdir_p!(Path.join(work, "native"))

    try do
      File.cd!(work, fn ->
        File.write!("native/doctor.blood", """
        namespace doctor
        pub fn add(a: i64, b: i64) -> i64 { a + b }
        """)

        build = %Builder{
          module: Hemoplague.Doctor,
          sources: ["native/doctor.blood"],
          namespaces: ["doctor"],
          optimize: nil
        }

        {:ok, toolchain} = Toolchain.find()
        # The next run has another directory, and so no use for the store of this one.
        toolchain = Map.put(toolchain, :keep_store, false)
        directory = Path.join(work, "build")
        library = Builder.read_library!(build, toolchain, directory)

        Builder.compile!(
          build,
          library,
          Native.all(library, :normal, __ENV__),
          toolchain,
          directory
        )

        {:ok, "compiled and linked a library"}
      end)
    rescue
      error -> {:error, Exception.message(error)}
    after
      File.rm_rf!(work)
    end
  end
end
