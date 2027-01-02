defmodule Hemoplague.Type do
  @moduledoc false
  # The types that cross between Elixir and Blood:
  #
  #   :i8 .. :u64, :f32, :f64, :bool, :unit
  #   :string (str)             :string_view (view str)
  #   :binary (Vec<u8>)         :binary_view ([u8])
  #   :integer (std.bigint.BigInt), :pid, :term, :value, :iodata (of the package `beam`)
  #   {:list, t} (Vec<t>)       {:list_view, t} ([t])
  #   {:option, t}, {:tuple, ts}, {:map, k, v}, {:result, t, e}, {:view, t}
  #   {:struct, name}, {:enum, name}, {:refined, name, base}, {:resource, name}
  #
  # Names are those of Blood in full. `types` maps them to their definitions.

  @integers for signed <- [true, false],
                bits <- [8, 16, 32, 64],
                into: %{},
                do:
                  {:"#{if signed, do: "i", else: "u"}#{bits}",
                   if(signed,
                     do: {-Integer.pow(2, bits - 1), Integer.pow(2, bits - 1) - 1},
                     else: {0, Integer.pow(2, bits) - 1}
                   )}

  @floats [:f32, :f64]
  @scalars ~w(i8 i16 i32 i64 u8 u16 u32 u64 f32 f64 bool)a

  defguard is_integer_type(type) when is_map_key(@integers, type)
  defguard is_float_type(type) when type in @floats
  defguard is_number_type(type) when is_integer_type(type) or is_float_type(type)
  defguard is_scalar(type) when type in @scalars

  def scalars, do: @scalars

  @doc "Whether an argument crosses the C ABI as it is, instead of as an Erlang term."
  def direct?({:list_view, type}) when is_number_type(type), do: true
  def direct?(type), do: type in [:binary_view | @scalars]

  @doc "How a type is written in a `native` declaration."
  def notation(type) when type in [:string, :string_view], do: :string
  def notation(type) when type in [:binary, :binary_view], do: :binary
  def notation(:unit), do: :ok
  def notation(type) when is_atom(type), do: type
  def notation({list, type}) when list in [:list, :list_view], do: {:list, notation(type)}
  def notation({:option, type}), do: {:option, notation(type)}
  def notation({:view, type}), do: notation(type)
  def notation({:tuple, types}), do: {:tuple, Enum.map(types, &notation/1)}
  def notation({:map, key, value}), do: {:map, notation(key), notation(value)}
  def notation({:result, ok, error}), do: {:result, notation(ok), notation(error)}
  def notation({:refined, name, _}), do: name
  def notation({_, name}), do: name

  @doc "The types directly inside a type."
  def children(type, types) do
    case type do
      {kind, name} when kind in [:struct, :enum] -> inner(types[name])
      {:resource, _} -> []
      {:refined, _, base} -> [base]
      {:tuple, elements} -> elements
      {_, left, right} -> [left, right]
      {_, inner} -> [inner]
      _ -> []
    end
  end

  @doc "Whether a value of the type is or contains a resource."
  def resource?(type, types),
    do: [type] |> closure(types) |> Enum.any?(&match?({:resource, _}, &1))

  @doc "Whether a value of the type can contain another one of it."
  def recursive?({kind, _} = type, types) when kind in [:struct, :enum],
    do: type in (type |> children(types) |> closure(types))

  def recursive?(_, _), do: false

  @doc "`types` without this one and those that contain each other with it, which a description leaves out."
  def outside({_, name}, types) do
    inside = reach([name], &names([&1], types), %{})

    containing =
      for {outer, names} <- inside, inner <- names, reduce: %{} do
        found -> Map.update(found, inner, [outer], &[outer | &1])
      end

    Map.drop(types, Map.keys(reach([name], &Map.get(containing, &1, []), %{})))
  end

  # All names that can be reached from others, each with its next ones.
  defp reach([], _, seen), do: seen
  defp reach([name | rest], next, seen) when is_map_key(seen, name), do: reach(rest, next, seen)

  defp reach([name | rest], next, seen) do
    names = next.(name)
    reach(names ++ rest, next, Map.put(seen, name, names))
  end

  # The structs and enums directly in those of these names, also in a list and so on.
  defp names(outer, types) do
    for(name <- outer, type <- inner(types[name]), do: type) |> Enum.flat_map(&named(&1, types))
  end

  defp named({kind, name}, types) when kind in [:struct, :enum],
    do: if(is_map_key(types, name), do: [name], else: [])

  defp named(type, types), do: type |> children(types) |> Enum.flat_map(&named(&1, types))

  @doc "These types and all that are inside of them, each once."
  def closure(found, types), do: closure(found, types, [], MapSet.new())
  defp closure([], _, found, _), do: Enum.reverse(found)

  defp closure([type | rest], types, found, seen) do
    if type in seen,
      do: closure(rest, types, found, seen),
      else: closure(children(type, types) ++ rest, types, [type | found], MapSet.put(seen, type))
  end

  @doc "The types in a definition."
  def inner(%{kind: :struct, fields: fields}), do: Enum.map(fields, & &1.type)
  def inner(%{kind: :refined, base: base}), do: [base]

  def inner(%{kind: :enum, variants: variants}) do
    Enum.flat_map(variants, fn
      %{payload: :none} -> []
      %{payload: {:bare, type}} -> [type]
      %{payload: {:positional, types}} -> types
      %{payload: {:named, fields}} -> Enum.map(fields, & &1.type)
    end)
  end

  def inner(_), do: []

  def signed?(type) when is_integer_type(type), do: elem(@integers[type], 0) < 0

  @doc "The type as written in Blood."
  def blood(type) when is_scalar(type), do: Atom.to_string(type)
  def blood(:unit), do: "()"
  def blood(:string), do: "str"
  def blood(:string_view), do: "view str"
  def blood(:binary), do: "Vec<u8>"
  def blood(:binary_view), do: "[u8]"
  def blood(:integer), do: "std.bigint.BigInt"
  def blood(:pid), do: "beam.Pid"
  def blood(:term), do: "beam.Term"
  def blood(:value), do: "beam.Value"
  def blood(:iodata), do: "beam.Iodata"
  def blood({:list, type}), do: "Vec<#{blood(type)}>"
  def blood({:list_view, type}), do: "[#{blood(type)}]"
  def blood({:option, type}), do: "Option<#{blood(type)}>"
  def blood({:view, type}), do: "view #{blood(type)}"
  def blood({:tuple, types}), do: "(#{Enum.map_join(types, ", ", &blood/1)})"
  def blood({:map, key, value}), do: "Map<#{blood(key)}, #{blood(value)}>"
  def blood({:result, ok, error}), do: "Result<#{blood(ok)}, #{blood(error)}>"
  def blood({:refined, name, _}), do: name
  def blood({kind, name}) when kind in [:struct, :enum, :resource], do: name

  @doc "The type that owns its data, which is what a decoder makes."
  def owned(:string_view), do: :string
  def owned(:binary_view), do: :binary
  def owned({:list_view, type}), do: {:list, type}
  def owned({:view, type}), do: owned(type)
  def owned(type), do: type

  @doc "The C types that carry one scalar or a slice of numbers across Blood's C ABI."
  def c_abi(:binary_view), do: ["const uint8_t *", "size_t"]
  def c_abi({:list_view, type}), do: ["const #{c(type)} *", "size_t"]
  def c_abi(type), do: [c(type)]

  @doc "The C type of a scalar."
  def c(:f32), do: "float"
  def c(:f64), do: "double"
  def c(:bool), do: "bool"
  def c(type) when is_integer_type(type), do: c_integer(Atom.to_string(type))

  defp c_integer("i" <> bits), do: "int#{bits}_t"
  defp c_integer("u" <> bits), do: "uint#{bits}_t"

  @doc "What a caller must pass, to complete the sentence `argument 1 must be ...`."
  def describe(type, types \\ %{})
  def describe(:f64, _), do: "a float (f64)"
  def describe(:f32, _), do: "a float within the range of f32"
  def describe(:bool, _), do: "a boolean"
  def describe(:integer, _), do: "an integer"
  def describe(:pid, _), do: "the pid of a process on this node"
  def describe(:term, _), do: "a term"
  def describe(:value, _), do: "a term with at most 64 levels"
  def describe(:iodata, _), do: "iodata"
  def describe(type, _) when type in [:string, :string_view], do: "a string of valid UTF-8"
  def describe(type, _) when type in [:binary, :binary_view], do: "a binary"

  def describe(type, _) when is_integer_type(type) do
    {min, max} = @integers[type]
    "an integer from #{min} to #{max} (#{type})"
  end

  def describe({list, type}, types) when list in [:list, :list_view],
    do: "a list, each element #{describe(type, types)}"

  def describe({:option, type}, types), do: "nil or #{describe(type, types)}"
  def describe({:view, type}, types), do: describe(type, types)

  def describe({:tuple, elements}, types),
    do: "a tuple {#{Enum.map_join(elements, ", ", &describe(&1, types))}}"

  def describe({:map, key, value}, types),
    do: "a map, each key #{describe(key, types)} and each value #{describe(value, types)}"

  def describe({:refined, name, base}, types),
    do: "#{describe(base, types)} with #{types[name].condition}"

  def describe({:resource, name}, _), do: "a reference to a #{name}"

  def describe({:struct, name}, types) do
    case types[name] do
      %{fields: []} = struct -> inspect(struct.atom)
      %{module: nil, fields: fields} -> "a map with exactly the keys #{keys(fields)} (#{name})"
      %{module: module} -> "a %#{inspect(module)}{} (#{name})"
    end
  end

  # An enum that contains itself.
  def describe({:enum, name}, types) when not is_map_key(types, name), do: "a #{name}"

  def describe({:enum, name}, types) do
    # Structs are not described further.
    outside = outside({:enum, name}, types)

    inside =
      Map.filter(types, fn {other, %{kind: kind}} ->
        kind != :enum or is_map_key(outside, other)
      end)

    variants =
      Enum.map_join(types[name].variants, ", ", fn
        %{payload: {:bare, type}} ->
          describe(type, inside)

        %{payload: :none, atom: atom} ->
          inspect(atom)

        %{payload: {:positional, types}, atom: atom} ->
          "{#{inspect(atom)}#{String.duplicate(", _", length(types))}}"

        %{payload: {:named, _}, atom: atom} ->
          "{#{inspect(atom)}, %{}}"
      end)

    "one of #{variants} (#{name})"
  end

  defp keys(fields), do: Enum.map_join(fields, ", ", &inspect(&1.atom))

  @doc "The quoted typespec."
  def spec(type, types \\ %{})
  def spec(type, _) when is_float_type(type), do: quote(do: float())
  def spec(:bool, _), do: quote(do: boolean())
  def spec(:unit, _), do: :ok
  def spec(:integer, _), do: quote(do: integer())
  def spec(:pid, _), do: quote(do: pid())
  def spec(:term, _), do: quote(do: term())
  def spec(:value, _), do: quote(do: term())
  def spec(:iodata, _), do: quote(do: iodata())
  def spec(type, _) when type in [:string, :string_view], do: quote(do: String.t())
  def spec(type, _) when type in [:binary, :binary_view], do: quote(do: binary())

  def spec(type, _) when is_integer_type(type) do
    {min, max} = @integers[type]
    quote(do: unquote(min)..unquote(max))
  end

  def spec({list, type}, types) when list in [:list, :list_view], do: [spec(type, types)]
  def spec({:option, type}, types), do: quote(do: unquote(spec(type, types)) | nil)
  def spec({:view, type}, types), do: spec(type, types)
  def spec({:tuple, elements}, types), do: {:{}, [], Enum.map(elements, &spec(&1, types))}
  def spec({:refined, _, base}, types), do: spec(base, types)
  def spec({:resource, _}, _), do: quote(do: reference())

  def spec({:map, key, value}, types),
    do: quote(do: %{optional(unquote(spec(key, types))) => unquote(spec(value, types))})

  def spec({:result, ok, error}, types) do
    success = if ok == :unit, do: :ok, else: {:ok, spec(ok, types)}
    quote(do: unquote(success) | {:error, unquote(spec(error, types))})
  end

  # A type that contains itself.
  def spec({kind, name}, types) when kind in [:struct, :enum] and not is_map_key(types, name),
    do: quote(do: term())

  def spec({:struct, name}, all) do
    types = outside({:struct, name}, all)

    case all[name] do
      %{fields: [], atom: atom} ->
        atom

      %{module: nil, fields: fields} ->
        {:%{}, [], fields_spec(fields, types)}

      %{module: module, fields: fields} ->
        {:%, [], [module, {:%{}, [], fields_spec(fields, types)}]}
    end
  end

  def spec({:enum, name}, all) do
    types = outside({:enum, name}, all)

    all[name].variants
    |> Enum.map(fn
      %{payload: {:bare, type}} ->
        spec(type, types)

      %{payload: :none, atom: atom} ->
        atom

      %{payload: {:positional, elements}, atom: atom} ->
        {:{}, [], [atom | Enum.map(elements, &spec(&1, types))]}

      %{payload: {:named, fields}, atom: atom} ->
        {atom, {:%{}, [], fields_spec(fields, types)}}
    end)
    |> Enum.reduce(fn variant, union -> quote(do: unquote(union) | unquote(variant)) end)
  end

  defp fields_spec(fields, types),
    do: for(field <- fields, do: {field.atom, spec(field.type, types)})
end
