defmodule Hemoplague.Signature do
  @moduledoc false
  # Parses the signatures that `blood map` and `blood show` print. Types become a syntax tree:
  #
  #   {:name, name, arguments} | {:view, type} | {:slice, type} | {:tuple, types} | :closure |
  #   {:array, type}
  #
  # `Hemoplague.Library` gives them a meaning.

  @token ~r/\s*(->|r(#+)".*?"\2|\.\.\.|r?#?[A-Za-z_][A-Za-z0-9_.]*|[0-9][A-Za-z0-9_.]*|"(?:[^"\\]|\\.)*"|\S)/s

  @doc "Parses `pub fn name(parameters) -> result needs { .. } fails { .. }`."
  def function(text) do
    parse(text)
  rescue
    # New syntax must not keep the other functions from Elixir.
    _ in [FunctionClauseError, CaseClauseError, MatchError, ArgumentError] ->
      {:error, "has a signature that Hemoplague cannot read: #{text}"}
  end

  defp parse(text) do
    tokens = tokens(text)
    [_name | rest] = tokens |> Enum.drop_while(&(&1 != "fn")) |> tl()

    case rest do
      ["<" | _] ->
        {:error, "is generic"}

      ["(" | rest] ->
        {parameters, rest} = parameters(rest, [])

        {result, rest} =
          case rest do
            ["->" | rest] -> type(rest)
            rest -> {{:tuple, []}, rest}
          end

        {:ok,
         %{
           parameters: parameters,
           result: result,
           needs: clause(rest, "needs"),
           fails: clause(rest, "fails")
         }}
    end
  end

  @doc "Parses a type on its own."
  def type!(text) do
    {type, []} = text |> tokens() |> type()
    type
  end

  @doc "Parses what follows the name of an enum variant: nothing, `(types)` or `{ fields }`."
  def payload(nil), do: :none

  def payload(text) do
    case tokens(text) do
      ["(" | rest] ->
        {types, []} = types(rest, ")", [])
        {:positional, types}

      ["{" | rest] ->
        {:named, fields(rest, [])}
    end
  end

  defp tokens(text),
    do: @token |> Regex.scan(text, capture: :all_but_first) |> Enum.map(&hd/1)

  defp parameters([")" | rest], acc), do: {Enum.reverse(acc), rest}
  defp parameters(["," | rest], acc), do: parameters(rest, acc)

  defp parameters([mode, name, ":" | rest], acc) when mode in ["mut", "move"],
    do: parameter(String.to_atom(mode), name, rest, acc)

  defp parameters([name, ":" | rest], acc), do: parameter(:read, name, rest, acc)

  defp parameter(mode, name, rest, acc) do
    {type, rest} = type(rest)
    parameters(skip_default(rest, 0), [%{mode: mode, name: name, type: type} | acc])
  end

  # A default value is any expression. Its end is the next comma or parenthesis outside brackets.
  # A comma can also be one between type arguments, as in `Map.new<str, i64>()`.
  defp skip_default([")" | _] = rest, 0), do: rest
  defp skip_default([",", _, ":" | _] = rest, 0), do: rest
  defp skip_default([",", mode, _, ":" | _] = rest, 0) when mode in ["mut", "move"], do: rest

  defp skip_default([t | rest], depth) when t in ["(", "[", "{"],
    do: skip_default(rest, depth + 1)

  defp skip_default([t | rest], depth) when t in [")", "]", "}"],
    do: skip_default(rest, depth - 1)

  defp skip_default([_ | rest], depth), do: skip_default(rest, depth)

  defp fields(["}"], acc), do: Enum.reverse(acc)
  defp fields(["," | rest], acc), do: fields(rest, acc)

  defp fields([name, ":" | rest], acc) do
    {type, rest} = type(rest)
    fields(rest, [{name, type} | acc])
  end

  defp type(tokens) do
    {type, rest} = atom(tokens)

    # `A -> B` is a closure in a parameter. The arrow of the result never comes after a type.
    case rest do
      ["->" | rest] ->
        {_, rest} = type(rest)
        {:closure, rest}

      _ ->
        {type, rest}
    end
  end

  defp atom(["view" | rest]) do
    {type, rest} = atom(rest)
    {{:view, type}, rest}
  end

  defp atom(["[" | rest]) do
    case type(rest) do
      {type, ["]" | rest]} -> {{:slice, type}, rest}
      {type, [";" | rest]} -> {{:array, type}, rest |> Enum.drop_while(&(&1 != "]")) |> tl()}
    end
  end

  defp atom(["(" | rest]) do
    case types(rest, ")", []) do
      {[type], rest} -> {type, rest}
      {types, rest} -> {{:tuple, types}, rest}
    end
  end

  defp atom([mode | rest]) when mode in ["mut", "move"], do: atom(rest)

  defp atom([name, "<" | rest]) do
    {arguments, rest} = types(rest, ">", [])
    {{:name, name, arguments}, rest}
  end

  defp atom([name | rest]), do: {{:name, name, []}, rest}

  defp types([close | rest], close, acc), do: {Enum.reverse(acc), rest}
  defp types(["," | rest], close, acc), do: types(rest, close, acc)

  defp types(tokens, close, acc) do
    {type, rest} = type(tokens)
    types(rest, close, [type | acc])
  end

  defp clause(tokens, keyword) do
    case Enum.drop_while(tokens, &(&1 != keyword)) do
      [_, "{" | rest] ->
        {types, _} = types(rest, "}", [])
        types

      _ ->
        []
    end
  end
end
