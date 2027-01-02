defmodule Hemoplague do
  @moduledoc """
  Write NIFs in the [Blood](https://blood-lang.org) programming language.

  Write plain Blood functions, here in `native/math.blood`:

  ```blood
  namespace math

  /// Adds two integers.
  pub fn add(a: i64, b: i64) -> i64 { a + b }
  ```

  and name the file in a module:

      defmodule MyApp.Native do
        use Hemoplague, source: "native/math.blood"
      end

      MyApp.Native.add(20, 22)
      #=> 42

  Every public function of the namespace that Elixir can call becomes a function of the module, with
  its documentation and a typespec. `mix compile` builds the library, and rebuilds it when something
  changes. The build prints which functions it skipped, and why.

  For small functions, write the Blood code into the module with `sigil_B/2` instead of a file.

  To pick functions, rename them or choose their scheduler, declare them with `native/2`. The module
  then has only those, unless you set `discover: true`.

  ## Options of `use Hemoplague`

    * `:source` - a `.blood` file, or a directory whose `.blood` files are compiled together. With a
      `package.blood` at its top, the directory is a Blood package and can have dependencies. The
      path is relative to the root of the project and must be inside it. Required unless the module
      has Blood code in `~B`.
    * `:namespace` - the Blood namespace with the functions. By default, that of the source. It is
      required if the sources have more than one.
    * `:discover` - whether to bind the public functions that no `native` names. By default, only if
      there is no `native` at all.
    * `:schedule` - the default of the option `:schedule` of `native/2`, `:normal`,
      `:dirty_cpu`, `{:dirty_cpu, above: size}` or `:thread`.
    * `:structs` - a map from names of Blood structs to modules of Elixir structs, such as
      `%{"geo.Point" => MyApp.Point}`. Both must have the same fields. Other structs are maps.
      Exceptions work too.
    * `:untagged` - names of Blood enums whose variants have one value each, such as
      `["json.Value"]`. Elixir sees only the value. The first variant that fits is taken.
    * `:precompiled` - the address of a directory with built libraries, for packages whose users
      should not need Blood. See the [guide](precompiled.html).
    * `:optimize` - `0`, `1`, `2`, `3`, `:s` or `:z`, passed to Blood as `--opt`. By default,
      Blood decides.

  ## Configuration

  All settings are optional and belong to the build, for example in `config/config.exs`:

      config :hemoplague,
        blood: "/opt/blood/bin/blood",
        cc: "clang"

    * `:blood` - the Blood compiler. By default, that of the environment variable
      `HEMOPLAGUE_BLOOD`, then `blood` on the `PATH`, then `~/.blood/bin/blood`.
    * `:cc` - the C compiler. By default, that of the environment variable `CC`, then `cc`,
      `clang` or `gcc` on the `PATH`.
      It can have arguments, such as `"clang --target=aarch64-linux-gnu"`.
    * `:target` - the system to build for, if it is not this one: `x86_64-linux-gnu`,
      `x86_64-linux-musl`, `aarch64-linux-gnu` or `aarch64-linux-musl`. It needs `:cc`, except
      for the system that it runs on. The
      environment variable `HEMOPLAGUE_TARGET` does the same.
    * `:cpu` - the processor to build for, such as `"generic"`, `"native"` or `"x86-64-v3"`. By
      default, that of the environment variable `BLOOD_CPU`, then what Blood chooses, which on
      x86-64 needs AVX2. `mix hemoplague.precompile` has a default of its own, see the
      [guide](precompiled.html#processors).
    * `:warn_slow` - whether a native writes a warning to the log when it has held a normal
      scheduler for more than a millisecond in three calls. By default, it does in all environments
      but `:prod`. Mix compiles dependencies in `:prod`, and precompiled libraries never warn.
    * `:build` - `true` to build libraries here even if there are precompiled ones. The environment
      variable `HEMOPLAGUE_BUILD=1` does the same.
    * `:allow_untested_blood` - `true` to build with a version of Blood that this version of
      Hemoplague was not tested with.

  ## Errors

    * `ArgumentError` if an argument does not fit its type. Nothing is truncated or converted.
    * `Hemoplague.TrapError` if the Blood code traps.
    * `ArithmeticError` if a float result is NaN or infinite.
    * `Hemoplague.LoadError` if the library could not be loaded.

  Native code can still take down the VM, for example by exhausting the stack. Read the
  [safety guide](safety.html) before using it in production.
  """

  alias Hemoplague.{Builder, Native, Precompiled}

  @doc false
  defmacro __using__(opts) do
    quote do
      require Hemoplague
      import Hemoplague, only: [native: 1, native: 2, native: 3, native: 4, sigil_B: 2]
      Module.register_attribute(__MODULE__, :hemoplague_natives, accumulate: true)
      @hemoplague_options Hemoplague.__options__!(unquote(opts), __ENV__)
      @before_compile Hemoplague
    end
  end

  @doc """
  Binds a function that is implemented in Blood.

  Its types come from the Blood source, and so does its documentation unless there is a `@doc`.

  ## Options

    * `:function` - the name of the Blood function, if it differs from that in Elixir
    * `:schedule` - `:dirty_cpu` runs the function on a dirty CPU scheduler. Use it for every
      function that can take longer than a millisecond. `:thread` runs it on a thread of its own
      and returns a `Hemoplague.Job` at once, for work that takes seconds. The default is that of
      `use Hemoplague`, which is `:normal`.

      `{:dirty_cpu, above: size}` uses a dirty scheduler only for large calls, which saves small
      ones a few microseconds. The size of a call is that of its arguments added up: the bytes of a
      binary, and the number of elements of a list or map. Binaries directly in a list count with
      their bytes, too. Anything deeper does not count. A binary that does not start at a whole
      byte, as after matching `<<_::1, rest::bits>>`, is copied to measure it, so use `:dirty_cpu`
      if you pass large ones.
    * `:max_steps` - the number of steps after which a call traps with the kind
      `:step_budget_exceeded`, for code that could run for ever or recurse too deeply. A step is
      a small operation, and a round of a short loop takes some 10 to 30, so leave ample room and
      try it with your largest input. Converting arguments and results takes no steps.
    * `:raise` - `true` for functions with a `Result` or `fails`: they return the value alone, and
      raise the error. An error that is an Elixir exception, see `:structs`, is raised as such, and
      any other as an `ErlangError`.

  ## Example

      native :valid?, function: "is_valid", schedule: :dirty_cpu
  """
  defmacro native(name, opts \\ []), do: declare(name, nil, opts)

  @doc """
  Like `native/2`, but also states the types.

  The declaration must match the Blood function exactly, so it is a check and an overview for
  readers. `arguments` is a list of types and `result` is a type, see the
  [type reference](types.html).

  ## Example

      native :add, [:i64, :i64], :i64
  """
  defmacro native(name, arguments, result, opts \\ []),
    do: declare(name, {arguments, result}, opts)

  @doc ~S'''
  Blood code in the Elixir file, for modules without the option `:source`.

      defmodule MyApp.Native do
        use Hemoplague

        ~B"""
        /// Adds two integers.
        pub fn add(a: i64, b: i64) -> i64 { a + b }
        """
      end

  Several blocks in a module are one source. They must come before the first `native`. Without a
  `namespace`, the code gets the last part of the name of the module, such as `native`, or
  `match_native` if that is a keyword of Blood. Errors and
  traps show the line in the Elixir file.
  '''
  defmacro sigil_B({:<<>>, meta, [code]}, []) do
    # The text of a heredoc starts on the line after the sigil.
    line = (meta[:line] || __CALLER__.line) + if(meta[:indentation], do: 1, else: 0)
    quote do: Hemoplague.__inline__(unquote(code), unquote(line), __ENV__)
  end

  defp declare(name, types, opts) do
    quote do
      Hemoplague.__define__(
        Hemoplague.Native.new!(
          Hemoplague.__library__(__ENV__),
          unquote(name),
          unquote(types),
          unquote(opts),
          @hemoplague_options.schedule,
          __ENV__
        )
      )
    end
  end

  @doc false
  defmacro __define__(native) do
    quote bind_quoted: [native: native] do
      @hemoplague_natives native
      types = @hemoplague_options.library.types
      variables = Hemoplague.__variables__(native, __MODULE__)

      if native.doc != "" and Module.get_attribute(__MODULE__, :doc) == nil, do: @doc(native.doc)

      if not Hemoplague.__specified__?(__MODULE__, native) do
        @spec unquote(native.name)(
                unquote_splicing(
                  Enum.map(native.parameters, &Hemoplague.Type.spec(&1.type, types))
                )
              ) ::
                unquote(Hemoplague.__result__(native, types))
      end

      def unquote(native.name)(unquote_splicing(variables)) do
        # Replaced by the NIF when the module is loaded.
        _ = unquote(variables)
        :erlang.nif_error(Hemoplague.LoadError.new(__MODULE__, __hemoplague_load__()))
      end
    end
  end

  @doc false
  # Whether the module has a typespec for the native already.
  def __specified__?(module, native) do
    arity = Native.arity(native)

    Enum.any?(Module.get_attribute(module, :spec) || [], fn {:spec, spec, _} ->
      spec = with {:when, _, [spec, _]} <- spec, do: spec

      match?(
        {:"::", _, [{name, _, arguments} | _]}
        when name == native.name and length(arguments) == arity,
        spec
      )
    end)
  end

  @doc false
  def __result__(%{schedule: :thread}, _), do: quote(do: Hemoplague.Job.t())

  def __result__(%{raise?: true, result: {:result, ok, _}}, types),
    do: Hemoplague.Type.spec(ok, types)

  def __result__(native, types), do: Hemoplague.Type.spec(native.result, types)

  @doc false
  # Documentation shows the names of the Blood parameters.
  def __variables__(native, context) do
    names = Enum.map(native.parameters, &String.trim_leading(&1.name, "_"))

    if "" in names or Enum.uniq(names) != names,
      do: Macro.generate_arguments(length(names), context),
      else: Enum.map(names, &Macro.var(String.to_atom(&1), context))
  end

  @doc false
  defmacro __before_compile__(env) do
    library = __library__(env)
    %{build: build} = options = Module.get_attribute(env.module, :hemoplague_options)
    declared = env.module |> Module.get_attribute(:hemoplague_natives) |> Enum.reverse()
    discover? = if options.discover == nil, do: declared == [], else: options.discover
    found = if discover?, do: discover!(library, declared, options.schedule, env), else: []

    # A NIF replaces all clauses of a function with its name and arity.
    for native <- found, Module.defines?(env.module, {native.name, Native.arity(native)}) do
      fail!(
        env,
        "#{inspect(env.module)} defines #{native.name}/#{Native.arity(native)}, and so does " <>
          "#{library.namespace}.#{native.function}. Rename yours, or give the native another " <>
          "name with `discover: true` and `native :other_name, function: \"#{native.function}\"`"
      )
    end

    natives = declared ++ found
    if natives == [], do: fail!(env, "#{inspect(env.module)} declares no native")
    check_duplicates!(natives)

    for native <- declared, replaced?(env.module, native) do
      fail!(
        native,
        "#{inspect(env.module)} defines #{native.name}/#{Native.arity(native)} itself, and the " <>
          "native would take its place. Rename one of them"
      )
    end

    interface = Precompiled.interface(natives)

    built =
      case options.artifact do
        nil ->
          here(env, fn -> Builder.build!(build, library, natives, env.file) end)

        %{interface: ^interface, so: so} ->
          Builder.install_precompiled!(build, so)

        _ ->
          fail!(env, "the precompiled library of #{inspect(env.module)} has other natives")
      end

    info = %{
      build: build,
      precompiled: options.precompiled,
      interface: interface,
      file: elem(built, 0)
    }

    quote do
      for native <- unquote(Macro.escape(found)), do: Hemoplague.__define__(native)
      for source <- unquote(Builder.files(build)), do: @external_resource(source)

      if unquote(options.precompiled != nil),
        do: @external_resource(unquote(Precompiled.checksums()))

      if unquote(Enum.any?(natives, &(&1.schedule == :thread))) do
        @doc false
        def __hemoplague_cancel__(_ref),
          do: :erlang.nif_error(Hemoplague.LoadError.new(__MODULE__, __hemoplague_load__()))
      end

      # For `mix hemoplague.precompile`.
      @doc false
      def __hemoplague__, do: unquote(Macro.escape(info))

      @on_load :__hemoplague_on_load__

      # A failure must not keep the module from loading: the natives then raise with the reason,
      # and `__mix_recompile__?/0` can still repair the build.
      @doc false
      def __hemoplague_on_load__ do
        _ = __hemoplague_load__()
        :ok
      end

      @doc false
      def __hemoplague_load__ do
        case :code.lib_dir(unquote(options.app)) do
          {:error, _} ->
            {:error, {:bad_lib, ~c"the application #{unquote(options.app)} was not found"}}

          directory ->
            :erlang.load_nif(:filename.join([directory, ~c"ebin", unquote(elem(built, 0))]), 0)
        end
      end

      @doc false
      def __mix_recompile__? do
        Hemoplague.__stale__?(
          unquote(Macro.escape(build)),
          unquote(options.source),
          unquote(Macro.escape(built))
        )
      end
    end
  end

  @doc false
  def __stale__?(build, source, built) do
    # A directory may have gained or lost files.
    (source != nil and sources(source) != build.sources) or Builder.stale?(build, built)
  end

  # Mix takes the line of an error for one in the file of the module, also if it names another file.
  defp here(env, fun) do
    fun.()
  rescue
    error in CompileError ->
      error =
        if Path.extname(error.file || "") == ".blood" do
          place = Enum.join([error.file | Enum.filter([error.line], &(&1 > 0))], ":")
          description = "#{place}: #{error.description}"
          %{error | file: env.file, line: env.line, description: description}
        else
          error
        end

      reraise error, __STACKTRACE__
  end

  # Whether the module has other code for a native that it declares. A NIF replaces all clauses.
  defp replaced?(module, native) do
    case Module.get_definition(module, {native.name, Native.arity(native)}) do
      {_, _, _, [{_, _, _, body}]} ->
        not Enum.any?(
          Macro.prewalker(body),
          &match?({{:., _, [:erlang, :nif_error]}, _, _}, &1)
        )

      {_, _, _, _} ->
        true

      nil ->
        false
    end
  end

  defp discover!(library, declared, schedule, env) do
    bound = Enum.map(declared, & &1.function)
    library = %{library | functions: Map.drop(library.functions, bound)}

    skipped =
      for {name, %{error: reason}} <- Enum.sort(library.functions),
          not (name =~ "."),
          do: {name, reason}

    capital =
      for {name, %{result: _}} <- Enum.sort(library.functions), name =~ ~r/\A[A-Z]\w*\z/ do
        {name,
         "has a name that starts with a capital letter. Name it yourself: " <>
           "`native :#{Macro.underscore(name)}, function: \"#{name}\"`"}
      end

    reserved =
      for {name, %{parameters: parameters}} <- library.functions,
          Native.reserved?(name, length(parameters)) do
        {name,
         "has a name that Elixir keeps for itself. Choose another: " <>
           "`native :other_name, function: \"#{name}\"`"}
      end

    skipped = Enum.sort(skipped ++ capital ++ reserved)
    notes = Enum.map(skipped, fn {name, reason} -> "`#{library.namespace}.#{name}` #{reason}" end)

    case Native.all(library, schedule, env) do
      [] when declared == [] ->
        fail!(
          env,
          Enum.join(
            ["#{library.namespace} has no public function that Elixir can call" | notes],
            "\n  "
          )
        )

      natives ->
        for note <- notes, do: Mix.shell().info("#{inspect(env.module)} skips #{note}")
        natives
    end
  end

  @doc false
  def __options__!(opts, env) do
    allowed =
      [:source, :namespace, :optimize, :schedule, :structs, :untagged, :discover, :precompiled]

    if not (Keyword.keyword?(opts) and Keyword.keys(opts) -- allowed == []) do
      fail!(
        env,
        "use Hemoplague takes the options #{Enum.map_join(allowed, ", ", &inspect/1)}, " <>
          "got: #{inspect(opts)}"
      )
    end

    if not (Atom.to_string(env.module) =~ ~r/\A[A-Za-z0-9_.]+\z/) do
      fail!(env, "the module name #{inspect(env.module)} may only have ASCII letters and digits")
    end

    app = Code.ensure_loaded?(Mix.Project) && Mix.Project.config()[:app]
    if !app, do: fail!(env, "use Hemoplague only works in a Mix project that has an :app")

    optimize = opts[:optimize]

    if optimize not in [nil, 0, 1, 2, 3, :s, :z] do
      fail!(env, ":optimize must be 0, 1, 2, 3, :s or :z, got: #{inspect(optimize)}")
    end

    schedule = Keyword.get(opts, :schedule, :normal)

    if not Native.schedule?(schedule) do
      fail!(env, ":schedule must be #{Native.schedules()}, got: #{inspect(schedule)}")
    end

    if opts[:discover] not in [nil, true, false] do
      fail!(env, ":discover must be true or false, got: #{inspect(opts[:discover])}")
    end

    if not (opts[:namespace] == nil or is_binary(opts[:namespace])) do
      fail!(env, ":namespace must be a string, got: #{inspect(opts[:namespace])}")
    end

    precompiled = opts[:precompiled]

    if precompiled != nil and not (is_binary(precompiled) and precompiled =~ ~r"\Ahttps?://") do
      fail!(env, ":precompiled must be the address of a directory, got: #{inspect(precompiled)}")
    end

    source = if opts[:source] != nil, do: source!(opts[:source], env)
    sources = if source, do: sources(source), else: []
    if source && sources == [], do: fail!(env, "no .blood file was found at #{source}")

    untagged = opts[:untagged] || []

    if not (is_list(untagged) and Enum.all?(untagged, &is_binary/1)) do
      fail!(env, ":untagged must be a list such as [\"geo.Shape\"], got: #{inspect(untagged)}")
    end

    build = %Builder{
      untagged: Enum.sort(untagged),
      module: env.module,
      sources: sources,
      package: package!(source, sources, env),
      optimize: optimize,
      structs: structs!(opts[:structs] || %{}, env)
    }

    %{
      app: app,
      source: source,
      namespace: opts[:namespace],
      schedule: schedule,
      discover: opts[:discover],
      precompiled: precompiled,
      artifact: nil,
      build: build,
      library: nil
    }
  end

  @doc false
  def __inline__(code, line, env) do
    %{build: build} = options = Module.get_attribute(env.module, :hemoplague_options)
    env = %{env | line: line}

    if options.source, do: fail!(env, "a module has either the option :source or ~B, not both")
    if options.library, do: fail!(env, "~B must come before the first `native`")

    # Blank lines keep the numbers of the lines.
    {path, text} = build.inline || {inline_path(env.file), ""}
    text = text <> String.duplicate("\n", max(line - length(String.split(text, "\n")), 0)) <> code
    options = %{options | build: %{build | inline: {path, text}}}
    Module.put_attribute(env.module, :hemoplague_options, options)
  end

  # Traps show this path. Compilation errors leave the extension out.
  defp inline_path(file) do
    case file |> Path.relative_to_cwd() |> Path.safe_relative() do
      {:ok, path} -> path <> ".blood"
      :error -> Path.basename(file) <> ".blood"
    end
  end

  @doc false
  # The library is read when the first declaration needs it, after all inline code.
  def __library__(env) do
    case Module.get_attribute(env.module, :hemoplague_options) do
      %{library: nil} = options ->
        build = namespaces!(options.build, options.namespace, env)
        artifact = Precompiled.find!(build, options.precompiled, env.file)

        library =
          if artifact,
            do: artifact.library,
            else: here(env, fn -> Builder.library!(build, env.file) end)

        check_structs!(library, env)
        options = %{options | build: build, library: library, artifact: artifact}
        Module.put_attribute(env.module, :hemoplague_options, options)
        library

      %{library: library} ->
        library
    end
  end

  defp structs!(structs, env) do
    if is_map(structs) and Enum.all?(structs, fn {k, v} -> is_binary(k) and is_atom(v) end),
      do: structs,
      else:
        fail!(
          env,
          ":structs must be a map such as %{\"geo.Point\" => MyApp.Point}, got: #{inspect(structs)}"
        )
  end

  # A Blood struct and its Elixir struct must have the same fields: every other one would get lost.
  defp check_structs!(library, env) do
    for {name, %{module: module, fields: fields}} when module != nil <- library.types do
      with {:error, reason} <- Code.ensure_compiled(module) do
        fail!(
          env,
          "#{inspect(module)}, given in :structs for #{name}, could not be loaded: #{reason}"
        )
      end

      if not function_exported?(module, :__struct__, 0),
        do: fail!(env, "#{inspect(module)}, given in :structs for #{name}, is not a struct")

      expected = fields |> Enum.map(& &1.atom) |> Enum.sort()

      actual =
        ((module.__struct__() |> Map.from_struct() |> Map.keys()) -- [:__exception__])
        |> Enum.sort()

      if expected != actual do
        fail!(
          env,
          "%#{inspect(module)}{} has the fields #{inspect(actual)}, but #{name} has #{inspect(expected)}"
        )
      end
    end
  end

  defp source!(source, env) do
    if not is_binary(source) do
      fail!(env, ":source must be a path such as \"native/math.blood\", got: #{inspect(source)}")
    end

    case Path.safe_relative(source) do
      {:ok, path} when path not in ["", "."] -> path
      _ -> fail!(env, ":source must be a path inside the project, got: #{inspect(source)}")
    end
  end

  # Tests of Blood code are not part of the library.
  defp sources(source) do
    if File.dir?(source),
      do:
        source
        |> Hemoplague.Toolchain.wildcard("**/*.blood")
        |> Enum.filter(&(File.regular?(&1) and not (&1 =~ ~r"(_tests|_spec|/tests)\.blood\z"))),
      else: Enum.filter([source], &(Path.extname(&1) == ".blood" and File.regular?(&1)))
  end

  # The Blood package that the source is, or nil for plain files.
  defp package!(source, sources, env) do
    manifests = Enum.filter(sources, &(Path.basename(&1) in ["package.blood", "workspace.blood"]))

    cond do
      manifests == [] ->
        nil

      manifests == [Path.join(source, "package.blood")] ->
        case source |> Path.join("package.blood") |> File.read!() |> Builder.package_name() do
          nil -> fail!(env, "#{source}/package.blood has no line with the name of the package")
          name -> %{root: source, name: name}
        end

      true ->
        fail!(
          env,
          "a source can have one package.blood, in its top directory, and no workspace.blood. " <>
            "Found: #{Enum.join(manifests, ", ")}"
        )
    end
  end

  # The one to bind comes first.
  defp namespaces!(build, chosen, env) do
    contents = Builder.contents(build)

    if contents == [] do
      fail!(env, "use Hemoplague needs the option :source, or Blood code in ~B")
    end

    found =
      for {_, text} <- contents,
          [_, name] <- Regex.scan(~r/^\s*namespace\s+([A-Za-z0-9_.]+)/m, text),
          uniq: true,
          do: name

    if found == [] and build.inline != nil do
      name = chosen || Builder.namespace(inspect(env.module))
      {path, text} = build.inline
      %{build | inline: {path, "namespace #{name}; " <> text}, namespaces: [name]}
    else
      %{build | namespaces: choose!(chosen, found, contents, env)}
    end
  end

  defp choose!(chosen, found, contents, env) do
    cond do
      found == [] ->
        fail!(
          env,
          "#{contents |> hd() |> elem(0)} needs a namespace. Start it with a line such as `namespace math`"
        )

      chosen in found ->
        [chosen | List.delete(found, chosen)]

      chosen != nil ->
        fail!(
          env,
          ":namespace must be one of those in the sources: #{Enum.join(found, ", ")}. " <>
            "Got: #{inspect(chosen)}"
        )

      match?([_], found) ->
        found

      true ->
        fail!(
          env,
          "the sources have several namespaces: #{Enum.join(found, ", ")}. " <>
            "Pick one with the option :namespace"
        )
    end
  end

  defp check_duplicates!(natives) do
    Enum.reduce(natives, MapSet.new(), fn native, seen ->
      key = {native.name, Native.arity(native)}

      if key in seen do
        fail!(native, "native #{native.name}/#{Native.arity(native)} is declared twice")
      end

      MapSet.put(seen, key)
    end)
  end

  defp fail!(%{file: file, line: line}, message),
    do: raise(CompileError, file: file, line: line, description: message)
end
