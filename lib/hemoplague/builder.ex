defmodule Hemoplague.Builder do
  @moduledoc false
  # Turns the natives of one module into a NIF library in the `ebin` directory of the application.
  #
  # The library's name contains a digest of everything that went into it. An up-to-date library is
  # recognised by its name alone, and a rebuilt one never replaces a file that a running VM uses.

  alias Hemoplague.{Codegen, Library, Precompiled, Toolchain}

  # `inline` is `{path, text}` of code in an Elixir file, `package` is `%{root: path, name: name}`.
  @enforce_keys [:module, :sources, :optimize]
  defstruct @enforce_keys ++
              [namespaces: [], structs: %{}, untagged: [], inline: nil, package: nil]

  @doc "The files that a build reads."
  def files(%__MODULE__{} = build),
    do: build.sources ++ Enum.filter([lock(build)], &File.regular?/1)

  @doc "The Blood sources as `{path, text}`."
  def contents(%__MODULE__{inline: {_, _} = inline}), do: [inline]

  def contents(%__MODULE__{sources: sources}),
    do:
      for(
        source <- sources,
        Path.basename(source) != "package.blood",
        do: {source, File.read!(source)}
      )

  defp lock(%{package: nil}), do: ""
  defp lock(%{package: %{root: root}}), do: Path.join(root, "package.lock")

  @doc "Asks the Blood compiler about the functions in the sources."
  def library!(%__MODULE__{} = build, file) do
    toolchain = toolchain!(file)
    cache = work(build) <> ".library"
    key = environment(build, toolchain)

    # The question takes a second. Its answer holds until the sources or the tools change.
    case cached(cache) do
      {^key, library} ->
        library

      _ ->
        # The last build stays in its place, as this one has no generated code.
        library = Toolchain.with_own(work(build), &read_library!(build, toolchain, &1))
        install!(:erlang.term_to_binary({key, library}), cache)
        library
    end
  end

  # What is in the file, or nil if there is none or it was cut off.
  defp cached(path) do
    with {:ok, data} <- File.read(path), do: :erlang.binary_to_term(data), else: (_ -> nil)
  rescue
    ArgumentError -> nil
  end

  @doc "Like `library!/2`, in the directory `work` and without a cache."
  def read_library!(build, toolchain, work) do
    File.rm_rf!(work)
    stage!(build, work, [])

    options = %{structs: build.structs, untagged: build.untagged, also: also(build)}

    read = &Library.read(work, build.namespaces, options, &1)

    case Toolchain.with_store(toolchain, work, read) do
      {:ok, library} -> library
      {:error, message} -> blood_error!(build, message, fn _ -> nil end)
    end
  end

  # Names that `namespace.*` does not include. Asking for them here saves a second question.
  defp also(build) do
    services =
      for {_, text} <- contents(build),
          [_, service] <- Regex.scan(~r/^\s*(?:pub\s+)?service\s+(\w+)/m, text),
          namespace <- build.namespaces,
          do: "#{namespace}.#{service}.send"

    if(beam?(build), do: ["beam.*"], else: []) ++ Enum.uniq(services)
  end

  # Whether the source uses the package with the types of the VM.
  defp beam?(build), do: Enum.any?(contents(build), fn {_, text} -> text =~ ~r/\bbeam\./ end)

  @doc "Builds the library unless it exists, and returns its file name without the extension."
  def build!(%__MODULE__{} = build, library, natives, file) do
    toolchain = toolchain!(file)
    code = Codegen.generate(natives, library.types, hd(build.namespaces), build.module)
    name = "#{build.module}-#{digest(build, code, toolchain)}"
    ebin = Mix.Project.compile_path()

    if not File.regular?(Path.join(ebin, name <> ".so")) do
      Mix.shell().info("Compiling Blood for #{inspect(build.module)}")
      so = in_work(build, &File.read!(compile!(build, library, natives, toolchain, &1)))
      install!(so, Path.join(ebin, name <> ".so"))
    end

    prune(build, name)
    {name, environment(build, toolchain)}
  end

  @doc "Installs a library that was built elsewhere. Returns the same as `build!/4`."
  def install_precompiled!(%__MODULE__{} = build, so) do
    name = "#{build.module}-#{digest([so])}"
    path = Path.join(Mix.Project.compile_path(), name <> ".so")
    if not File.regular?(path), do: install!(so, path)
    prune(build, name)
    {name, {:precompiled, {Precompiled.source_digest(build), Precompiled.wanted()}}}
  end

  defp prune(build, name) do
    for old <- Toolchain.wildcard(Mix.Project.compile_path(), "#{build.module}-*.so"),
        Path.basename(old, ".so") != name,
        do: File.rm(old)
  end

  @doc "Whether something changed since `build!/4` returned `{name, environment}`."
  def stale?(%__MODULE__{} = build, {name, {:precompiled, source}}) do
    {Precompiled.source_digest(build), Precompiled.wanted()} != source or
      not File.regular?(Path.join(Mix.Project.compile_path(), name <> ".so"))
  end

  def stale?(%__MODULE__{} = build, {name, environment}) do
    case Toolchain.find() do
      {:ok, toolchain} ->
        environment(build, toolchain) != environment or
          not File.regular?(Path.join(Mix.Project.compile_path(), name <> ".so"))

      # Nothing can be rebuilt here, so keep what an earlier build stage left.
      {:error, _} ->
        false
    end
  end

  @doc "Builds in `work`, which is emptied first, and returns the path of the library."
  def compile!(build, library, natives, toolchain, work) do
    {blood, c} =
      code = Codegen.generate(natives, library.types, hd(build.namespaces), build.module)

    File.rm_rf!(work)
    stage!(build, work, [Codegen.bindings()])
    write!(Path.join([work, Codegen.bindings(), "bindings.blood"]), blood)
    write!(Path.join(work, "nif.c"), c)

    Toolchain.with_store(
      toolchain,
      work,
      &blood!(build, &1, work, fn line -> Codegen.native_at_line(natives, blood, line) end)
    )

    link!(toolchain, work, digest(build, code, toolchain))
  end

  defp toolchain!(file) do
    case Toolchain.find() do
      {:ok, toolchain} ->
        toolchain

      {:error, message} ->
        fail!(file, 0, message <> "\n\nRun `mix hemoplague.doctor` to check your setup.")
    end
  end

  defp work(build), do: Path.join([Mix.Project.app_path(), "hemoplague", inspect(build.module)])

  # Before Mix 1.18, two builds of a project can run at once. So each works in a directory of its own,
  # which then takes the place of the last one, for people to look at.
  defp in_work(build, fun) do
    work = work(build)

    Toolchain.with_own(work, fn own ->
      try do
        fun.(own)
      after
        Toolchain.replace(own, work)
      end
    end)
  end

  # The user's sources become a Blood package of their own, without the `ffi` permission. The
  # Blood compiler then refuses C calls, `std.Unsafe`, I/O and threads in them. Only the generated
  # package may export. If the source is a package already, this `Dep` still allows it nothing,
  # whatever its own manifest asks for. Sources keep their relative paths, which Blood shows in errors and traps.
  defp stage!(build, work, others) do
    bindings = Codegen.bindings()
    contents = contents(build)
    %{root: root, name: name} = build.package || %{root: source_root(contents), name: "native"}

    for {path, text} <- contents, do: write!(Path.join(work, path), text)

    beam = if beam?(build), do: ["beam"], else: []
    if beam != [], do: stage_beam!(work)

    write!(
      Path.join(work, "workspace.blood"),
      "Workspace { members: [#{Enum.map_join([root | others] ++ beam, ", ", &inspect/1)}] }\n"
    )

    manifest = Path.join(root, "package.blood")

    write!(
      Path.join(work, manifest),
      if(build.package,
        do: manifest |> File.read!() |> with_deps(beam),
        else:
          "Package { name: \"native\", deps: [#{Enum.map_join(beam, &"Dep { name: #{inspect(&1)} }")}] }\n"
      )
    )

    # Blood reads the versions of dependencies from the top of the workspace.
    if File.regular?(lock(build)),
      do: File.cp!(lock(build), Path.join(work, "package.lock"))

    # Since 0.0.26, a package must list each one whose types it uses, and the bindings use those of
    # the source, which can be from any of its dependencies.
    deps =
      ["Dep { name: \"#{name}\", caps: [] }"] ++
        for(_ <- beam, do: "Dep { name: \"beam\", caps: [], allow_ffi: true }") ++ locked(build)

    write!(Path.join([work, bindings, "package.blood"]), """
    Package {
        name: "#{bindings}"
        deps: [#{Enum.join(deps, ", ")}]
        ffi: .Some { value: Ffi { symbols: ["hp_*"] } }
    }
    """)
  end

  # They cannot be the name of a namespace.
  @keywords ~w(break const continue else ensures enum false fn for if let loop match move mut
               namespace priv region requires return self struct test true while)

  @doc "The namespace for code without one, from the name of its module."
  def namespace(module) do
    name = module |> String.split(".") |> List.last() |> Macro.underscore()
    if name in @keywords, do: name <> "_native", else: name
  end

  @doc "The name that a manifest gives its own package, or nil."
  def package_name(manifest) do
    # Only what is directly in `Package { ... }`: a `Dep { ... }` has a name, too.
    {own, _} =
      manifest
      |> blank([])
      |> :binary.bin_to_list()
      |> Enum.map_reduce(0, fn
        char, depth when char in ~c"{[(" -> {char, depth + 1}
        char, depth when char in ~c"}])" -> {char, depth - 1}
        char, depth -> {if(depth > 1, do: ?\s, else: char), depth}
      end)

    with [{at, _}] <- Regex.run(~r/\bname:/, :binary.list_to_bin(own), return: :index),
         [_, name] <- Regex.run(~r/\Gname:\s*"([A-Za-z0-9_.-]+)"/, manifest, offset: at),
         do: name
  end

  # A manifest with spaces for its comments and strings, except those in `keep`.
  defp blank(manifest, keep) do
    Regex.replace(~r{"(?:\\.|[^"\\])*"|//[^\n]*}, manifest, fn text ->
      if text in keep, do: text, else: String.duplicate(" ", byte_size(text))
    end)
  end

  # Adds `beam` to a manifest of the user, on a line that is there so that lines keep their numbers.
  # They cannot write it themselves: `blood pkg lock` refuses it, as it is not in their directory.
  defp with_deps(manifest, []), do: manifest

  defp with_deps(manifest, ["beam"]) do
    dep = "Dep { name: \"beam\" }"
    code = blank(manifest, ["\"beam\""])

    insert = fn {at, length}, text ->
      {before, rest} = :erlang.split_binary(manifest, at + length)
      before <> text <> rest
    end

    cond do
      code =~ ~r/\bname:\s*"beam"/ ->
        manifest

      found = Regex.run(~r/\bdeps:\s*\[/, code, return: :index) ->
        insert.(hd(found), dep <> ", ")

      found = Regex.run(~r/\bPackage\s*\{/, code, return: :index) ->
        insert.(hd(found), " deps: [#{dep}], ")

      true ->
        manifest
    end
  end

  # A `Dep` for each package in the lock. Blood compares it with the lock, so it must ask for the
  # same revision in the same way.
  defp locked(build) do
    text = if File.regular?(lock(build)), do: File.read!(lock(build)), else: ""

    for [_, entry] <- Regex.scan(~r/\bLockedDep \{(.*?)\n\s*\}/s, text) do
      fields =
        for [_, key, value] <- Regex.scan(~r/^\s*(\w+): "(.*)"\s*$/m, entry),
            into: %{},
            do: {key, value}

      {kind, revision} =
        case fields do
          %{"ref" => "refs/tags/" <> tag} -> {"tag", tag}
          %{"ref" => "refs/heads/" <> branch} -> {"branch", branch}
          _ -> {"rev", fields["rev"] || fields["commit"]}
        end

      path = if fields["path"], do: ", path: \"#{fields["path"]}\""

      "Dep { name: \"#{fields["name"]}\", caps: [], " <>
        "source: .Git { url: \"#{fields["url"]}\", #{kind}: \"#{revision}\"#{path} } }"
    end
  end

  defp stage_beam!(work) do
    for file <- ["package.blood", "beam.blood"] do
      text = File.read!(Application.app_dir(:hemoplague, Path.join("priv/blood/beam", file)))
      write!(Path.join([work, "beam", file]), text)
    end
  end

  defp source_root(contents) do
    contents
    |> Enum.map(fn {path, _} -> path |> Path.dirname() |> Path.split() end)
    |> Enum.reduce(fn path, common ->
      Enum.zip(path, common) |> Enum.take_while(fn {a, b} -> a == b end) |> Enum.map(&elem(&1, 0))
    end)
    |> case do
      [] -> "."
      parts -> Path.join(parts)
    end
  end

  defp blood!(build, toolchain, work, native_at_line) do
    args =
      ["build", Codegen.bindings(), "--release", "--emit", "staticlib"] ++
        ["--rt-prefix", "hemoplague", "--emit-header", "exports.h", "-o", "libblood.a"] ++
        if(toolchain.target,
          do: ["--target", Toolchain.blood_target(toolchain.target)],
          else: []
        ) ++
        if(build.optimize, do: ["--opt", to_string(build.optimize)], else: [])

    case Toolchain.run_blood(toolchain.blood.path, args,
           cd: work,
           store: toolchain.store,
           cpu: toolchain.cpu
         ) do
      {_, 0} -> :ok
      {output, _} -> blood_error!(build, String.trim(output), native_at_line)
    end
  end

  # -z nodelete: Blood's runtime registers a destructor with every thread that allocates. If the VM
  # unloaded the library, the exit of such a thread would jump to unmapped memory.
  defp link!(toolchain, work, digest) do
    support = Application.app_dir(:hemoplague, "priv/include")

    # Only Linux can be a target.
    system = if toolchain.target, do: {:unix, :linux}, else: :os.type()

    args =
      toolchain.cc.args ++
        ["-std=c11", "-O2", "-Wall", "-Wextra", "-fPIC", "-fvisibility=hidden"] ++
        if(toolchain.warn_slow, do: ["-DHP_WARN_SLOW"], else: []) ++
        ["-DHP_BUILD=\"#{digest}\"", "-I", toolchain.include, "-I", support] ++
        ["-o", "nif.so", "nif.c", "libblood.a"] ++ link_flags(system)

    case Toolchain.run(toolchain.cc.path, args, cd: work) do
      {_, 0} ->
        Path.join(work, "nif.so")

      {output, status} ->
        raise "#{toolchain.cc.path} failed with status #{status} on the NIF wrapper that " <>
                "Hemoplague generated in #{Toolchain.shared(work)}. Please report this.\n\n#{output}"
    end
  end

  # macOS has no such flag. The C code holds the library open there, see hp_pin.
  defp link_flags({:unix, :darwin}),
    do: ["-bundle", "-undefined", "dynamic_lookup", "-Wl,-exported_symbol,_nif_init"]

  defp link_flags(_) do
    ["-shared", "-Wl,--exclude-libs,ALL", "-Wl,-z,nodelete", "-Wl,-z,relro", "-Wl,-z,now"] ++
      ["-lm", "-lpthread", "-ldl"]
  end

  # A rename is atomic, so an interrupted build cannot leave half a library behind.
  defp install!(library, target) do
    temporary = Toolchain.own(target)
    File.mkdir_p!(Path.dirname(target))
    File.write!(temporary, library)
    File.rename!(temporary, target)
  end

  defp unshared(output) do
    if output =~ ~r/no impl of `(Portable|Shareable)`/ do
      "A resource contains something that threads cannot share, such as a `std.cell.Cell`, or " <>
        "that is only borrowed, such as `[u8]`. Use the types of `std.sync` for the former, and " <>
        "an owned type such as `Vec<u8>` for the latter.\n\n"
    else
      ""
    end
  end

  # Points at the `.blood` file, or at the declaration if the error is in a generated export.
  defp blood_error!(build, output, native_at_line) do
    generated = Path.join(Codegen.bindings(), "bindings.blood")

    case Regex.run(~r/ at ((?:(?! at )[^\n])+?\.blood):(\d+):\d+/, output) do
      [_, ^generated, line] ->
        case native_at_line.(String.to_integer(line)) do
          nil ->
            fail!(
              first(build),
              0,
              "the Blood compiler refused generated code\n\n" <> unshared(output) <> output
            )

          native ->
            message = "the Blood compiler refused to bind native #{inspect(native.name)}"
            fail!(native.file, native.line, message <> "\n\n" <> output)
        end

      [_, path, line] ->
        path = if match?({^path, _}, build.inline), do: Path.rootname(path), else: path
        fail!(path, String.to_integer(line), "the Blood compiler refused #{path}\n\n" <> output)

      nil ->
        fail!(first(build), 0, "the Blood compiler failed\n\n" <> output <> advice(build, output))
    end
  end

  defp first(build), do: build |> contents() |> hd() |> elem(0)

  defp advice(%{package: %{root: root}}, output) do
    if output =~ "package.lock" and not (output =~ "edge: capability"),
      do: "\n\nRun `blood pkg lock` in #{root}, and keep package.lock in version control.",
      else: ""
  end

  defp advice(_, _), do: ""

  # Everything that decides what a build gives, besides the declarations in Elixir.
  defp environment(build, toolchain) do
    digest([
      # How this version of Hemoplague reads, generates and builds.
      for(
        module <- [
          __MODULE__,
          Codegen,
          Library,
          Hemoplague.Native,
          Hemoplague.Signature,
          Hemoplague.Type
        ],
        do: module.module_info(:md5)
      ),
      support(),
      for(file <- files(build), do: [file, 0, md5(File.read!(file))]),
      inspect(build.inline, limit: :infinity, printable_limit: :infinity),
      inspect(
        {build.module, build.namespaces, build.optimize, Enum.sort(build.structs), build.untagged}
      ),
      toolchain.blood.banner,
      Enum.join([toolchain.cc.path | toolchain.cc.args], "\0"),
      toolchain.cc.banner,
      to_string(toolchain.target),
      to_string(toolchain.cpu),
      to_string(toolchain.macos),
      to_string(toolchain.warn_slow),
      toolchain.include,
      to_string(:erlang.system_info(:system_architecture)),
      to_string(:erlang.system_info(:version))
    ])
  end

  # The parts of generated code that are always the same.
  defp support do
    for file <-
          :hemoplague
          |> Application.app_dir("priv")
          |> Toolchain.wildcard("{blood,include}/**/*.{blood,h}")
          |> Enum.sort(),
        do: md5(File.read!(file))
  end

  defp digest(build, {blood, c}, toolchain),
    do: digest([environment(build, toolchain), blood, c])

  defp digest(inputs) do
    key = inputs |> Enum.map(&md5/1) |> md5() |> binary_part(0, 8)
    Base.encode16(key, case: :lower)
  end

  # A cache key, not a security check. MD5 needs no extra application.
  defp md5(data), do: :erlang.md5(data)

  defp write!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp fail!(file, line, message),
    do: raise(CompileError, file: file, line: line, description: message)
end
