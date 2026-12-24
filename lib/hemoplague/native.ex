defmodule Hemoplague.Native do
  @moduledoc false
  # One function of a binding: a Blood function and how Elixir calls it.

  alias Hemoplague.{Library, Type}

  @enforce_keys [:name, :function, :parameters, :result, :fails?, :doc, :schedule, :file, :line]
  # `needs` are `:vm` and `{:sender, service, type of the messages}`.
  defstruct @enforce_keys ++ [needs: [], raise?: false]

  @schedules [:normal, :dirty_cpu, :thread]
  def schedules, do: @schedules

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
             Keyword.validate(opts, [:function, schedule: schedule, raise: false]) do
        {:ok, opts} ->
          opts

        _ ->
          fail.(
            "native #{inspect(name)} takes the options :function, :schedule and :raise, " <>
              "got: #{inspect(opts)}"
          )
      end

    if opts[:schedule] not in @schedules do
      fail.(
        ":schedule of native #{inspect(name)} must be :normal, :dirty_cpu or :thread, " <>
          "got: #{inspect(opts[:schedule])}"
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

        %{new(name, function, found, opts[:schedule], env) | raise?: opts[:raise] == true}
    end
  end

  @doc "Binds every function directly in the namespace that Elixir can call."
  def all(%Library{} = library, schedule, env) do
    for {function, %{result: _} = found} <- Enum.sort(library.functions),
        function =~ @name,
        do: new(String.to_atom(function), function, found, schedule, env)
  end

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
