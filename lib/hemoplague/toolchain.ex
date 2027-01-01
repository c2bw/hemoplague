defmodule Hemoplague.Toolchain do
  @moduledoc false
  # Finds the Blood compiler, the C compiler and the Erlang headers. Every function returns
  # `{:ok, value}` or `{:error, message}`, where the message says what to do.

  # Oldest first. The last one is recommended. CI tests each.
  @supported_blood ["0.0.23", "0.0.25", "0.0.26", "0.0.27", "0.0.28", "0.0.29", "0.0.30"]

  def supported_blood, do: @supported_blood

  @doc "Everything a build needs, or the first thing that is missing."
  def find do
    with :ok <- platform(),
         {:ok, target} <- target(),
         {:ok, blood} <- blood(),
         {:ok, cc} <- cc(),
         {:ok, include} <- erlang_include() do
      {:ok,
       %{
         blood: blood,
         cc: cc,
         include: include,
         target: target,
         cpu: cpu(),
         # Both Blood and the C compiler read it themselves.
         macos: System.get_env("MACOSX_DEPLOYMENT_TARGET"),
         warn_slow: warn_slow?()
       }}
    end
  end

  def platform do
    architecture = to_string(:erlang.system_info(:system_architecture))

    if architecture =~ ~r/\A((x86_64|aarch64)-.*linux|(aarch64|arm)-apple-darwin)/ and
         :erlang.system_info(:wordsize) == 8 do
      :ok
    else
      {:error,
       "Hemoplague builds on Linux on x86-64 and arm64, and macOS on Apple silicon, " <>
         "not #{architecture}"}
    end
  end

  @targets ~w(x86_64-linux-gnu x86_64-linux-musl aarch64-linux-gnu aarch64-linux-musl)

  @doc "The system to build for, or nil for this one."
  def target do
    case Application.get_env(:hemoplague, :target) ||
           presence(System.get_env("HEMOPLAGUE_TARGET")) do
      nil ->
        {:ok, musl()}

      target when target in @targets ->
        if cc_configured() || target == musl(),
          do: {:ok, target},
          else:
            {:error,
             "to build for #{target}, name a C compiler for that system: set the environment " <>
               "variable CC or `config :hemoplague, cc: ...`"}

      other ->
        {:error, "the target must be one of #{Enum.join(@targets, ", ")}, got: #{inspect(other)}"}
    end
  end

  # Blood itself needs glibc, and would build for that by default, also on a system without it.
  defp musl do
    architecture = to_string(:erlang.system_info(:system_architecture))

    if musl?(architecture),
      do: "#{architecture |> String.split("-") |> hd()}-linux-musl"
  end

  defp musl?(architecture), do: architecture =~ "linux-musl"

  @doc "Blood's name for a target."
  def blood_target(target), do: String.replace(target, "-linux-", "-unknown-linux-")

  @doc "Whether natives say so in the log when they hold a normal scheduler for long."
  def warn_slow?, do: Application.get_env(:hemoplague, :warn_slow, Mix.env() != :prod) == true

  @doc "The processor to build for, or nil for the default of Blood."
  def cpu, do: Application.get_env(:hemoplague, :cpu) || presence(System.get_env("BLOOD_CPU"))

  @doc """
  The processor for libraries that run elsewhere, or nil for the default of Blood.

  On Linux, that default leaves out processors without AVX2 or, on arm64, without the dot product,
  and an instruction that is missing ends the VM. On macOS it includes all of Apple silicon.
  """
  def portable_cpu do
    # Only Linux can be a target. A wrong one is reported by the build.
    linux? = match?({:unix, :linux}, :os.type()) or target() != {:ok, nil}
    cpu() || if(linux?, do: "generic")
  end

  @doc "Finds the compiler and checks that its version is a tested one."
  def blood do
    with {:ok, path} <- find_blood(),
         {:ok, banner} <- version(path),
         {:ok, version} <- parse_blood_version(path, banner) do
      if version in @supported_blood or
           Application.get_env(:hemoplague, :allow_untested_blood, false) do
        {:ok, %{path: path, version: version, banner: banner}}
      else
        {:error,
         "Blood #{version} at #{path} has not been tested with this version of Hemoplague, " <>
           "which supports #{Enum.join(@supported_blood, ", ")}. Blood changes incompatibly " <>
           "between releases. Install a supported version, or set " <>
           "`config :hemoplague, allow_untested_blood: true` to try anyway"}
      end
    end
  end

  defp find_blood do
    configured =
      Application.get_env(:hemoplague, :blood) || presence(System.get_env("HEMOPLAGUE_BLOOD"))

    home = Path.join([System.user_home() || "/", ".blood", "bin", "blood"])

    cond do
      configured ->
        case System.find_executable(Path.expand(configured)) do
          nil -> {:error, "the configured Blood compiler #{configured} is not an executable file"}
          path -> {:ok, path}
        end

      path = System.find_executable("blood") || System.find_executable(home) ->
        {:ok, path}

      true ->
        {:error,
         "the Blood compiler was not found on the PATH or at #{home}. Install Blood " <>
           "#{List.last(@supported_blood)} from https://github.com/anomalyco/blood, or set " <>
           "`config :hemoplague, blood: \"/path/to/blood\"`"}
    end
  end

  defp parse_blood_version(path, banner) do
    case Regex.run(~r/\Ablood (\d+\.\d+\.\d+)/, banner) do
      [_, version] -> {:ok, version}
      nil -> {:error, "#{path} does not look like a Blood compiler. It reports: #{banner}"}
    end
  end

  def cc do
    configured = cc_configured()
    candidates = if configured, do: [configured], else: ["cc", "clang", "gcc"]

    case Enum.find_value(candidates, &find_cc/1) do
      nil when configured != nil ->
        {:error, "the configured C compiler #{configured} was not found"}

      nil ->
        {:error,
         "no C compiler was found. Install clang or gcc, or set " <>
           "`config :hemoplague, cc: \"/path/to/cc\"`"}

      {path, args} ->
        with {:ok, banner} <- version(path, args),
             do: {:ok, %{path: path, args: args, banner: banner}}
    end
  end

  defp cc_configured,
    do: Application.get_env(:hemoplague, :cc) || presence(System.get_env("CC"))

  # Like others, takes arguments in CC, as in `clang --target=...`.
  defp find_cc(command) do
    with nil <- System.find_executable(command),
         [name | args] <- OptionParser.split(command),
         path when path != nil <- System.find_executable(name) do
      {path, args}
    else
      path when is_binary(path) -> {path, []}
      _ -> nil
    end
  end

  def erlang_include do
    root = to_string(:code.root_dir())
    erts = "erts-#{:erlang.system_info(:version)}"
    candidates = [Path.join([root, erts, "include"]), Path.join([root, "usr", "include"])]

    case Enum.find(candidates, &File.regular?(Path.join(&1, "erl_nif.h"))) do
      nil ->
        {:error,
         "erl_nif.h was not found in #{Enum.join(candidates, " or ")}. Install the Erlang " <>
           "development files, for example the erlang-dev package"}

      include ->
        {:ok, include}
    end
  end

  @doc "Runs the Blood compiler that was found, not another version that a project may pin."
  def run_blood(path, args, opts \\ []), do: run(path, ["--no-color" | args], opts)

  @doc """
  Calls `fun` with the toolchain and a directory for Blood's store of a build in `work`, removed
  afterwards.

  By default, Blood keeps about 80 MB for each module in the cache of the user and never frees them,
  to save a third of a second. It refuses a store inside a checkout, so `_build` is no place for it.
  """
  def with_store(toolchain, work, fun) do
    key = work |> shared() |> Path.expand() |> :erlang.md5() |> Base.encode16(case: :lower)
    store = Path.join(System.tmp_dir!(), "hemoplague-store-#{key}")

    remove_abandoned(store)
    store = own(store)
    File.rm_rf!(store)
    # Blood also refuses directories that others can write to.
    File.mkdir!(store)
    File.chmod!(store, 0o700)

    try do
      fun.(Map.put(toolchain, :store, store))
    after
      File.rm_rf(store)
    end
  end

  @doc "A name for the files that only this system process uses in place of `path`."
  def own(path), do: shared(path) <> "~" <> System.pid()

  @doc "The opposite of `own/1`."
  def shared(path), do: String.replace(path, ~r/~\d+\z/, "")

  @doc "Removes what builds that were killed have left behind under names from `own/1`."
  def remove_abandoned(path) do
    directory = Path.dirname(path)
    hour_ago = System.os_time(:second) - 3600

    with {:ok, names} <- File.ls(directory) do
      for name <- names,
          found = Path.join(directory, name),
          found != path and shared(found) == path,
          {:ok, %{mtime: time}} <- [File.stat(found, time: :posix)],
          time < hour_ago,
          do: File.rm_rf(found)
    end

    :ok
  end

  def run(path, args, opts \\ []) do
    {store, opts} = Keyword.pop(opts, :store)
    {cpu, opts} = Keyword.pop(opts, :cpu)
    env = [{"BLOOD_TOOLCHAIN", "local"}, {"LC_ALL", "C"}]
    env = if store, do: [{"BLOOD_DB", store} | env], else: env
    env = if cpu, do: [{"BLOOD_CPU", cpu} | env], else: env
    System.cmd(path, args, [stderr_to_stdout: true, env: env] ++ opts)
  end

  defp version(path, args \\ []) do
    case run(path, args ++ ["--version"]) do
      {output, 0} -> {:ok, output |> String.split("\n") |> hd() |> String.trim()}
      {output, status} -> {:error, "#{path} --version failed with status #{status}: #{output}"}
    end
  rescue
    error in ErlangError ->
      hint = if musl(), do: ". Blood needs the packages gcompat and libgcc on Alpine Linux"
      {:error, "#{path} could not be run: #{Exception.message(error)}#{hint}"}
  end

  defp presence(value) when value in [nil, ""], do: nil
  defp presence(value), do: value
end
