defmodule Hemoplague.Library do
  @moduledoc false
  # What the Blood compiler says about the user's sources: the public functions of a namespace and
  # every type they use. Text from Blood is given a meaning here, or a reason why it has none.

  import Hemoplague.Type, only: [is_scalar: 1]
  alias Hemoplague.{Signature, Toolchain, Type}

  defstruct [:namespace, :functions, :types]

  @binaries {:list_view, :binary_view}

  @doc """
  Reads the functions of the first of `namespaces` from the package in the workspace `work`.

  `namespaces` are all those in the sources. Returns the functions by name. One that Elixir cannot
  call has `:error` with the reason. `options` are `:structs`, a map from names of Blood structs to
  Elixir modules, `:untagged`, names of enums, and `:also`, more names to ask for.
  """
  def read(work, [namespace | _] = namespaces, options, toolchain) do
    state =
      Map.merge(options, %{work: work, toolchain: toolchain, items: %{}, types: %{}})

    # The compiler takes two seconds for an answer of any size, so this asks for everything.
    with {:ok, items} <- show(Enum.map(namespaces, &(&1 <> ".*")) ++ options.also, state),
         {:ok, functions, state} <- functions(namespace, %{state | items: items}),
         :ok <- unused(state) do
      {:ok, %__MODULE__{namespace: namespace, functions: functions, types: state.types}}
    end
  end

  defp functions(namespace, state) do
    prefix = namespace <> "."

    parsed =
      for {name, %{"sig" => sig} = item} <- state.items,
          String.starts_with?(name, prefix) and sig =~ ~r/\Apub (\w+ )*fn /,
          do: {String.replace_prefix(name, prefix, ""), item, Signature.function(sig)}

    names =
      for {_, _, {:ok, function}} <- parsed,
          type <-
            Enum.map(function.parameters, & &1.type) ++
              [function.result | function.fails] ++
              Enum.flat_map(function.needs, &message(&1, namespace, state)),
          name <- names(type, namespace, state),
          do: resolve(name, namespace, state)

    with {:ok, state} <- load(names, state) do
      functions =
        Map.new(parsed, fn {name, item, parsed} ->
          function =
            try do
              function(parsed, namespace, state)
            catch
              {:unsupported, reason} -> %{error: reason}
            end

          {name, Map.merge(function, %{doc: item["doc"], signature: item["sig"]})}
        end)

      {:ok, functions, state}
    end
  end

  defp function({:error, reason}, _, _), do: throw({:unsupported, reason})

  defp function({:ok, function}, namespace, state) do
    needs = function.needs |> Enum.map(&need(&1, namespace, state)) |> Enum.uniq()

    parameters =
      for parameter <- function.parameters do
        type = meaning(parameter.type, namespace, state)
        owned = Type.owned(type)

        cond do
          match?({:resource, _}, owned) ->
            :ok

          type == @binaries and parameter.mode == :read ->
            :ok

          parameter.mode == :mut ->
            throw(
              {:unsupported,
               "changes its parameter `#{parameter.name}`, which only works for resources"}
            )

          reason = no_argument(owned, state.types) ->
            throw({:unsupported, "takes #{reason}"})

          true ->
            :ok
        end

        # Slices of numbers and `[[u8]]` need no memory from Blood.
        type =
          cond do
            Type.direct?(type) or type == @binaries -> type
            owned == :string and parameter.mode == :read -> :string_view
            true -> owned
          end

        %{name: parameter.name, mode: parameter.mode, type: type}
      end

    result = meaning(function.result, namespace, state)

    result =
      case Enum.map(function.fails, &meaning(&1, namespace, state)) do
        [] -> result
        [error] -> {:result, result, error}
        _ -> throw({:unsupported, "has several error types in `fails`. Put them into one enum"})
      end

    if reason = no_result(result, state.types), do: throw({:unsupported, "returns #{reason}"})
    %{parameters: parameters, result: result, fails?: function.fails != [], needs: needs}
  end

  # A service that Hemoplague can provide: `beam.Vm`, or one of the user's whose operation `send`
  # passes a message to a process.
  defp need({:name, name, []}, namespace, state) do
    service = resolve(name, namespace, state)

    case {service, sends(service, state)} do
      {"beam.Vm", _} ->
        :vm

      {_, {:ok, message}} ->
        type = meaning(message, parent(service), state)

        if reason = no_part(type, state.types, [:message]),
          do: throw({:unsupported, "sends #{reason}"})

        {:sender, service, type}

      _ ->
        throw(
          {:unsupported,
           "needs `#{service}`. Blood code in a NIF can only use `beam.Vm` and services with " <>
             "the one operation `send(to: beam.Pid, message: T) -> bool`, not I/O"}
        )
    end
  end

  defp need(_, _, _), do: throw({:unsupported, "has `needs` that are not plain services"})

  # The type of the messages of a service, as syntax.
  defp message({:name, name, []}, namespace, state) do
    case sends(resolve(name, namespace, state), state) do
      {:ok, type} -> [type]
      :error -> []
    end
  end

  defp message(_, _, _), do: []

  defp sends(service, state) do
    with %{"sig" => "pub service " <> _} <- state.items[service],
         %{"sig" => sig} <- state.items[service <> ".send"],
         {:ok, function} <- Signature.function(sig),
         %{result: {:name, "bool", []}, needs: [], fails: []} <- function,
         [%{type: {:name, "beam.Pid", []}, mode: :read}, %{type: type, mode: :read}] <-
           function.parameters do
      {:ok, type}
    else
      _ -> :error
    end
  end

  # Blood's names for a type, as in `Vec<Point>`: `Vec` is known and `Point` is not.
  defp names({:name, name, arguments}, namespace, state) do
    own = if known(name, namespace, state), do: [], else: [name]
    own ++ Enum.flat_map(arguments, &names(&1, namespace, state))
  end

  defp names({:tuple, types}, namespace, state),
    do: Enum.flat_map(types, &names(&1, namespace, state))

  defp names({_, type}, namespace, state), do: names(type, namespace, state)
  defp names(:closure, _, _), do: []

  # What a name of Blood itself stands for, or nil. The user may have a type of the same name.
  defp known(name, namespace, state) do
    item = state.items[resolve(name, namespace, state)]
    # A function can have the name of a type, too.
    own? = item != nil and item["sig"] =~ ~r/\A(\w+ )*(struct|enum|type) /
    opaque(name) || if(own?, do: nil, else: builtin(name))
  end

  defp builtin("std." <> name) when name in ["Vec", "Option", "Map", "Result"], do: name
  defp builtin(name) when name in ["Vec", "Option", "Map", "Result", "str"], do: name

  defp builtin(name),
    do: if(Enum.any?(Type.scalars(), &(Atom.to_string(&1) == name)), do: name)

  # Types that Hemoplague converts by code of its own.
  defp opaque("std.bigint.BigInt"), do: :integer
  defp opaque("beam.Pid"), do: :pid
  defp opaque("beam.Term"), do: :term
  defp opaque("beam.Value"), do: :value
  defp opaque("beam.Iodata"), do: :iodata
  defp opaque(_), do: nil

  # A name may be relative to its own namespace or to one of those around it.
  defp resolve(name, namespace, state) do
    parts = String.split(namespace, ".")

    length(parts)..1//-1
    |> Enum.map(&Enum.join(Enum.take(parts, &1) ++ [name], "."))
    |> Enum.find(name, &is_map_key(state.items, &1))
  end

  # Loads definitions and those of the types they mention, and then gives all of them a meaning.
  defp load(names, state) do
    with {:ok, state} <- fetch(names, state) do
      {:ok,
       %{
         state
         | types: Map.new(state.types, fn {name, type} -> {name, link(type, name, state)} end)
       }}
    end
  end

  defp fetch(names, state) do
    case names |> Enum.uniq() |> Enum.reject(&is_map_key(state.types, &1)) do
      [] ->
        {:ok, state}

      names ->
        # Only types of the standard library are not here yet.
        with {:ok, more} <- show(Enum.reject(names, &is_map_key(state.items, &1)), state) do
          items = Map.merge(state.items, more)
          definitions = Map.new(names, &{&1, definition(items[&1], &1, state)})

          mentioned =
            for {name, definition} <- definitions,
                type <- Type.inner(definition),
                inner <- names(type, parent(name), state),
                do: resolve(inner, parent(name), state)

          fetch(mentioned, %{state | items: items, types: Map.merge(state.types, definitions)})
        end
    end
  end

  defp parent(name), do: name |> String.split(".") |> Enum.drop(-1) |> Enum.join(".")

  defp show([], _), do: {:ok, %{}}

  defp show(names, state) do
    args = ["--json", "show", "--sig", "--docs" | names]
    %{blood: %{path: path}, store: store} = state.toolchain
    {output, _} = Toolchain.run_blood(path, args, cd: state.work, store: store)

    case decode(output) do
      %{"diagnostics" => [_ | _] = diagnostics} ->
        {:error, Enum.map_join(diagnostics, "\n", &text/1)}

      %{"items" => items} ->
        {:ok, for(%{"sig" => _} = item <- items, into: %{}, do: {item["name"], item})}

      # The answer about a single name is not a list.
      %{"name" => name, "sig" => _} = item ->
        {:ok, %{name => item}}

      %{"error" => "not_found"} ->
        {:ok, %{}}

      %{"message" => message} ->
        {:error, message}

      _ ->
        {:error, String.trim(output)}
    end
  end

  defp text(diagnostic) when is_binary(diagnostic), do: diagnostic
  defp text(diagnostic), do: diagnostic["text"] || diagnostic["message"] || inspect(diagnostic)

  # Blood may print warnings before its answer, such as one about the permissions of its cache.
  defp decode(output) do
    output |> String.replace(~r/\A(blood: .*\n)+/, "") |> :json.decode()
  rescue
    ErlangError -> nil
  end

  defp definition(nil, name, _), do: %{kind: :unsupported, reason: "`#{name}`, an unknown type"}

  defp definition(%{"sig" => sig} = item, name, state) do
    members = item["member_docs"]

    cond do
      sig =~ ~r/\A(pub |priv )?type / ->
        case Regex.run(~r/= (.*?) where (.*)\z/s, sig) do
          [_, base, condition] ->
            %{kind: :refined, base: Signature.type!(base), condition: condition}

          nil ->
            %{kind: :unsupported, reason: "the type alias `#{name}`"}
        end

      sig =~ ~r/\blinear\b/ ->
        %{kind: :unsupported, reason: "the linear type `#{name}`"}

      sig =~ ~r/</ ->
        %{kind: :unsupported, reason: "the generic type `#{name}`"}

      not (sig =~ ~r/\Apub /) ->
        %{kind: :unsupported, reason: "`#{name}`, which is not `pub`"}

      sig =~ ~r/\bstruct / and item["text"] =~ ~r/^  priv /m ->
        if String.starts_with?(name, "std."),
          do: %{kind: :unsupported, reason: "`#{name}`, whose fields are private"},
          else: %{kind: :resource, steady?: steady?([name], state, [])}

      sig =~ ~r/\bstruct / ->
        fields = for member <- members, do: field(member["name"], Signature.type!(member["ty"]))
        %{kind: :struct, fields: fields, atom: atom(name), module: state.structs[name]}

      sig =~ ~r/\benum / ->
        variants =
          for member <- members do
            payload =
              case Signature.payload(member["ty"]) do
                {:named, fields} -> {:named, for({name, type} <- fields, do: field(name, type))}
                payload -> payload
              end

            %{name: member["name"], atom: atom(member["name"]), payload: payload}
          end

        atoms = Enum.map(variants, & &1.atom)

        untagged? = name in state.untagged

        cond do
          nil in atoms or Enum.uniq(atoms) != atoms ->
            %{
              kind: :unsupported,
              reason: "`#{name}`, whose variants are not distinct atoms besides nil"
            }

          untagged? and
              not Enum.all?(variants, &match?(%{payload: {:positional, [_]}}, &1)) ->
            %{
              kind: :unsupported,
              reason: "`#{name}`, which is :untagged but has a variant without exactly one value"
            }

          untagged? ->
            bare = fn %{payload: {_, [type]}} = variant -> %{variant | payload: {:bare, type}} end
            %{kind: :enum, variants: Enum.map(variants, bare)}

          true ->
            %{kind: :enum, variants: variants}
        end

      true ->
        %{kind: :unsupported, reason: "`#{name}`"}
    end
  end

  # Whether nobody can change a value of this type while only reading it. Everything that is not known
  # to be so counts as changeable, above all `std.sync`, closures and type parameters.
  defp steady?([], _, _), do: true

  defp steady?([name | rest], state, seen) do
    item = state.items[name]

    texts =
      cond do
        name in seen ->
          []

        item == nil ->
          nil

        item["sig"] =~ ~r/\b(struct|enum) / ->
          for %{"ty" => text} <- item["member_docs"], do: text

        true ->
          Regex.run(~r/\btype .*?= (.*?)(?: where .*)?\z/s, item["sig"], capture: :all_but_first)
      end

    texts = texts && Enum.reject(texts, &is_nil/1)

    if texts == nil or Enum.any?(texts, &(&1 =~ "->")) do
      false
    else
      # Names, but not those of the fields of an enum.
      inside =
        for text <- texts,
            [inner] <- Regex.scan(~r/\b[A-Za-z_][\w.]*\b(?!\s*:)/, text),
            known(inner, parent(name), state) == nil,
            do: resolve(inner, parent(name), state)

      steady?(inside ++ rest, state, [name | seen])
    end
  end

  # Blood shows `r#` before keywords only inside of enums.
  defp field("r#" <> name, type), do: field(name, type)
  defp field(name, type), do: %{name: name, atom: String.to_atom(name), type: type}

  defp atom(name),
    do: name |> String.split(".") |> List.last() |> Macro.underscore() |> String.to_atom()

  # Replaces the syntax inside a definition by types.
  defp link(definition, name, state) do
    mean = &meaning(&1, parent(name), state)
    fields = &for(field <- &1, do: %{field | type: mean.(field.type)})

    try do
      case definition do
        %{kind: :struct} ->
          %{definition | fields: fields.(definition.fields)}

        %{kind: :refined} ->
          case mean.(definition.base) do
            base when is_scalar(base) -> %{definition | base: base}
            _ -> %{kind: :unsupported, reason: no_refinement(name)}
          end

        %{kind: :enum} ->
          variants =
            for variant <- definition.variants do
              payload =
                case variant.payload do
                  :none -> :none
                  {:bare, type} -> {:bare, mean.(type)}
                  {:positional, types} -> {:positional, Enum.map(types, mean)}
                  {:named, named} -> {:named, fields.(named)}
                end

              %{variant | payload: payload}
            end

          %{definition | variants: variants}

        other ->
          other
      end
    catch
      {:unsupported, reason} ->
        %{kind: :unsupported, reason: "`#{name}`, which contains #{reason}"}
    end
  end

  defp meaning(:closure, _, _), do: throw({:unsupported, "takes or returns a function"})

  defp meaning({:array, _}, _, _),
    do: throw({:unsupported, "has an array of fixed size. Use a `Vec`"})

  defp meaning({:tuple, []}, _, _), do: :unit
  defp meaning({:tuple, types}, ns, state), do: {:tuple, Enum.map(types, &meaning(&1, ns, state))}

  defp meaning({:slice, type}, ns, state) do
    case meaning(type, ns, state) do
      :u8 -> :binary_view
      type -> {:list_view, type}
    end
  end

  defp meaning({:view, type}, ns, state) do
    case meaning(type, ns, state) do
      :string -> :string_view
      type when is_scalar(type) -> type
      type -> {:view, type}
    end
  end

  defp meaning({:name, name, arguments}, ns, state) do
    case {known(name, ns, state), Enum.map(arguments, &meaning(&1, ns, state))} do
      {type, []} when type in [:integer, :pid, :term, :value, :iodata] -> type
      {"str", []} -> :string
      {"Vec", [:u8]} -> :binary
      {"Vec", [type]} -> {:list, type}
      {"Option", [type]} -> {:option, type}
      {"Map", [key, value]} -> {:map, key, value}
      {"Result", [ok, error]} -> {:result, ok, error}
      {nil, _} -> nominal(resolve(name, ns, state), state)
      {scalar, []} -> String.to_existing_atom(scalar)
    end
  end

  defp nominal(name, state) do
    case state.types[name] do
      %{kind: :unsupported, reason: reason} -> throw({:unsupported, "uses #{reason}"})
      # Definitions hold types after `load`, and syntax before.
      %{kind: :refined, base: base} when is_scalar(base) -> {:refined, name, base}
      %{kind: :refined, base: base} -> refined(name, meaning(base, parent(name), state))
      %{kind: kind} -> {kind, name}
    end
  end

  defp refined(name, base) when is_scalar(base), do: {:refined, name, base}
  # Blood 0.0.25 cannot check a refined `str` without a trap.
  defp refined(name, _),
    do: throw({:unsupported, "uses #{no_refinement(name)}"})

  defp no_refinement(name), do: "`#{name}`, a refinement of a type that is not a number"

  # Why a type cannot be an argument, or nil. `seen` are the names around it.
  defp no_argument(type, types, seen \\ []) do
    case type do
      view when view in [:string_view, :binary_view] ->
        "a view inside another type. Use an owned type"

      {view, _} when view in [:list_view, :view] ->
        "a view inside another type. Use an owned type"

      {:result, _, _} ->
        "a `Result`"

      other ->
        no_type(other, types, seen, &no_argument/3)
    end
  end

  defp no_result({:result, ok, error}, types),
    do: no_success(ok, types) || no_part(error, types, [:result])

  defp no_result(type, types), do: no_success(type, types)

  defp no_success(:unit, _), do: nil
  defp no_success(type, types), do: no_part(type, types, [])

  defp no_part({:result, _, _}, _, _), do: "a `Result` inside another type"
  defp no_part(type, types, seen), do: no_type(type, types, seen, &no_part/3)

  defp bare_resource?(%{kind: :enum, variants: variants}, types),
    do:
      Enum.any?(for(%{payload: {:bare, type}} <- variants, do: type), &Type.resource?(&1, types))

  defp bare_resource?(_, _), do: false

  defp no_type(type, types, seen, check) do
    inside = fn name ->
      Enum.find_value(Type.children(type, types), &check.(&1, types, [name | seen]))
    end

    case type do
      :unit ->
        "`()` inside another type"

      {:option, {:option, _}} ->
        "an `Option` inside an `Option`, as both would be nil"

      {kind, name} when kind in [:struct, :enum] ->
        cond do
          types[name].kind == :unsupported -> types[name].reason
          name in seen -> nil
          Type.recursive?(type, types) -> no_recursive(type, types, seen, check)
          reason = inside.(name) -> reason
          bare_resource?(types[name], types) -> "a resource in `#{name}`, which is :untagged"
          true -> nil
        end

      {:resource, name} ->
        # What is converted from a view cannot give a resource away.
        place =
          Enum.find_value(seen, fn
            :map -> "a `Map`"
            :result -> "an error"
            :message -> "a message"
            view when view in [:view, :list_view] -> "a view"
            _ -> nil
          end)

        if place, do: "the resource `#{name}` in #{place}"

      type when is_tuple(type) ->
        inside.(elem(type, 0))

      _ ->
        nil
    end
  end

  # Looks at each type inside only once: there can be very many ways from one to another. Where they
  # are does not matter, as that only counts for resources, which are refused here.
  defp no_recursive(type, types, seen, check) do
    inside =
      for {kind, name} = t <- Type.closure([type], types), kind in [:struct, :enum], do: {t, name}

    seen = Enum.map(inside, &elem(&1, 1)) ++ seen

    Enum.find_value(inside, fn {inner, name} ->
      if types[name].kind == :unsupported,
        do: types[name].reason,
        else:
          no_recursion(inner, types) ||
            Enum.find_value(Type.children(inner, types), &check.(&1, types, seen))
    end)
  end

  defp no_recursion({kind, name} = type, types) do
    cond do
      not Type.recursive?(type, types) ->
        nil

      Type.resource?(type, types) ->
        "the recursive type `#{name}`, which contains a resource"

      # Reading tries one variant after the other. With two that fit the same term, the time would
      # double with each level.
      kind == :enum and ambiguous?(type, types) ->
        "`#{name}`, which is :untagged and contains itself in two variants of one kind"

      true ->
        nil
    end
  end

  defp ambiguous?({:enum, name} = type, types) do
    kinds =
      for %{payload: {:bare, inner}} <- types[name].variants,
          type in Type.closure([inner], types),
          do: term_kind(inner, types)

    :any in kinds or Enum.uniq(kinds) != kinds
  end

  defp term_kind({:list, _}, _), do: :list
  defp term_kind({:tuple, _}, _), do: :tuple
  defp term_kind({:struct, _}, _), do: :map
  defp term_kind({:map, _, _}, _), do: :map

  defp term_kind({:enum, name}, types) do
    if Enum.any?(types[name].variants, &match?(%{payload: {:bare, _}}, &1)),
      do: :any,
      else: :tuple
  end

  defp term_kind(_, _), do: :any

  defp unused(state) do
    named =
      Enum.map(state.structs, &{:structs, :struct, elem(&1, 0)}) ++
        Enum.map(state.untagged, &{:untagged, :enum, &1})

    Enum.find_value(named, :ok, fn {option, kind, name} ->
      case state.types[name] do
        %{kind: ^kind} ->
          nil

        %{kind: :unsupported, reason: reason} ->
          {:error, "the option #{inspect(option)} names #{reason}"}

        _ ->
          article = if kind == :enum, do: "an", else: "a"

          {:error,
           "the option #{inspect(option)} names #{name}, but no public function uses " <>
             "#{article} #{kind} of that name"}
      end
    end)
  end
end
