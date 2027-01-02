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
         # The C compiler reads it itself.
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
    with {:ok, target} when target != nil <- chosen_target() do
      if cc_configured() || {:ok, target} == Hemoplague.Precompiled.target(),
        do: {:ok, target},
        else:
          {:error,
           "to build for #{target}, name a C compiler for that system: set the environment " <>
             "variable CC or `config :hemoplague, cc: ...`"}
    else
      {:ok, nil} -> {:ok, musl()}
      error -> error
    end
  end

  @doc "The system that the user names, or nil. Nothing says yet that it can be built for."
  def chosen_target do
    case Application.get_env(:hemoplague, :target) ||
           presence(System.get_env("HEMOPLAGUE_TARGET")) do
      target when target in [nil | @targets] ->
        {:ok, target}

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
         {:ok, banner} <- blood_version(path),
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

  defp blood_version(path) do
    with {:error, message} <- version(path) do
      hint = if musl(), do: ". On Alpine Linux, Blood needs the packages gcompat and libgcc"
      {:error, "#{message}#{hint}"}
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
  Calls `fun` with the toolchain and a directory for Blood's store of a build in `work`.

  The next build of the module starts from it, which saves a second or more. It is in the cache of the
  user, as Blood refuses a store inside a checkout such as `_build`, and goes away when no build used
  it for 30 days. Where that is impossible, each build has an empty store for itself.
  """
  def with_store(toolchain, work, fun) do
    key = [work |> shared() |> Path.expand(), toolchain.blood.banner] |> :erlang.md5() |> hex()
    stores = stores(toolchain)
    kept = stores && Path.join(stores, key)

    with_own(kept || Path.join(System.tmp_dir!(), "hemoplague-store-#{key}"), fn store ->
      # Takes the store of the last build. Another one at the same time begins with an empty one.
      used? = kept != nil and File.rename(kept, store) == :ok

      call = fn ->
        File.mkdir_p!(store)
        # Not old any more, see `forget_old/1`.
        File.touch(store)
        # Blood also refuses directories that others can write to.
        File.chmod!(store, 0o700)
        fun.(Map.put(toolchain, :store, store))
      end

      # A damaged store would make every build fail from now on.
      again = fn ->
        File.rm_rf!(store)
        call.()
      end

      try do
        case call.() do
          {:error, message} = error when used? -> if store?(message), do: again.(), else: error
          result -> result
        end
      rescue
        error in CompileError ->
          if used? and store?(error.description),
            do: again.(),
            else: reraise(error, __STACKTRACE__)
      after
        if kept do
          File.touch(store)
          File.rename(store, kept)
          forget_old(stores)
        end
      end
    end)
  end

  # Whether an error of Blood is about its store. If it is not, the second try only takes time.
  defp store?(message), do: message =~ ~r/\bstore\b/

  # Where stores are kept, or nil. Those of older versions have 80 MB instead of 3.
  defp stores(%{keep_store: false}), do: nil

  defp stores(%{blood: %{version: version}}) do
    directory = Path.expand(Path.join(Hemoplague.Precompiled.cache(), "stores"))

    with true <- Version.match?(version, ">= 0.0.26"),
         false <- checkout?(directory),
         :ok <- File.mkdir_p(directory),
         {:ok, %{access: :read_write}} <- File.stat(directory),
         do: directory,
         else: (_ -> nil)
  rescue
    # There is no home directory.
    _ -> nil
  end

  defp checkout?("/"), do: false

  defp checkout?(path) do
    Enum.any?([".git", "workspace.blood", "package.blood"], &File.exists?(Path.join(path, &1))) or
      checkout?(Path.dirname(path))
  end

  defp forget_old(stores) do
    for name <- names(stores),
        path = Path.join(stores, name),
        old?(path, 30 * 86_400),
        do: File.rm_rf(path)
  end

  @doc "The files in `directory` that match `pattern`. The directory can have any name, such as `[a]`."
  def wildcard(directory, pattern) do
    directory
    |> String.replace(~r/[\[\]{}*?\\]/, "\\\\\\0")
    |> Path.join(pattern)
    |> Path.wildcard()
  end

  @doc "A name for the files that only this system process uses in place of `path`."
  def own(path), do: "#{shared(path)}~#{machine()}-#{System.pid()}"

  @doc "The opposite of `own/1`."
  def shared(path), do: String.replace(path, ~r/~[0-9a-f]{8}-\d+\z/, "")

  # Two containers can share a directory and have processes of the same number.
  defp machine do
    {:ok, host} = :inet.gethostname()
    processes = with {:error, _} <- File.read_link("/proc/self/ns/pid"), do: nil
    {host, processes} |> :erlang.term_to_binary() |> :erlang.md5() |> binary_part(0, 4) |> hex()
  end

  defp hex(binary), do: Base.encode16(binary, case: :lower)

  @doc """
  Calls `fun` with a name from `own/1` and removes what is there afterwards.

  Elixir kills the processes that compile other modules when one fails, so another process watches.
  """
  def with_own(path, fun) do
    own = own(path)
    remove_abandoned(path)
    File.rm_rf!(own)
    caller = self()

    watcher =
      spawn(fn ->
        monitor = Process.monitor(caller)

        receive do
          {:DOWN, ^monitor, _, _, _} -> File.rm_rf(own)
          {^caller, :done} -> :ok
        end
      end)

    try do
      fun.(own)
    after
      File.rm_rf(own)
      send(watcher, {caller, :done})
    end
  end

  @doc "Moves the directory `from` to `to`, unless others do the same and one of them was faster."
  def replace(from, to) do
    # Deleting it in its place could take files of the next one, too.
    old = own("#{shared(from)}.old")
    File.rename(to, old)
    File.rename(from, to)
    File.rm_rf(old)
  end

  # Removes what builds that were killed have left beside `path`, also for other modules. Whether a
  # process of another machine still runs is unknown, so its files stay for an hour.
  defp remove_abandoned(path) do
    directory = Path.dirname(path)
    prefix = if Path.basename(path) =~ "hemoplague-store-", do: "hemoplague-store-", else: ""
    here = machine()

    for name <- names(directory),
        String.starts_with?(name, prefix),
        [_, machine, pid] <- [Regex.run(~r/~([0-9a-f]{8})-(\d+)\z/, name)],
        found = Path.join(directory, name),
        if(machine == here, do: not running?(pid), else: old?(found, 3600)),
        do: File.rm_rf(found)
  end

  defp names(directory) do
    case File.ls(directory) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  defp old?(path, seconds) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: time}} -> time < System.os_time(:second) - seconds
      {:error, _} -> false
    end
  end

  defp running?(pid) do
    if File.dir?("/proc/self"),
      do: File.exists?("/proc/#{pid}"),
      else: match?({_, 0}, System.cmd("ps", ["-p", pid], stderr_to_stdout: true))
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
      {output, 0} ->
        {:ok, output |> String.split("\n") |> hd() |> String.trim()}

      {output, status} ->
        reason = if String.trim(output) != "", do: ": #{String.trim(output)}"
        {:error, "#{path} --version failed with status #{status}#{reason}"}
    end
  rescue
    error in ErlangError ->
      {:error, "#{path} could not be run: #{Exception.message(error)}"}
  end

  defp presence(value) when value in [nil, ""], do: nil
  defp presence(value), do: value
end
