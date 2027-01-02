defmodule Hemoplague.Native do
  @moduledoc false
  # One function of a binding: a Blood function and how Elixir calls it.

  alias Hemoplague.{Library, Type}

  @enforce_keys [:name, :function, :parameters, :result, :fails?, :doc, :schedule, :file, :line]
  # The largest number that fits everywhere.
  @max 0x7FFFFFFFFFFFFFFF

  # `needs` are `:vm` and `{:sender, service, type of the messages}`.
  defstruct @enforce_keys ++ [needs: [], raise?: false, max_steps: nil]

  @doc "Whether an option `:schedule` is valid. `schedules/0` says what is."
  def schedule?({:dirty_cpu, [above: size]}), do: is_integer(size) and size in 0..@max
  def schedule?(schedule), do: schedule in [:normal, :dirty_cpu, :thread]
  def schedules, do: ":normal, :dirty_cpu, {:dirty_cpu, above: size} or :thread"

  # Names end up in generated Blood and C, so only plain identifiers get through.
  @name ~r/\A[a-z_][A-Za-z0-9_]*[?!]?\z/

  @doc """
  Binds the Blood function that a `native` declaration names.

  `declared` is `nil` or `{arguments, result}`, which must then be the types of the function.
  """
  def new!(library, name, declared, opts, schedule, env) do
    fail = fn message ->
      raise CompileError, file: env.file, line: env.line, description: message
    end

    if not (is_atom(name) and Atom.to_string(name) =~ @name) do
      fail.("the name of a native must be an atom such as :add, got: #{inspect(name)}")
    end

    opts =
      case Keyword.keyword?(opts) &&
             Keyword.validate(opts, [:function, :max_steps, schedule: schedule, raise: false]) do
        {:ok, opts} ->
          opts

        _ ->
          fail.(
            "native #{inspect(name)} takes the options :function, :schedule, :max_steps and " <>
              ":raise, got: #{inspect(opts)}"
          )
      end

    if not schedule?(opts[:schedule]) do
      fail.(
        ":schedule of native #{inspect(name)} must be #{schedules()}, " <>
          "got: #{inspect(opts[:schedule])}"
      )
    end

    if not is_boolean(opts[:raise]) do
      fail.(
        ":raise of native #{inspect(name)} must be true or false, got: #{inspect(opts[:raise])}"
      )
    end

    steps = opts[:max_steps]

    if Keyword.has_key?(opts, :max_steps) and not (is_integer(steps) and steps in 1..@max) do
      fail.(
        ":max_steps of native #{inspect(name)} must be an integer from 1 to #{@max}, " <>
          "got: #{inspect(steps)}"
      )
    end

    function = opts[:function] || Atom.to_string(name)

    if not is_binary(function) do
      fail.(
        "native #{inspect(name)} needs the name of its Blood function, such as " <>
          "function: \"is_valid\", got: #{inspect(function)}"
      )
    end

    path = "#{library.namespace}.#{function}"

    case library.functions[function] do
      nil ->
        hint =
          case nearest(function, Map.keys(library.functions)) do
            nil -> ""
            other -> ". Did you mean #{inspect(other)}?"
          end

        fail.("native #{inspect(name)}: Blood has no public function `#{path}`#{hint}")

      %{error: reason} = found ->
        fail.(
          "native #{inspect(name)} cannot be bound: `#{path}` #{reason}\n\n    #{found.signature}"
        )

      found ->
        actual =
          {Enum.map(found.parameters, &Type.notation(&1.type)), Type.notation(found.result)}

        if declared not in [nil, actual] do
          fail.(
            "native #{inspect(name)} does not match its Blood function\n\n    " <>
              "#{found.signature}\n\n" <>
              "Declare it as #{declaration(name, actual)}, or leave the types out"
          )
        end

        if opts[:raise] and not match?({:result, _, _}, found.result) do
          fail.(
            "native #{inspect(name)} has the option :raise, but its Blood function has no " <>
              "error to raise\n\n    #{found.signature}"
          )
        end

        native = new(name, function, found, opts[:schedule], env)
        %{native | raise?: opts[:raise] == true, max_steps: steps}
    end
  end

  @doc "Binds every function directly in the namespace that Elixir can call."
  def all(%Library{} = library, schedule, env) do
    for {function, %{result: _} = found} <- Enum.sort(library.functions),
        function =~ @name and not reserved?(function, length(found.parameters)),
        do: new(String.to_atom(function), function, found, schedule, env)
  end

  @doc "Whether Elixir refuses a definition of this name."
  def reserved?("when", 2), do: true
  def reserved?("module_info", arity), do: arity in [0, 1]
  def reserved?("__info__", 1), do: true
  def reserved?(_, _), do: false

  defp new(name, function, found, schedule, env) do
    %__MODULE__{
      name: name,
      function: function,
      parameters: found.parameters,
      result: found.result,
      fails?: found.fails?,
      doc: found.doc,
      schedule: schedule,
      needs: found.needs,
      file: env.file,
      line: env.line
    }
  end

  def arity(%__MODULE__{parameters: parameters}), do: length(parameters)

  @doc "Whether the C compiler can call the function without converting terms in Blood."
  def direct?(%__MODULE__{} = native) do
    native.result in Type.scalars() and native.needs == [] and
      Enum.all?(native.parameters, &Type.direct?(&1.type))
  end

  defp declaration(name, {arguments, result}),
    do: "`native #{inspect(name)}, #{inspect(arguments)}, #{inspect(result)}`"

  defp nearest(name, names) do
    names
    |> Enum.map(&{String.jaro_distance(name, &1), &1})
    |> Enum.max(fn -> {0, nil} end)
    |> then(fn {distance, name} -> if distance > 0.75, do: name end)
  end
end
