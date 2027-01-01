defmodule Hemoplague.Codegen do
  @moduledoc false
  # Generates the two halves of a binding: a Blood file that exports the user's functions with a
  # C ABI, and a C file that turns those exports into a NIF library. The same input always gives
  # the same text.
  #
  # A function of scalars and slices of numbers is exported as it is ("direct"). Any other export gets Erlang
  # terms, and generated Blood code converts them by calling back into `hemoplague_terms.h`. Such
  # an export writes the resulting term to `out` and returns a status:
  #
  #    0  success
  #    N  argument N does not fit its type
  #   -1  a float in the result is NaN or infinite
  #   -3  the term is the reason of an exception
  #   -4  the result has an atom that does not exist
  #   -5  a resource is gone, because another call that read it at the same time trapped and
  #       readers can change it
  #   -6  the result is nested too deeply
  #   -7  an integer in the result is too large

  alias Hemoplague.{Native, Type}

  import Hemoplague.Type,
    only: [is_integer_type: 1, is_float_type: 1, is_number_type: 1, is_scalar: 1]

  @bindings "hemoplague_bindings"

  @doc "The name of the generated Blood package, its directory and its namespace."
  def bindings, do: @bindings

  @doc "Returns `{blood, c}`: the text of `bindings.blood` and that of `nif.c`."
  def generate(natives, types, namespace, module) do
    plan = plan(natives, types, namespace)
    {blood(natives, plan), c(natives, plan, module)}
  end

  @doc "The native whose export is at a line of the generated Blood file, or nil."
  def native_at_line(natives, blood, line) do
    blood
    |> String.split("\n")
    |> Enum.take(line)
    |> Enum.reverse()
    |> Enum.find_value(&Regex.run(~r/\A@(?:export\("hp_f|budget\(.*\) fn limited)(\d+)/, &1))
    |> case do
      [_, index] -> Enum.at(natives, String.to_integer(index))
      nil -> nil
    end
  end

  # ---- What the exports share: numbered converters, atoms, maps and resources ----

  defp plan(natives, types, namespace) do
    terms = Enum.reject(natives, &Native.direct?/1)
    parameters = Enum.flat_map(terms, fn native -> Enum.map(native.parameters, & &1.type) end)
    decoders = parameters |> Enum.reject(&Type.direct?/1) |> closure(types)
    needs = terms |> Enum.flat_map(& &1.needs) |> Enum.uniq()
    senders = for {:sender, _, _} = sender <- needs, do: sender
    messages = Enum.map(senders, &elem(&1, 2))
    encoders = closure(Enum.map(terms, & &1.result) ++ messages, types)

    used = Enum.uniq(decoders ++ encoders)

    structs =
      for {:struct, name} <- used, %{fields: [_ | _]} = struct <- [types[name]], do: shape(struct)

    payloads =
      for {:enum, name} <- used,
          %{payload: {:named, fields}} <- types[name].variants,
          do: shape(fields)

    shapes = Enum.uniq(structs ++ payloads)

    atoms =
      for({:struct, name} <- used, do: types[name].atom) ++
        for({:enum, name} <- used, variant <- types[name].variants, do: variant.atom) ++
        for {module, keys} <- shapes, atom <- [module | keys], do: atom

    %{
      namespace: namespace,
      types: types,
      terms?: terms != [] or Enum.any?(natives, &(&1.schedule == :thread)),
      integers?: :integer in used or :value in used,
      values?: :value in used,
      views?:
        Enum.any?(
          for(n <- natives, p <- n.parameters, do: p.type),
          &(&1 in [{:list_view, :binary_view}, :string_view])
        ),
      beam?: needs != [] or Enum.any?([:pid, :term, :value, :iodata], &(&1 in used)),
      senders: index(senders),
      decoders: index(Enum.filter(decoders, &helper?/1)),
      encoders: index(Enum.filter(encoders, &helper?/1)),
      resources: index(for {:resource, name} <- used, do: name),
      shapes: index(shapes),
      # The binaries of view_terms.blood come first.
      descriptions: index(Enum.uniq(Enum.map([:binary | decoders], &Type.describe(&1, types)))),
      atoms:
        index(Enum.uniq([nil, true, false, :ok, :error, :__struct__, :__exception__ | atoms]))
    }
  end

  defp closure(found, types), do: closure(found, types, [])
  defp closure([], _, seen), do: Enum.reverse(seen)

  defp closure([type | rest], types, seen) do
    if type in seen,
      do: closure(rest, types, seen),
      else: closure(Type.children(type, types) ++ rest, types, [type | seen])
  end

  defp index(list), do: list |> Enum.with_index() |> Map.new()
  defp ordered(index), do: index |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))

  # Results are converted in the export, because only that can move a resource out of them.
  defp helper?({kind, _}) when kind in [:list, :list_view, :option, :tuple, :struct, :enum],
    do: true

  defp helper?({kind, _, _}) when kind in [:map, :refined], do: true
  defp helper?(_), do: false

  defp shape(%{module: module, fields: fields}), do: {module, Enum.map(fields, & &1.atom)}
  defp shape(fields), do: {nil, Enum.map(fields, & &1.atom)}

  defp atom(plan, atom), do: "Nif.atom(#{plan.atoms[atom]})"

  # ---- Blood ----

  defp blood(natives, plan) do
    IO.iodata_to_binary([
      "// Generated by Hemoplague.\nnamespace #{@bindings}\n\n",
      for {file, true} <- [
            {"terms", plan.terms?},
            {"integer_terms", plan.integers?},
            {"beam_terms", plan.beam?},
            {"view_terms", plan.views?},
            {"value_terms", plan.values?}
          ] do
        File.read!(Application.app_dir(:hemoplague, "priv/blood/#{file}.blood"))
      end,
      for({name, index} <- in_order(plan.resources), do: resource(name, index)),
      for({type, index} <- in_order(plan.decoders), do: decoder(type, index, plan)),
      for(
        {type, index} <- in_order(plan.encoders),
        not Type.resource?(type, plan.types),
        do: encoder(type, index, plan)
      ),
      for(
        {type, index} <- in_order(plan.decoders),
        Type.resource?(type, plan.types),
        do: [scanner(type, index, plan), returner(type, index, plan)]
      ),
      for(
        {type, index} <- in_order(plan.encoders),
        Type.resource?(type, plan.types),
        do: giver(type, index, plan)
      ),
      for({sender, index} <- in_order(plan.senders), do: sender(sender, index, plan)),
      for({native, index} <- Enum.with_index(natives), do: export(native, index, plan))
    ])
  end

  defp in_order(index), do: Enum.sort_by(index, &elem(&1, 1))

  # The values of a type are in tables, see hemoplague_terms.h. A table is locked only while one of
  # these functions looks something up. A call that reads gets a share of the value, so any number
  # of them can run at once. A call that changes or consumes it takes the value out and may put it
  # back. After a trap in between, the resource has no value, so nobody sees a half-changed one.
  defp resource(name, index) do
    cell = "std.sync.Shared<#{name}>"
    table = "std.SlotMap<#{cell}>"

    """
    priv const TABLE#{index}: std.hot.BoxKey<#{table}> = std.hot.box_key<#{table}>()
    @export("hp_table#{index}") pub fn table#{index}() -> u64 {
        match std.hot.try_box_new_shared_with_key<#{table}>(std.SlotMap.new<#{cell}>(), TABLE#{index}) {
            .Ok(handle) => handle,
            .Err(table) => { for cell in move table.into_values() { std.sync.Shared.release(move cell) }; 0 }
        }
    }
    fn remove#{index}(resource: u64) -> Option<#{cell}> needs { Nif } {
        let table = Nif.enter(resource)
        let found = match std.SlotMap.Key.from_raw<#{cell}>(Nif.key(resource)) {
            .None => Option<#{cell}>.None,
            .Some(key) => std.hot.with_box_mut<#{table}, Option<#{cell}>>(table, { mut t => t.remove(key) })
        }
        Nif.leave(resource, 0)
        found
    }
    fn read#{index}(resource: u64) -> #{cell} needs { Nif } fails { Stop } {
        let table = Nif.enter(resource)
        let raw = Nif.key(resource)
        let found = match std.SlotMap.Key.from_raw<#{cell}>(raw) {
            .None => Option<#{cell}>.None,
            .Some(key) => std.hot.with_box<#{table}, Option<#{cell}>>(table, { t =>
                match t.get_view(key) { .Some(cell) => Option<#{cell}>.Some(cell.share()), .None => Option<#{cell}>.None }
            })
        }
        Nif.leave(resource, raw)
        match move found { .Some(cell) => cell, .None => fail Stop { code: -5 } }
    }
    // The caller has the resource for itself and knows that it has a value.
    fn take#{index}(resource: u64) -> #{name} needs { Nif } {
        match move remove#{index}(resource) {
            .Some(cell) => match std.sync.Shared.try_unwrap(move cell) {
                .Ok(x) => x,
                .Err(cell) => { std.sync.Shared.release(move cell); assert false; take#{index}(resource) }
            },
            .None => { assert false; take#{index}(resource) }
        }
    }
    fn put#{index}(resource: u64, move x: #{name}) needs { Nif } {
        let cell = std.sync.Shared.new<#{name}>(move x)
        let table = Nif.enter(resource)
        let raw = std.hot.with_box_mut<#{table}, u64>(table, { mut t => t.insert(move cell).raw() })
        Nif.leave(resource, raw)
    }
    fn box#{index}(env: u64, move x: #{name}) -> u64 needs { Nif } {
        let resource = Nif.new_resource(#{index})
        put#{index}(resource, move x)
        Nif.resource_term(env, resource)
    }
    @export("hp_drop#{index}") pub fn drop#{index}(resource: u64) {
        provide { Nif } {
            match move remove#{index}(resource) { .Some(cell) => std.sync.Shared.release(move cell), .None => {} }
        }
    }

    """
  end

  # ---- Resources inside other types ----
  #
  # Three functions for each such type. A scanner checks a term completely and tells C about its
  # resources, which then get locked together. After that the decoder cannot fail and takes the
  # values out. If the function did not consume them, a returner walks through the term and the value
  # side by side and puts them back. A giver encodes a result and moves its resources to Elixir.

  defp scanner(type, index, plan) do
    """
    fn scan#{index}(env: u64, call: u64, term: u64) needs { #{services(plan)} } fails { BadTerm } {
    #{type |> parts("term", plan) |> scan_body(plan) |> indent()}
    }
    """
  end

  defp scan_body({:each, type}, plan) do
    """
    let n = Nif.list_length(env, term)
    if n < 0 { fail BadTerm {} }
    let cells: Vec<u64> = Vec.filled<u64>(n.to_u64(), 0)
    Nif.list_items(env, term, mut cells)
    for i in 0..cells.len() { #{scan(type, "cells[i]", {:index, "i"}, plan)} }
    """
  end

  defp scan_body({:cases, cases, otherwise}, plan) do
    [
      for %{setup: setup, test: test, inner: inner, parts: parts} = part <- cases do
        [
          setup,
          "if #{test} {\n",
          if(inner,
            do: "    #{inner.setup}    if !(#{inner.test}) { fail BadTerm {} }\n",
            else: ""
          ),
          for({{type, term}, step} <- Enum.zip(parts, part.steps)) do
            scan(type, term, outer_step(part, step), plan) <> "\n"
          end,
          "    return\n}\n"
        ]
      end,
      otherwise
    ]
    |> IO.iodata_to_binary()
  end

  defp scan({:resource, name} = type, term, step, plan),
    do:
      "if Nif.collect(env, call, #{term}, #{plan.resources[name]}) == 0 { #{wrong_at(type, step, plan)}fail BadTerm {} }"

  defp scan(type, term, step, plan) do
    if Type.resource?(type, plan.types),
      do: placed("scan#{plan.decoders[type]}(env, call, #{term})?", type, step, plan),
      else: "let _ = #{decode(type, term, step, plan)}"
  end

  # The payload of a variant with names is a map in a tuple.
  defp outer_step(%{inner: nil}, step), do: step
  defp outer_step(_, step), do: {:inside, step}

  # `code` can fail, and then says where. The steps from a term to one inside of it are `{:index, i}`
  # in a list, `{:elem, i}` in a tuple, `{:field, name}` in a map with known keys, `{:value, key}` and
  # `{:key, key}` in others, `{:inside, step}` in the payload of a variant, and nil if it is the same.
  defp placed(code, type, step, plan) do
    case wrong_at(type, step, plan) do
      "" -> code
      wrong -> "(try { #{code} } catch { BadTerm {} => { #{wrong}fail BadTerm {} } })"
    end
  end

  defp wrong_at(_, nil, _), do: ""

  defp wrong_at(type, {:inside, step}, plan),
    do: wrong_at(type, step, plan) <> wrong_at(type, {:elem, 1}, plan)

  defp wrong_at(type, {kind, value}, plan) do
    {kind, value} =
      case kind do
        :index -> {0, value}
        :elem -> {1, value}
        :field -> {2, plan.atoms[value]}
        :value -> {3, value}
        :key -> {4, value}
      end

    "Nif.wrong_at(env, #{kind}, #{value}, #{plan.descriptions[Type.describe(type, plan.types)]}); "
  end

  # How a term is taken apart: `{:each, type}` for lists, or the cases of the term, each with a
  # condition and the terms inside. `pattern` is the value in Blood.
  defp parts({:list, type}, _, _), do: {:each, type}

  defp parts({:option, type}, term, plan) do
    {:cases,
     [
       %{
         setup: "",
         test: "#{term} == #{atom(plan, nil)}",
         inner: nil,
         parts: [],
         steps: [],
         pattern: ".None",
         names: []
       },
       %{
         setup: "",
         test: "#{term} != #{atom(plan, nil)}",
         inner: nil,
         parts: [{type, term}],
         steps: [nil],
         pattern: ".Some(v0)",
         names: ["v0"]
       }
     ], ""}
  end

  defp parts({:tuple, types}, term, _) do
    {:cases,
     [
       Map.merge(tuple_part("t", types, term, 0), %{
         pattern: "(#{Enum.join(value_names(types), ", ")})",
         names: value_names(types)
       })
     ], "fail BadTerm {}"}
  end

  defp parts({:struct, name}, term, plan) do
    %{fields: fields} = struct = plan.types[name]

    {:cases,
     [
       Map.merge(shape_part("f", fields, struct, term, plan), %{
         pattern: "#{name} { #{field_pattern(fields)} }",
         names: value_names(fields)
       })
     ], "fail BadTerm {}"}
  end

  defp parts({:enum, name}, term, plan) do
    cases =
      for {variant, index} <- Enum.with_index(plan.types[name].variants) do
        tag = atom(plan, variant.atom)

        case variant.payload do
          :none ->
            %{
              setup: "",
              test: "#{term} == #{tag}",
              inner: nil,
              parts: [],
              steps: [],
              pattern: ".#{variant.name}",
              names: []
            }

          {:positional, types} ->
            part = tuple_part("t#{index}", types, term, 1)

            %{
              part
              | test: part.test <> " && t#{index}[0] == #{tag}"
            }
            |> Map.merge(%{
              pattern: ".#{variant.name}(#{Enum.join(value_names(types), ", ")})",
              names: value_names(types)
            })

          {:named, fields} ->
            tuple = tuple_part("t#{index}", [:term], term, 1)
            shape = shape_part("f", fields, fields, "t#{index}[1]", plan)

            %{
              setup: tuple.setup,
              test: tuple.test <> " && t#{index}[0] == #{tag}",
              inner: shape,
              parts: shape.parts,
              steps: shape.steps,
              pattern: ".#{variant.name} { #{field_pattern(fields)} }",
              names: value_names(fields)
            }
        end
      end

    {:cases, cases, "fail BadTerm {}"}
  end

  defp tuple_part(variable, types, term, skip) do
    size = length(types) + skip

    %{
      setup: "let #{variable}: [u64; #{size}] = [0; #{size}]\n",
      test: "Nif.get_tuple(env, #{term}, mut #{variable}) != 0",
      inner: nil,
      parts:
        types
        |> Enum.with_index(skip)
        |> Enum.map(fn {type, i} -> {type, "#{variable}[#{i}]"} end),
      steps: types |> Enum.with_index(skip) |> Enum.map(fn {_, i} -> {:elem, i} end)
    }
  end

  defp shape_part(variable, fields, shape, term, plan) do
    size = length(fields)

    %{
      setup: "let #{variable}: [u64; #{size}] = [0; #{size}]\n",
      test: "Nif.get_shape(env, #{term}, #{plan.shapes[shape(shape)]}, mut #{variable}) != 0",
      inner: nil,
      parts:
        fields |> Enum.with_index() |> Enum.map(fn {f, i} -> {f.type, "#{variable}[#{i}]"} end),
      steps: Enum.map(fields, &{:field, &1.atom})
    }
  end

  defp value_names(list), do: list |> Enum.with_index() |> Enum.map(fn {_, i} -> "v#{i}" end)

  defp field_pattern(fields),
    do:
      fields
      |> Enum.zip(value_names(fields))
      |> Enum.map_join(", ", fn {f, v} -> "r##{f.name}: #{v}" end)

  defp returner(type, index, plan) do
    """
    fn back#{index}(env: u64, term: u64, move x: #{Type.blood(type)}) needs { Nif } {
    #{type |> parts("term", plan) |> back_body(plan) |> indent()}
    }
    """
  end

  defp back_body({:each, type}, plan) do
    """
    let cells: Vec<u64> = Vec.filled<u64>(x.len(), 0)
    Nif.list_items(env, term, mut cells)
    let i: u64 = 0
    for v in move x {
        #{back(type, "cells[i]", "v", plan)}
        i += 1
    }
    """
  end

  defp back_body({:cases, cases, _}, plan) do
    arms =
      for part <- cases do
        used =
          for {{type, _}, name} <- Enum.zip(part.parts, part.names), into: %{}, do: {name, type}

        # The value was made from this term, so the test holds.
        body =
          for {{type, term}, name} <- Enum.zip(part.parts, part.names),
              Type.resource?(type, plan.types),
              do: "            " <> back(type, term, name, plan) <> "\n"

        pattern = hide(part.pattern, used, plan)

        if body == [],
          do: "    #{pattern} => {}\n",
          else: [
            "    #{pattern} => {\n        #{part.setup}        if #{part.test} {\n",
            if(part.inner,
              do: "    #{part.inner.setup}    let _ = #{part.inner.test}\n",
              else: ""
            ),
            body,
            "        }\n    }\n"
          ]
      end

    IO.iodata_to_binary(["match move x {\n", arms, "}"])
  end

  # Blood wants a name or `_` for each value, and drops the latter.
  defp hide(pattern, used, plan) do
    Enum.reduce(used, pattern, fn {name, type}, pattern ->
      if Type.resource?(type, plan.types),
        do: pattern,
        else: String.replace(pattern, ~r/\b#{name}\b(?!:)/, "_")
    end)
  end

  defp back({:resource, name}, term, value, plan),
    do:
      "put#{plan.resources[name]}(Nif.resource(env, #{term}, #{plan.resources[name]}), move #{value})"

  defp back(type, term, value, plan),
    do: "back#{plan.decoders[type]}(env, #{term}, move #{value})"

  defp giver(type, index, plan) do
    """
    fn give#{index}(env: u64, move x: #{Type.blood(type)}) -> u64 needs { Nif } fails { Stop } {
    #{type |> give_body(plan) |> indent()}
    }
    """
  end

  defp give_body({:list, type}, plan) do
    """
    let cells: Vec<u64> = Vec.with_capacity<u64>(x.len())
    for v in move x { cells.push(#{encode_result(type, "v", plan)}) }
    Nif.make_list(env, cells)
    """
  end

  defp give_body(type, plan) do
    {:cases, cases, _} = parts(type, "term", plan)

    arms =
      for part <- cases do
        values =
          for {{type, _}, name} <- Enum.zip(part.parts, part.names),
              do: encode_result(type, name, plan)

        "    #{part.pattern} => #{give_term(type, part.pattern, values, plan)},\n"
      end

    IO.iodata_to_binary(["match move x {\n", arms, "}"])
  end

  defp give_term({:option, _}, ".None", _, plan), do: atom(plan, nil)
  defp give_term({:option, _}, _, [value], _), do: value

  defp give_term({:tuple, _}, _, values, _),
    do: "Nif.make_tuple(env, [#{Enum.join(values, ", ")}])"

  defp give_term({:struct, name}, _, values, plan),
    do:
      "Nif.make_shape(env, #{plan.shapes[shape(plan.types[name])]}, [#{Enum.join(values, ", ")}])"

  defp give_term({:enum, name}, "." <> pattern, values, plan) do
    [variant] = Regex.run(~r/\A\w+/, pattern)
    %{atom: tag, payload: payload} = Enum.find(plan.types[name].variants, &(&1.name == variant))

    case payload do
      :none ->
        atom(plan, tag)

      {:positional, _} ->
        "Nif.make_tuple(env, [#{Enum.join([atom(plan, tag) | values], ", ")}])"

      {:named, fields} ->
        shape = "Nif.make_shape(env, #{plan.shapes[shape(fields)]}, [#{Enum.join(values, ", ")}])"
        "Nif.make_tuple(env, [#{atom(plan, tag)}, #{shape}])"
    end
  end

  # A float that is NaN has no term. Nothing but a trap can say so from here.
  defp sender({:sender, service, type}, index, plan) do
    body =
      "Nif.message_send(env, own, beam.pid_raw(to), #{String.replace(encode(type, "message", plan), "(env, ", "(own, ")}) != 0"

    body =
      if body =~ ")?",
        do: """
        let term = try { #{encode(type, "message", plan) |> String.replace("(env, ", "(own, ")} } catch { Stop { .. } => 0 }
                let sent = Nif.message_send(env, own, beam.pid_raw(to), term) != 0
                assert term != 0
                sent
        """,
        else: body

    """
    layer Sender#{index}(env: u64): #{service} needs { Nif } {
        fn send(to: beam.Pid, message: #{Type.blood(type)}) -> bool {
            let own = Nif.message_new()
            #{String.trim_trailing(body)}
        }
    }

    """
  end

  # In view_terms.blood.
  defp decoder({:list_view, :binary_view}, _, _), do: ""

  defp decoder(type, index, plan) do
    """
    fn dec#{index}(env: u64, term: u64) -> #{Type.blood(type)} needs { #{services(plan)} } fails { BadTerm } {
    #{indent(decode_body(type, plan))}
    }
    """
  end

  defp decode_body({:list, type}, plan) when is_number_type(type) do
    """
    let n = Nif.list_length(env, term)
    if n < 0 { fail BadTerm {} }
    let out: Vec<#{type}> = Vec.filled<#{type}>(n.to_u64(), 0#{if is_float_type(type), do: ".0"})
    let bad = Nif.get_list_#{type}(env, term, mut out)
    if bad >= 0 { #{wrong_at(type, {:index, "bad.to_u64()"}, plan)}fail BadTerm {} }
    out
    """
  end

  defp decode_body({:list, type}, plan) do
    """
    let n = Nif.list_length(env, term)
    if n < 0 { fail BadTerm {} }
    let cells: Vec<u64> = Vec.filled<u64>(n.to_u64(), 0)
    Nif.list_items(env, term, mut cells)
    let out: Vec<#{Type.blood(type)}> = Vec.with_capacity<#{Type.blood(type)}>(cells.len())
    for i in 0..cells.len() { out.push(#{decode(type, "cells[i]", {:index, "i"}, plan)}) }
    out
    """
  end

  defp decode_body({:map, key, value} = type, plan) do
    """
    let n = Nif.map_size(env, term)
    if n < 0 { fail BadTerm {} }
    let keys: Vec<u64> = Vec.filled<u64>(n.to_u64(), 0)
    let values: Vec<u64> = Vec.filled<u64>(n.to_u64(), 0)
    if Nif.map_entries(env, term, mut keys, mut values) == 0 { fail BadTerm {} }
    let out: #{Type.blood(type)} = Map.with_capacity<#{Type.blood(key)}, #{Type.blood(value)}>(n.to_u64())
    for i in 0..keys.len() { out.insert(#{decode(key, "keys[i]", {:key, "keys[i]"}, plan)}, #{decode(value, "values[i]", {:value, "keys[i]"}, plan)}) }
    // Two keys that are the same in Blood, such as floats rounded to f32.
    if out.len() != keys.len() { fail BadTerm {} }
    out
    """
  end

  defp decode_body({:option, type}, plan),
    do:
      "if term == #{atom(plan, nil)} { .None } else { .Some(#{decode(type, "term", nil, plan)}) }"

  defp decode_body({:tuple, types}, plan) do
    """
    let t: [u64; #{length(types)}] = [0; #{length(types)}]
    if Nif.get_tuple(env, term, mut t) == 0 { fail BadTerm {} }
    (#{types |> Enum.with_index() |> Enum.map_join(", ", fn {type, i} -> decode(type, "t[#{i}]", {:elem, i}, plan) end)})
    """
  end

  defp decode_body({:refined, name, base}, plan),
    do: "#{name}.check(#{decode(base, "term", nil, plan)}) ?? fail BadTerm {}"

  defp decode_body({:struct, name}, plan) do
    case plan.types[name] do
      %{fields: [], atom: atom} ->
        "if term != #{atom(plan, atom)} { fail BadTerm {} }\n#{name} {}"

      %{fields: fields} = struct ->
        """
        let f: [u64; #{length(fields)}] = [0; #{length(fields)}]
        if Nif.get_shape(env, term, #{plan.shapes[shape(struct)]}, mut f) == 0 { fail BadTerm {} }
        #{name} { #{decode_fields(fields, "f", & &1, plan)} }
        """
    end
  end

  defp decode_body({:enum, name}, plan) do
    variants =
      for {variant, index} <- Enum.with_index(plan.types[name].variants) do
        path = "#{name}.#{variant.name}"
        tag = atom(plan, variant.atom)

        case variant.payload do
          :none ->
            "if term == #{tag} { return #{path} }\n"

          {:bare, type} ->
            "try { return #{path}(#{decode(type, "term", nil, plan)}) } catch { BadTerm {} => { Nif.right() } }\n"

          {:positional, types} ->
            size = length(types) + 1

            values =
              types
              |> Enum.with_index(1)
              |> Enum.map_join(", ", fn {type, i} ->
                decode(type, "t#{index}[#{i}]", {:elem, i}, plan)
              end)

            """
            let t#{index}: [u64; #{size}] = [0; #{size}]
            if Nif.get_tuple(env, term, mut t#{index}) != 0 && t#{index}[0] == #{tag} { return #{path}(#{values}) }
            """

          {:named, fields} ->
            """
            let t#{index}: [u64; 2] = [0; 2]
            if Nif.get_tuple(env, term, mut t#{index}) != 0 && t#{index}[0] == #{tag} {
                let f: [u64; #{length(fields)}] = [0; #{length(fields)}]
                if Nif.get_shape(env, t#{index}[1], #{plan.shapes[shape(fields)]}, mut f) == 0 { fail BadTerm {} }
                return #{path} { #{decode_fields(fields, "f", &{:inside, &1}, plan)} }
            }
            """
        end
      end

    IO.iodata_to_binary([variants, "fail BadTerm {}"])
  end

  defp decode_fields(fields, from, step, plan) do
    fields
    |> Enum.with_index()
    |> Enum.map_join(", ", fn {field, i} ->
      "r##{field.name}: #{decode(field.type, "#{from}[#{i}]", step.({:field, field.atom}), plan)}"
    end)
  end

  # Only after a scanner has accepted the term and C has locked the resource.
  defp decode({:resource, name}, term, _, plan),
    do: "take#{plan.resources[name]}(Nif.resource(env, #{term}, #{plan.resources[name]}))"

  defp decode({:list_view, :binary_view}, term, nil, _), do: "dec_views(env, #{term})?"

  defp decode(type, term, step, plan) do
    code =
      if helper?(type),
        do: "dec#{plan.decoders[type]}(env, #{term})?",
        else: "dec_#{type}(env, #{term})?"

    placed(code, type, step, plan)
  end

  # Strings are converted in place and never by a helper: Blood would take the term for a view of
  # the string otherwise.
  defp encoder(type, index, plan) do
    # A slice is a view already, and a refined number is only a number when passed by value.
    by_value? = match?({:list_view, _}, type) or match?({:refined, _, _}, type)
    view = if by_value?, do: "", else: "view "

    """
    fn enc#{index}(env: u64, x: #{view}#{Type.blood(type)}) -> u64 needs { Nif } fails { Stop } {
    #{indent(encode_body(type, plan))}
    }
    """
  end

  defp encode_body({list, type}, _) when list in [:list, :list_view] and is_float_type(type) do
    """
    let list = Nif.make_list_#{type}(env, x[0..x.len()])
    if list == 0 { fail Stop { code: -1 } }
    list
    """
  end

  defp encode_body({list, type}, _) when list in [:list, :list_view] and is_integer_type(type),
    do: "Nif.make_list_#{type}(env, x[0..x.len()])"

  defp encode_body({list, type}, plan) when list in [:list, :list_view] do
    """
    let n = x.len()
    let cells: Vec<u64> = Vec.filled<u64>(n, 0)
    for i in 0..n { cells[i] = #{encode(type, "x[i]", plan)} }
    Nif.make_list(env, cells)
    """
  end

  defp encode_body({:map, key, value}, plan) do
    """
    let n = x.len()
    let keys: Vec<u64> = Vec.filled<u64>(n, 0)
    let values: Vec<u64> = Vec.filled<u64>(n, 0)
    let k = x.keys_view()
    let v = x.values_view()
    for i in 0..n {
        keys[i] = #{encode(key, "k[i]", plan)}
        values[i] = #{encode(value, "v[i]", plan)}
    }
    Nif.make_map(env, keys, values)
    """
  end

  defp encode_body({:option, type}, plan),
    do: "match x { .None => #{atom(plan, nil)}, .Some(v) => #{encode(type, "v", plan)} }"

  defp encode_body({:tuple, types}, plan) do
    values =
      types
      |> Enum.with_index()
      |> Enum.map_join(", ", fn {type, i} -> encode(type, "x.#{i}", plan) end)

    "Nif.make_tuple(env, [#{values}])"
  end

  defp encode_body({:refined, _, base}, plan),
    do: "let base: #{Type.blood(base)} = x\n" <> encode(base, "base", plan)

  defp encode_body({:struct, name}, plan) do
    case plan.types[name] do
      %{fields: [], atom: atom} ->
        atom(plan, atom)

      %{fields: fields} = struct ->
        values = Enum.map_join(fields, ", ", &encode(&1.type, "x.r##{&1.name}", plan))
        "Nif.make_shape(env, #{plan.shapes[shape(struct)]}, [#{values}])"
    end
  end

  defp encode_body({:enum, name}, plan) do
    arms =
      for variant <- plan.types[name].variants do
        tag = atom(plan, variant.atom)

        case variant.payload do
          :none ->
            "    .#{variant.name} => #{tag},\n"

          {:bare, type} ->
            "    .#{variant.name}(v) => #{encode(type, "v", plan)},\n"

          {:positional, types} ->
            names = Enum.map(1..length(types), &"v#{&1}")

            values =
              Enum.map_join(Enum.zip(types, names), ", ", fn {type, name} ->
                encode(type, name, plan)
              end)

            "    .#{variant.name}(#{Enum.join(names, ", ")}) => Nif.make_tuple(env, [#{tag}, #{values}]),\n"

          {:named, fields} ->
            names = Enum.map(1..length(fields), &"v#{&1}")

            pattern =
              Enum.map_join(Enum.zip(fields, names), ", ", fn {field, name} ->
                "r##{field.name}: #{name}"
              end)

            values =
              Enum.map_join(Enum.zip(fields, names), ", ", fn {field, name} ->
                encode(field.type, name, plan)
              end)

            "    .#{variant.name} { #{pattern} } => Nif.make_tuple(env, [#{tag}, " <>
              "Nif.make_shape(env, #{plan.shapes[shape(fields)]}, [#{values}])]),\n"
        end
      end

    IO.iodata_to_binary(["match x {\n", arms, "}"])
  end

  # An expression of type u64 for the value of `x`.
  defp encode(type, x, plan) do
    case type do
      :bool ->
        "(if #{x} { #{atom(plan, true)} } else { #{atom(plan, false)} })"

      :f64 ->
        "enc_f64(env, #{x})?"

      :f32 ->
        "enc_f64(env, #{x}.to_f64())?"

      wide when wide in [:i64, :u64] ->
        "Nif.make_#{wide}(env, #{x})"

      type when is_integer_type(type) ->
        if Type.signed?(type),
          do: "Nif.make_i64(env, #{x}.to_i64())",
          else: "Nif.make_u64(env, #{x}.to_u64())"

      type when type in [:string, :string_view, :binary, :binary_view] ->
        "Nif.make_binary(env, #{x})"

      :integer ->
        "enc_integer(env, #{x})?"

      :pid ->
        "beam.pid_raw(#{x})"

      :term ->
        "Nif.unpack(env, beam.term_data(#{x}))"

      :iodata ->
        "Nif.make_binary(env, #{x}.data)"

      {:view, type} ->
        encode(type, x, plan)

      :value ->
        "enc_value(env, #{x})?"

      {:resource, name} ->
        "box#{plan.resources[name]}(env, move #{x})"

      type ->
        "enc#{plan.encoders[type]}(env, #{x})?"
    end
  end

  # Like `encode/3`, but for the whole result, which may own a resource.
  defp encode_result(type, x, plan) do
    case type do
      :unit ->
        atom(plan, :ok)

      {:result, ok, error} ->
        {pattern, success} =
          if ok == :unit,
            do: {"_", atom(plan, :ok)},
            else:
              {"v", "Nif.make_tuple(env, [#{atom(plan, :ok)}, #{encode_result(ok, "v", plan)}])"}

        "match #{move(ok, plan)}#{x} { .Ok(#{pattern}) => #{success}, " <>
          ".Err(e) => Nif.make_tuple(env, [#{atom(plan, :error)}, #{encode(error, "e", plan)}]) }"

      {:resource, _} ->
        encode(type, x, plan)

      type ->
        if Type.resource?(type, plan.types),
          do: "give#{plan.encoders[type]}(env, move #{x})?",
          else: encode(type, x, plan)
    end
  end

  defp move(type, plan), do: if(Type.resource?(type, plan.types), do: "move ", else: "")

  defp export(native, index, plan) do
    [
      if(native.max_steps, do: limited(native, index, plan), else: ""),
      if(Native.direct?(native), do: direct(native, index, plan), else: term(native, index, plan))
    ]
  end

  # Calls the user's function with a limit of steps. Without a limit, the export calls it itself.
  defp limited(native, index, plan) do
    names = names(native)

    parameters =
      Enum.map_join(Enum.zip(native.parameters, names), ", ", fn
        {%{mode: :read, type: type}, name} -> "#{name}: #{Type.blood(type)}"
        {%{mode: mode, type: type}, name} -> "#{mode} #{name}: #{Type.blood(type)}"
      end)

    {result, fails, try} =
      case native do
        %{fails?: true, result: {:result, ok, error}} ->
          {ok, " fails { #{Type.blood(error)} }", "?"}

        %{result: result} ->
          {result, "", ""}
      end

    needs = Enum.map_join(native.needs, ", ", &service/1)
    needs = if needs == "", do: "", else: " needs { #{needs} }"

    """
    @budget(max_steps: #{native.max_steps}) fn limited#{index}(#{parameters}) -> #{Type.blood(result)}#{needs}#{fails} {
        #{plan.namespace}.#{raw(native.function)}(#{arguments(native, names)})#{try}
    }
    """
  end

  # The Blood type of a parameter of an export.
  defp abi(:string_view), do: "[u8]"
  defp abi(type), do: if(Type.direct?(type), do: Type.blood(type), else: "u64")

  # What the export calls.
  defp target(%{max_steps: nil} = native, _, plan),
    do: "#{plan.namespace}.#{raw(native.function)}"

  defp target(_, index, _), do: "limited#{index}"

  # A name that may be a keyword. Blood gives names without the `r#`, and accepts it for all.
  defp raw(name), do: String.replace(name, ~r/[^.]+\z/, "r#\\0")

  defp service(:vm), do: "beam.Vm"
  defp service({:sender, service, _}), do: service

  # Named with the exact types, so that the Blood compiler checks them against the function.
  defp direct(native, index, plan) do
    names = names(native)

    parameters =
      Enum.map_join(Enum.zip(names, native.parameters), ", ", fn {name, p} ->
        "#{name}: #{Type.blood(p.type)}"
      end)

    "@export(\"hp_f#{index}\") pub fn f#{index}(#{parameters}) -> #{Type.blood(native.result)} { " <>
      "#{target(native, index, plan)}(#{arguments(native, names)}) }\n"
  end

  defp term(native, index, plan) do
    names = names(native)
    arguments = native.parameters |> Enum.zip(names) |> Enum.with_index(1)

    parameters =
      Enum.map_join(arguments, "", fn {{parameter, name}, _} ->
        "#{name}: #{abi(parameter.type)}, "
      end)

    # Whether the call reads all of its resources and shares them with other calls.
    shared? = held?(native, plan) and not alone?(native, plan)

    # Resources come last: a call that is refused for another argument must not touch them.
    {late, early} =
      arguments
      |> Enum.reject(fn {{%{type: type}, _}, _} -> Type.direct?(type) end)
      |> Enum.split_with(fn {{%{type: type}, _}, _} -> Type.resource?(type, plan.types) end)

    decode =
      for {{%{type: type}, name}, position} <- early ++ if(shared?, do: [], else: late) do
        case type do
          {:resource, resource} ->
            "let v#{name} = take#{plan.resources[resource]}(#{name})\n"

          :string_view ->
            "if !std.bytes.is_valid_utf8(#{name}) { return #{position} }\nlet v#{name} = std.ffi.Ptr.from_raw<view str>(Nif.str_slot(#{name})).read_at(0)\n"

          _ ->
            "let v#{name} = try { #{decode(type, name, nil, plan)} } catch { BadTerm {} => return #{position} }\n"
        end
      end

    restore =
      for {{%{type: type, mode: mode}, name}, _} <- late, mode != :move and not shared? do
        case type do
          {:resource, resource} -> "put#{plan.resources[resource]}(#{name}, move v#{name})\n"
          _ -> "back#{plan.decoders[type]}(env, #{name}, move v#{name})\n"
        end
      end

    values =
      for {{parameter, name}, _} <- arguments,
          do: if(Type.direct?(parameter.type), do: name, else: "v" <> name)

    call = "#{target(native, index, plan)}(#{arguments(native, values)})"

    call =
      cond do
        native.fails? -> "let result = try #{call}\n"
        native.result == :unit -> "#{call}\n"
        true -> "let result = #{call}\n"
      end

    # The result may be a view of a resource, so it is converted before that goes back.
    {result, failure} =
      case native do
        %{raise?: true, result: {:result, ok, error}} ->
          ok =
            if ok == :unit, do: {"_", atom(plan, :ok)}, else: {"v", encode_result(ok, "v", plan)}

          {"match #{move(elem(native.result, 1), plan)}result { .Ok(#{elem(ok, 0)}) => #{elem(ok, 1)}, " <>
             ".Err(e) => { status = -3; #{encode(error, "e", plan)} } }", true}

        _ ->
          {encode_result(native.result, "result", plan), false}
      end

    encode =
      if result =~ ")?",
        do: "try { out = #{result} } catch { Stop { code } => { status = code } }\n",
        else: "out = #{result}\n"

    status = if failure or result =~ ")?", do: "let status = 0i32\n", else: ""
    finish = if status == "", do: "0", else: "status"
    body = IO.iodata_to_binary([decode, call, status, encode, restore, finish])

    scan =
      if Enum.any?(native.parameters, &nested?(&1.type, plan)) do
        checks =
          for {{%{type: type}, name}, position} <- arguments, nested?(type, plan) do
            "try { scan#{plan.decoders[type]}(env, call, #{name})? } catch { BadTerm {} => return #{position} }\n"
          end

        """
        @export("hp_s#{index}") pub fn s#{index}(env: u64, call: u64#{for {{%{type: type}, name}, _} <- arguments, nested?(type, plan), do: ", #{name}: u64"}) -> i32 {
            provide { #{services(plan)} } {
        #{checks |> IO.iodata_to_binary() |> indent() |> indent()}
                0
            }
        }
        """
      else
        ""
      end

    provided = Enum.join([services(plan) | Enum.map(native.needs, &layer(&1, plan))], ", ")

    if shared? do
      scan <> shared(native, index, plan, arguments, parameters, provided, body)
    else
      """
      #{scan}@export("hp_f#{index}") pub fn f#{index}(env: u64, #{parameters}mut out: u64) -> i32 {
          provide { #{provided} } {
      #{body |> indent() |> indent()}
          }
      }
      """
    end
  end

  # A share of a value can only be used inside of `with`, so the call is a function of its own. Its
  # result may be a view of the value, and is a term when it leaves.
  defp shared(native, index, plan, arguments, parameters, provided, body) do
    held =
      for {{%{type: {:resource, name}}, a}, _} <- arguments, do: {a, name, plan.resources[name]}

    typed =
      Enum.map_join(arguments, "", fn {{%{type: type}, name}, _} ->
        case type do
          {:resource, resource} -> "v#{name}: #{resource}, "
          _ -> "#{name}: #{abi(type)}, "
        end
      end)

    passed =
      Enum.map_join(arguments, "", fn {{%{type: type}, name}, _} ->
        if match?({:resource, _}, type), do: "v#{name}, ", else: "#{name}, "
      end)

    release = fn held ->
      Enum.map_join(held, "", fn {a, _, _} -> "std.sync.Shared.release(move c#{a}); " end)
    end

    read =
      for {{a, _, kind}, i} <- Enum.with_index(held) do
        "let c#{a} = try { read#{kind}(#{a})? } catch { Stop { code } => { #{release.(Enum.take(held, i))}return code } }\n"
      end

    call =
      List.foldr(held, "body#{index}(env, #{passed}mut out)", fn {a, _, _}, inner ->
        "std.sync.Shared.with(c#{a}) { v#{a} => #{inner} }"
      end)

    needs = Enum.map_join(native.needs, "", &(", " <> service(&1)))

    """
    fn body#{index}(env: u64, #{typed}mut out: u64) -> i32 needs { #{services(plan)}#{needs} } {
    #{indent(body)}
    }
    @export("hp_f#{index}") pub fn f#{index}(env: u64, #{parameters}mut out: u64) -> i32 {
        provide { #{provided} } {
    #{read |> IO.iodata_to_binary() |> indent() |> indent()}
            let status: i32 = #{call}
            #{release.(held)}
            status
        }
    }
    """
  end

  # Whether a call has resources, and whether it must have them for itself.
  defp held?(native, plan), do: Enum.any?(native.parameters, &Type.resource?(&1.type, plan.types))

  defp alone?(native, plan),
    do: Enum.any?(native.parameters, &(&1.mode != :read or nested?(&1.type, plan)))

  defp nested?({:resource, _}, _), do: false
  defp nested?(type, plan), do: Type.resource?(type, plan.types)

  # Only code that holds `std.Unsafe` can make a `beam.Pid`, or a view from an address. That is never the user's: Blood refuses
  # it to a package without `ffi`, even below this.
  defp services(%{beam?: true}), do: "Nif, std.Unsafe"
  defp services(%{views?: true}), do: "Nif, std.Unsafe"
  defp services(_), do: "Nif"

  defp layer(:vm, _), do: "Vm(env)"
  defp layer(sender, plan), do: "Sender#{plan.senders[sender]}(env)"

  defp arguments(native, names) do
    Enum.map_join(Enum.zip(native.parameters, names), ", ", fn
      {%{mode: :read}, name} -> name
      {%{mode: mode}, name} -> "#{mode} #{name}"
    end)
  end

  defp names(native), do: Enum.map(1..Native.arity(native)//1, &"a#{&1}")

  defp indent(text), do: text |> String.trim_trailing() |> String.replace(~r/^(?=.)/m, "    ")

  # ---- C ----

  defp c(natives, plan, module) do
    indexed = Enum.with_index(natives)

    cancel =
      if Enum.any?(natives, &(&1.schedule == :thread)),
        do: ",\n    {\"__hemoplague_cancel__\", 1, hp_cancel, 0}",
        else: ""

    table =
      Enum.map_join(indexed, ",\n", fn {native, index} ->
        flags = if native.schedule == :dirty_cpu, do: "ERL_NIF_DIRTY_JOB_CPU_BOUND", else: "0"
        "    {\"#{native.name}\", #{Native.arity(native)}, nif_f#{index}, #{flags}}"
      end)

    """
    /* Generated by Hemoplague. */
    #include "hemoplague.h"
    #{if plan.terms?, do: tables(plan)}
    /* Declared here and in Blood's own header: the C compiler refuses any difference. */
    #{Enum.map_join(indexed, "\n", &prototype(&1, plan))}
    #include "exports.h"

    #{Enum.map_join(indexed, "\n", &wrapper(&1, module, plan))}
    static ErlNifFunc functions[] = {
    #{table}#{cancel}
    };

    static int load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info)
    {
        (void)env; (void)priv; (void)info;
        hp_true = enif_make_atom(env, "true");
        hp_false = enif_make_atom(env, "false");
        return hp_pin() ? #{if plan.terms?, do: "hp_load(env)", else: "0"} : -1;
    }

    /* Without this callback a module cannot be reloaded. */
    static int upgrade(ErlNifEnv *env, void **priv, void **old_priv, ERL_NIF_TERM info)
    {
        (void)old_priv;
        return load(env, priv, info);
    }

    ERL_NIF_INIT(#{module}, functions, load, NULL, upgrade, NULL)
    """
  end

  defp tables(plan) do
    atoms = ordered(plan.atoms)
    shapes = ordered(plan.shapes)
    resources = ordered(plan.resources)

    keys =
      for {{_, keys}, index} <- Enum.with_index(shapes),
          do:
            "static const uint32_t keys#{index}[] = {#{Enum.map_join(keys, ", ", &plan.atoms[&1])}};\n"

    # An array needs an element, hence the empty entries at the end.
    """

    #define HP_ATOMS #{length(atoms)}
    static const char *const hp_atom_names[HP_ATOMS] = {
        #{Enum.map_join(atoms, ", ", &string(Atom.to_string(&1)))}};

    #{keys}static const struct { uint32_t module; bool exception; const uint32_t *keys; } hp_shapes[] = {
    #{for {{module, _}, index} <- Enum.with_index(shapes), do: "    {#{plan.atoms[module]}, #{exception?(module)}, keys#{index}},\n"}    {0, false, NULL}};

    static const char *const hp_descriptions[] = {
        #{Enum.map_join(ordered(plan.descriptions), ",\n    ", &string/1)}};

    #define HP_RESOURCES #{length(resources)}
    #{for index <- 0..(length(resources) - 1)//1, do: "extern void hp_drop#{index}(uint64_t);\nextern uint64_t hp_table#{index}(void);\n"}HP_UNUSED static uint64_t (*const hp_tables[HP_RESOURCES + 1])(void) = {
        #{for index <- 0..(length(resources) - 1)//1, do: "hp_table#{index}, "}NULL};
    static void (*const hp_drops[HP_RESOURCES + 1])(uint64_t) = {
        #{for index <- 0..(length(resources) - 1)//1, do: "hp_drop#{index}, "}NULL};
    static const bool hp_steady[HP_RESOURCES + 1] = {
        #{for name <- resources, do: "#{plan.types[name].steady?}, "}false};
    static const char *const hp_resource_names[HP_RESOURCES + 1] = {
        #{for name <- resources, do: "\"#{name}\", "}NULL};

    #include "hemoplague_terms.h"
    """
  end

  defp exception?(module), do: module != nil and is_map_key(module.__struct__(), :__exception__)

  defp prototype({native, index}, plan) do
    if Native.direct?(native) do
      parameters =
        case Enum.flat_map(native.parameters, &Type.c_abi(&1.type)) do
          [] -> "void"
          types -> Enum.join(types, ", ")
        end

      "extern #{Type.c(native.result)} hp_f#{index}(#{parameters});"
    else
      parameters =
        for %{type: type} <- native.parameters,
            c_type <- c_abi(type),
            do: c_type <> ", "

      nested = Enum.count(native.parameters, &nested?(&1.type, plan))

      scan =
        if nested > 0,
          do:
            "extern int32_t hp_s#{index}(uint64_t, uint64_t#{String.duplicate(", uint64_t", nested)});\n",
          else: ""

      scan <> "extern int32_t hp_f#{index}(uint64_t, #{parameters}uint64_t *);"
    end
  end

  defp c_abi(:string_view), do: Type.c_abi(:binary_view)
  defp c_abi(type), do: if(Type.direct?(type), do: Type.c_abi(type), else: ["uint64_t"])

  defp wrapper({native, index}, module, plan) do
    label = label(native, module)
    direct? = Native.direct?(native)
    arguments = native.parameters |> Enum.zip(names(native)) |> Enum.with_index()

    messages =
      for {{parameter, _}, position} <- arguments,
          do:
            "argument #{position + 1} of #{label} must be #{Type.describe(parameter.type, plan.types)}"

    decode =
      for {{%{type: type}, name}, position} <- arguments do
        refuse =
          raises("ArgumentError", string(Enum.at(messages, position)))

        case type do
          {:resource, resource} ->
            """
                hp_resource *#{name};
                if (!hp_get_resource(env, argv[#{position}], #{plan.resources[resource]}, &#{name}))
                    #{refuse}
            """

          {:list_view, number} when is_number_type(number) ->
            """
                HP_NUMBERS #{name} = {0};
                switch (hp_get_list_#{number}(env, argv[#{position}], &#{name}, "#{Type.describe(number)}")) {
                case HP_READ:
                    break;
                case HP_REFUSED:
                    #{refuses(position, label, Enum.at(messages, position))}
                case HP_NO_MEMORY:
                    return *outcome = HP_RAISE, enif_make_atom(env, "system_limit");
                }
            """

          view when view in [:binary_view, :string_view] ->
            """
                ErlNifBinary #{name};
                if (!hp_get_binary(env, argv[#{position}], &#{name}))
                    #{refuse}
            """

          type when is_scalar(type) ->
            """
                #{Type.c(type)} #{name};
                if (!hp_get_#{type}(env, argv[#{position}], &#{name}))
                    #{refuse}
            """

          # Blood converts the others.
          _ ->
            []
        end
      end

    held? = held?(native, plan)
    alone? = alone?(native, plan)

    hold =
      for {{%{type: {:resource, _}}, name}, _} <- arguments,
          do: "    hp_hold(&call, #{name}, #{alone?});\n"

    nested = for {{%{type: type}, _}, position} <- arguments, nested?(type, plan), do: position

    scan =
      if nested != [] do
        """
            switch (hp_s#{index}((uint64_t)(uintptr_t)env, (uint64_t)(uintptr_t)&call#{Enum.map(nested, &", argv[#{&1}]")})) {
        #{for position <- nested do
          """
              case #{position + 1}:
                  hp_forget(&call);
                  #{refuses(position, label, Enum.at(messages, position))}
          """
        end}    }
            if (hemoplague_last_trap_code() != 0) {
                hp_forget(&call);
                return *outcome = HP_RAISE, hp_trap_error(env, "#{label}", hemoplague_last_trap_code());
            }
        """
      else
        ""
      end

    gone =
      raises(
        "ArgumentError",
        string(
          "#{label} was given a resource that is gone: an earlier call consumed it or trapped while using it"
        )
      )

    lock =
      if held? do
        """
            hp_call call = {.capacity = sizeof(call.few) / sizeof(call.few[0])};
            call.held = call.few;
        #{hold}#{scan}    switch (hp_lock(&call)) {
            case HP_LOCKED:
                break;
            case HP_BUSY:
                return *outcome = HP_RETRY, (ERL_NIF_TERM)0;
            case HP_TWICE:
                #{raises("ArgumentError", string("#{label} was given the same resource twice"))}
            case HP_GONE:
                #{gone}
            case HP_ONLY_READ:
                #{raises("ArgumentError", string("#{label} was given a resource that can only be read now: an earlier call trapped while reading it"))}
            }
        """
      else
        []
      end

    values =
      Enum.map(arguments, fn {{%{type: type}, name}, position} ->
        case type do
          view when view in [:binary_view, :string_view] -> "#{name}.data, #{name}.size"
          {:list_view, number} when is_number_type(number) -> "#{name}.data, #{name}.size"
          {:resource, _} -> "(uint64_t)(uintptr_t)#{name}"
          _ -> if Type.direct?(type), do: name, else: "argv[#{position}]"
        end
      end)

    call =
      if direct?,
        do: "    #{Type.c(native.result)} result = hp_f#{index}(#{Enum.join(values, ", ")});\n",
        else: """
            uint64_t result = 0;
            int32_t status = hp_f#{index}(#{Enum.join(["(uint64_t)(uintptr_t)env"] ++ values ++ ["&result"], ", ")});
        """

    # A result can have parts of these without a copy, see hp_find_part.
    sources =
      for {{%{type: view}, name}, position} <- arguments,
          view in [:binary_view, :string_view],
          not direct?,
          do: "{#{name}, argv[#{position}]}"

    {borrow, unborrow} =
      if sources == [],
        do: {"", ""},
        else:
          {"""
               const hp_source sources[] = {#{Enum.join(sources, ", ")}};
               hp_borrowed.env = env;
               hp_borrowed.sources = sources;
               hp_borrowed.count = #{length(sources)};
           """, "    hp_borrowed.count = 0;\n"}

    # A trap loses the resources of the call, see `hp_lose`. The exception comes first, because freeing them clears
    # the record of the trap.
    lose = [
      if(direct?, do: "", else: "        hp_escape();\n"),
      if(held?, do: "        hp_lose(&call);\n", else: "")
    ]

    release = if held?, do: "    hp_unlock(&call);\n", else: ""

    finish =
      if direct?,
        do: encode_c(native.result, label),
        else: finish(native, label, messages, gone, plan)

    IO.iodata_to_binary([
      "static ERL_NIF_TERM run_f#{index}(ErlNifEnv *env, const ERL_NIF_TERM argv[], enum hp_outcome *outcome)\n{\n",
      "    (void)argv; (void)outcome;\n",
      decode,
      lock,
      borrow,
      call,
      unborrow,
      "    int32_t trap = hemoplague_last_trap_code();\n",
      "    if (trap != 0) {\n        ERL_NIF_TERM raised = hp_trap_error(env, \"#{label}\", trap);\n",
      lose,
      "        return *outcome = HP_RAISE, raised;\n    }\n",
      release,
      finish,
      "}\n",
      entry(native, index, module, plan)
    ])
  end

  # What the VM calls.
  defp entry(%{schedule: :thread}, index, module, _) do
    """
    static ERL_NIF_TERM nif_f#{index}(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
    {
        return hp_start(env, "#{module}", run_f#{index}, argc, argv);
    }
    """
  end

  defp entry(native, index, module, plan) do
    # Functions of plain numbers are the shortest calls, and the clock would double their time.
    timed? =
      native.schedule != :dirty_cpu and
        not (Native.direct?(native) and Enum.all?(native.parameters, &(&1.type in Type.scalars())))

    clock = "    ErlNifTime start = enif_monotonic_time(ERL_NIF_USEC);\n"

    {start, warn} =
      cond do
        native.schedule == :dirty_cpu -> {"", ""}
        timed? -> {clock, warning(native, index, module)}
        true -> {"#ifdef HP_WARN_SLOW\n#{clock}#endif\n", warning(native, index, module)}
      end

    retry =
      if held?(native, plan),
        do: """
            if (outcome == HP_RETRY)
                return enif_schedule_nif(env, "#{native.name}", ERL_NIF_DIRTY_JOB_CPU_BOUND, nif_f#{index}, argc, argv);
        """,
        else: ""

    move =
      case native.schedule do
        {:dirty_cpu, above: size} ->
          """
              if (enif_thread_type() == ERL_NIF_THR_NORMAL_SCHEDULER && hp_larger(env, argc, argv, #{size}u))
                  return enif_schedule_nif(env, "#{native.name}", ERL_NIF_DIRTY_JOB_CPU_BOUND, nif_f#{index}, argc, argv);
          """

        _ ->
          ""
      end

    """
    static ERL_NIF_TERM nif_f#{index}(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
    {
        enum hp_outcome outcome = HP_VALUE;
        (void)argc;
    #{move}#{start}    ERL_NIF_TERM term = run_f#{index}(env, argv, &outcome);
    #{if timed?, do: "    hp_report_time(env, start);\n"}#{warn}#{retry}    return outcome == HP_RAISE ? enif_raise_exception(env, term) : term;
    }
    """
  end

  defp warning(native, index, module) do
    """
    #ifdef HP_WARN_SLOW
        static atomic_uint slow_f#{index};
        hp_warn_slow(env, start, &slow_f#{index}, "#{label(native, module)}");
    #endif
    """
  end

  defp label(native, module), do: "#{inspect(module)}.#{native.name}/#{Native.arity(native)}"

  defp finish(native, label, messages, gone, plan) do
    cases =
      for {parameter, position} <- Enum.with_index(native.parameters),
          not Type.direct?(parameter.type) and not match?({:resource, _}, parameter.type) do
        """
            case #{position + 1}:
                #{refuses(position, label, Enum.at(messages, position))}
        """
      end

    [
      "    switch (status) {\n",
      cases,
      """
          case -1:
              #{not_finite(label)}
          case -7:
              #{raises("ArithmeticError", "\"#{label} returned an integer that is too large for Erlang\"")}
          case -3:
              return *outcome = HP_RAISE, result;
      #{if plan.values?, do: """
            case -4:
                #{raises("ArgumentError", "\"#{label} returned an atom that does not exist yet\"")}
            case -6:
                #{raises("ArgumentError", "\"#{label} returned a value with more than 64 levels\"")}
        """}#{if held?(native, plan), do: "    case -5:\n        #{gone}\n"}    }
          return result;
      """
    ]
  end

  defp not_finite(label) do
    raises(
      "ArithmeticError",
      "\"#{label} returned NaN or infinity, which is not a valid Erlang float\""
    )
  end

  defp raises(exception, message),
    do: "return *outcome = HP_RAISE, hp_error(env, \"Elixir.#{exception}\", #{message});"

  defp refuses(position, label, message),
    do:
      "return *outcome = HP_RAISE, hp_argument_error(env, #{position + 1}, \"#{label}\", #{string(message)});"

  defp encode_c(type, label) when is_float_type(type) do
    """
        if (!isfinite(result))
            #{not_finite(label)}
        return enif_make_double(env, (double)result);
    """
  end

  defp encode_c(:bool, _), do: "    return result ? hp_true : hp_false;\n"

  defp encode_c(type, _) when is_number_type(type) do
    kind = if Type.signed?(type), do: "int64", else: "uint64"
    "    return enif_make_#{kind}(env, result);\n"
  end

  # Messages can quote conditions from the user's source.
  defp string(text) do
    escaped = for <<byte <- text>>, into: "", do: escape(byte)
    "\"#{escaped}\""
  end

  defp escape(byte) when byte in [?", ?\\, ??], do: <<?\\, byte>>
  defp escape(byte) when byte in 32..126, do: <<byte>>
  defp escape(byte), do: "\\" <> String.pad_leading(Integer.to_string(byte, 8), 3, "0")
end
