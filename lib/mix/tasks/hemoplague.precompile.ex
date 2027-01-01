defmodule Mix.Tasks.Hemoplague.Precompile do
  @shortdoc "Builds the native libraries of a package for its users"
  @moduledoc """
  Builds the native libraries of a package, so that its users need neither Blood nor a C compiler.

  It is for modules with the option `:precompiled` of `use Hemoplague`. Run it on each kind of
  system to support, usually in CI:

      mix hemoplague.precompile --output precompiled

  To build for another system, set `HEMOPLAGUE_TARGET` and `CC`, see `Hemoplague`.

  Publish the files at the address that `:precompiled` names. Then collect the files of all systems
  in one directory and write their digests:

      mix hemoplague.precompile --checksums precompiled

  This creates `hemoplague.checksums.json`. Add it to the `:files` of your package. See the
  [guide](precompiled.html).
  """
  use Mix.Task

  alias Hemoplague.{Builder, Precompiled, Toolchain}

  @impl true
  def run(args) do
    case OptionParser.parse!(args, strict: [output: :string, checksums: :string]) do
      {[output: directory], []} -> build(directory)
      {[checksums: directory], []} -> checksums(directory)
      _ -> Mix.raise("Usage: mix hemoplague.precompile --output DIR | --checksums DIR")
    end
  end

  defp build(directory) do
    # The libraries must come from here, not from an earlier release.
    System.put_env("HEMOPLAGUE_BUILD", "1")
    if cpu = Toolchain.portable_cpu(), do: System.put_env("BLOOD_CPU", cpu)
    Application.put_env(:hemoplague, :warn_slow, false)

    # The default of Blood. That of the C compiler is the system that it runs on.
    if System.get_env("MACOSX_DEPLOYMENT_TARGET") in [nil, ""],
      do: System.put_env("MACOSX_DEPLOYMENT_TARGET", "15.0")

    Mix.Task.run("compile", ["--force"])
    File.mkdir_p!(directory)

    for %{build: build, interface: interface, file: file} <- modules!() do
      library = Builder.library!(build, "mix hemoplague.precompile")
      so = File.read!(Path.join(Mix.Project.compile_path(), file <> ".so"))
      {name, data} = Precompiled.pack(build, library, interface, so)
      File.write!(Path.join(directory, name), data)
      Mix.shell().info("Wrote #{Path.join(directory, name)} (#{div(byte_size(data), 1024)} KB)")
    end
  end

  defp checksums(directory) do
    System.put_env("HEMOPLAGUE_BUILD", "1")
    Mix.Task.run("compile", [])
    builds = Enum.map(modules!(), & &1.build)
    File.write!(Precompiled.checksums(), Precompiled.checksums_for(builds, directory))
    Mix.shell().info("Wrote #{Precompiled.checksums()}")
  end

  defp modules! do
    case Precompiled.modules() do
      [] -> Mix.raise("no module of this project has the option :precompiled of `use Hemoplague`")
      modules -> modules
    end
  end
end
