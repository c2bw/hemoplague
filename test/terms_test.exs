defmodule Hemoplague.TermsTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.{Person, Terms}

  @point %{x: 1.5, y: -2.0}

  test "random values of every type survive the way there and back" do
    :rand.seed(:exsss, {1, 2, 3})

    for _ <- 1..300, {function, generate} <- generators() do
      value = generate.()
      assert {function, apply(Terms, function, [value])} == {function, value}
    end
  end

  defp generators do
    [
      bytes: fn -> :rand.bytes(int(0..200)) end,
      string: &string/0,
      ints: fn -> list(fn -> int(-9_223_372_036_854_775_808..9_223_372_036_854_775_807) end) end,
      small_ints: fn -> list(fn -> int(-128..127) end) end,
      floats: fn -> list(&float/0) end,
      bools: fn -> list(&bool/0) end,
      nested: fn -> list(fn -> list(&string/0) end) end,
      option: fn -> maybe(fn -> int(-2_147_483_648..2_147_483_647) end) end,
      tuple: fn -> {int(0..255), {string(), bool()}, :rand.bytes(int(0..9))} end,
      map: fn -> Map.new(list(fn -> {string(), list(fn -> int(0..4_294_967_295) end)} end)) end,
      person: fn ->
        %Person{name: string(), age: int(0..255), tags: list(&string/0), home: maybe(&point/0)}
      end,
      point: &point/0,
      shape: fn ->
        Enum.random([
          :empty,
          {:circle, point(), float()},
          {:polygon, %{points: list(&point/0), closed: bool()}},
          {:tagged, string()}
        ])
      end,
      color: fn -> Enum.random([:red, :dark_blue]) end,
      percent: fn -> int(0..100) end,
      percents: fn -> list(fn -> int(0..100) end) end
    ]
  end

  defp int(first..last//_), do: first + :rand.uniform(last - first + 1) - 1
  defp float, do: (:rand.uniform() - 0.5) * :math.pow(10, int(-300..300))
  defp bool, do: int(0..1) == 1
  defp point, do: %{x: float(), y: float()}
  defp maybe(generate), do: if(bool(), do: generate.())
  defp list(generate), do: for(_ <- 1..int(0..12)//1, do: generate.())

  defp string,
    do: for(_ <- 1..int(0..20)//1, into: "", do: Enum.random(~w(a Z é 漢 🩸 0) ++ [<<0>>]))

  test "large values" do
    assert Terms.range(200_000) == Enum.to_list(0..199_999)
    assert Terms.ints(Enum.to_list(1..200_000)) == Enum.to_list(1..200_000)
    big = String.duplicate("é", 1_000_000)
    assert Terms.string(big) == big
    map = Map.new(1..5000, &{Integer.to_string(&1), [&1]})
    assert Terms.map(map) == map
  end

  test "f32 values are rounded like scalars" do
    assert [rounded] = Terms.singles([0.1])
    assert_in_delta rounded, 0.1, 1.0e-7
  end

  test "terms that do not fit are refused, with the reason" do
    for wrong <- [
          {:bytes, :a, "a binary"},
          {:bytes, <<1::3>>, "a binary"},
          {:string, <<255>>, "a string of valid UTF-8"},
          {:string, ~c"a", "a string of valid UTF-8"},
          {:ints, [1, 9_223_372_036_854_775_808], "[1]", "an integer from -9"},
          {:ints, [1 | 2], "a list"},
          {:ints, [1.0], "[0]", "an integer"},
          {:ints, :a, "a list"},
          {:small_ints, [128], "[0]", "an integer from -128 to 127 (i8)"},
          {:singles, [1.0e300], "[0]", "a float within the range of f32"},
          {:bools, [nil], "[0]", "a boolean"},
          {:option, false, "nil or an integer"},
          {:tuple, {1, {"a", true}}, "a tuple {an integer from 0 to 255 (u8), a tuple {"},
          {:map, [{"a", [1]}], "a map, each key a string of valid UTF-8 and each value a list"},
          {:map, %{a: [1]}, ".key(a)", "a string of valid UTF-8"},
          # Both keys are the same f32.
          {:single_keys, %{0.1 => true, 0.10000000001 => false}, "a map"},
          {:person, %{name: "a", age: 1, tags: [], home: nil}, "a %Hemoplague.Test.Person{}"},
          {:person, %Person{name: nil}, ".name", "a string of valid UTF-8"},
          {:point, %{x: 1.0}, "a map with exactly the keys :x, :y (geo.Point)"},
          {:point, Map.put(@point, :z, 1.0), "a map with exactly the keys"},
          {:point, %{@point | x: 1}, ".x", "a float"},
          {:point, %{"x" => 1.0, "y" => 1.0}, "a map with exactly the keys"},
          {:marker, %{}, ":marker"},
          {:shape, :circle, "one of :empty, {:circle, _, _}, {:polygon, %{}}, {:tagged, _}"},
          {:shape, {:circle, @point}, "one of"},
          {:shape, {:polygon, %{points: []}}, "one of"},
          {:color, :DarkBlue, "one of :red, :dark_blue (terms.Color)"},
          {:percent, 101, "an integer from 0 to 255 (u8) with self <= 100"},
          {:percents, [1, 101], "[1]", "an integer from 0 to 255 (u8) with self <= 100"}
        ] do
      {function, value, place, message} =
        case wrong do
          {function, value, place, message} -> {function, value, " at " <> place, message}
          {function, value, message} -> {function, value, "", message}
        end

      error = assert_raise ArgumentError, fn -> apply(Terms, function, [value]) end

      assert error.message =~
               "argument 1 of Hemoplague.Test.Terms.#{function}/1#{place} must be #{message}"
    end
  end

  test "a struct with extra or missing keys is refused" do
    person = %Person{name: "a"}
    assert Terms.person(person) == person
    assert_raise ArgumentError, fn -> Terms.person(Map.put(person, :extra, 1)) end
    assert_raise ArgumentError, fn -> Terms.person(Map.delete(person, :age)) end
    assert_raise ArgumentError, fn -> Terms.person(%{person | __struct__: Range}) end
  end

  test "results" do
    assert Terms.nothing() == :ok
    assert Terms.marker(:marker) == :marker
    assert Terms.check(5) == {:ok, 5}
    assert Terms.check(0) == {:error, :not_found}
    assert Terms.check(11) == {:error, {:too_big, %{limit: 9, got: 11}}}
    assert Terms.check_only(1) == :ok
    assert Terms.check_only(0) == {:error, :not_found}
    assert Terms.result(true) == {:ok, "yes"}
    assert Terms.result(false) == {:error, "no"}
  end

  test "results can be views of arguments" do
    assert Terms.words("a bc é") == ["a", "bc", "é"]
    assert Terms.tail("hello", 2) == "llo"
    assert Terms.tail("hello", 5) == ""
    assert Terms.rest([1, 2, 3]) == [2, 3]
    assert Terms.first([]) == nil
    assert Terms.first([@point]) == @point
  end

  test "NaN deep inside a result raises" do
    error = assert_raise ArithmeticError, fn -> Terms.bad_floats(3) end
    assert error.message =~ "Hemoplague.Test.Terms.bad_floats/1 returned NaN or infinity"
    assert Terms.bad_floats(0) == []
  end

  test "a trap after arguments were converted" do
    error = assert_raise Hemoplague.TrapError, fn -> Terms.trap_late(["a"], 1) end
    assert %{kind: :bounds_check, function: "Hemoplague.Test.Terms.trap_late/2"} = error
    assert Terms.trap_late(["a"], 0) == "a"
  end

  test "calls from many processes" do
    1..100
    |> Task.async_stream(fn i ->
      for j <- 1..200 do
        person = %Person{name: "#{i}", age: rem(j, 256), tags: ["#{j}"]}
        assert Terms.person(person) == person
        assert_raise Hemoplague.TrapError, fn -> Terms.trap_late(["#{i}"], j) end
      end
    end)
    |> Enum.each(&assert match?({:ok, _}, &1))
  end

  test "functions are found with their names, docs and types" do
    functions = Terms.__info__(:functions)
    assert {:join, 2} in functions
    for name <- [:generic, :callback, :appends, :array], do: refute(functions[name])

    {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(Terms)
    {_, _, signature, doc, _} = Enum.find(docs, &match?({{:function, :join, 2}, _, _, _, _}, &1))
    assert signature == ["join(parts, by)"]
    assert doc["en"] =~ "Joins `parts`."

    {:ok, specs} = Code.Typespec.fetch_specs(Terms)

    spec = fn name ->
      {_, [spec]} = Enum.find(specs, &match?({{^name, _}, _}, &1))

      name
      |> Code.Typespec.spec_to_quoted(spec)
      |> Macro.to_string()
      |> String.replace(
        ~r/\(?\n *\)?/,
        &if(&1 =~ "(", do: "(", else: if(&1 =~ ")", do: ")", else: " "))
      )
    end

    assert spec.(:join) == "join([String.t()], String.t()) :: String.t()"
    assert spec.(:color) == "color(:red | :dark_blue) :: :red | :dark_blue"
    assert spec.(:person) =~ "%Hemoplague.Test.Person{"
    assert spec.(:check_only) =~ ":ok | {:error, "
  end
end
