defmodule Hemoplague.StringsTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Job
  alias Hemoplague.Test.Strings

  # Not a constant: the compiler would make a binary of its own from a part of it.
  defp text, do: String.duplicate("añ語😀 ", Process.get(:times, 1_000))

  defp kept(binary), do: :binary.referenced_byte_size(binary)

  test "a string arrives without a copy, on any scheduler" do
    text = text()
    in_thread = &Job.await(Strings.same_in_thread(&1))

    for same <- [&Strings.same/1, &Strings.same_limited/1, &Strings.same_dirty/1, in_thread] do
      part = binary_part(text, 0, 500 * 11)
      assert same.(part) == part
      # A copy would only have its own bytes.
      assert kept(same.(part)) == byte_size(text)
      assert same.("") == ""
      assert same.("short") == "short"
    end

    assert [word | _] = Strings.words(String.duplicate("x", 100) <> " y")
    assert kept(word) == 102
  end

  test "several strings keep their places" do
    assert Strings.order("a", "bb", <<255>>, "ccc") == {"ccc", "a", 1, "bb"}
    assert Strings.order("", "", "", "") == {"", "", 0, ""}
  end

  test "a function that takes a string over gets its own" do
    part = binary_part(text(), 0, 5_500)
    assert Strings.keep(part) == part
    assert kept(Strings.keep(part)) == 5_500
  end

  test "only valid UTF-8 is a string" do
    long = String.duplicate("a", 100)

    for wrong <- [
          <<255>>,
          "a" <> <<0xC3>>,
          <<0xC0, 0x80>>,
          <<0xED, 0xA0, 0x80>>,
          long <> <<0x80>>
        ] do
      message = "argument 1 of Hemoplague.Test.Strings.size/1 must be a string of valid UTF-8"
      assert_raise ArgumentError, message, fn -> Strings.size(wrong) end
    end

    for wrong <- [:atom, nil, 1, ["a"], <<1::3>>],
        do: assert_raise(ArgumentError, fn -> Strings.size(wrong) end)

    assert_raise ArgumentError, ~r/argument 4 .* must be a string/, fn ->
      Strings.order("a", "b", "c", <<255>>)
    end

    assert Strings.size(<<0>>) == 1
  end

  test "a string that does not start at a byte arrives, too" do
    <<_::3, shifted::binary-size(300), _::bitstring>> = <<0::3, text()::binary, 0::5>>
    shifted = binary_part(shifted, 0, 11 * 27)
    assert Strings.same(shifted) == shifted
  end

  test "booleans" do
    assert Strings.yes(true) == true
    assert Strings.yes(false) == false
    for wrong <- [nil, 1, :yes], do: assert_raise(ArgumentError, fn -> Strings.yes(wrong) end)
    assert Strings.not_all([true, false]) == [false, true]
  end

  for {name, min, max} <- [
        {:i8s, -128, 127},
        {:i16s, -32_768, 32_767},
        {:i32s, -2_147_483_648, 2_147_483_647},
        {:i64s, -9_223_372_036_854_775_808, 9_223_372_036_854_775_807},
        {:u16s, 0, 65_535},
        {:u32s, 0, 4_294_967_295},
        {:u64s, 0, 18_446_744_073_709_551_615}
      ] do
    test "lists of #{name} keep their limits" do
      same = &apply(Strings, unquote(name), [&1])
      for list <- [[], [unquote(min), 0, 1, unquote(max)]], do: assert(same.(list) == list)
      assert same.(List.duplicate(1, 10_000)) == List.duplicate(1, 10_000)

      for wrong <- [unquote(min) - 1, unquote(max) + 1, 1.0, :a],
          do: assert_raise(ArgumentError, ~r/ at \[2\] must be /, fn -> same.([0, 1, wrong]) end)

      for wrong <- [[1 | 2], :a, "a"],
          do: assert_raise(ArgumentError, ~r/must be a list/, fn -> same.(wrong) end)
    end
  end

  test "lists of floats, also inside of others" do
    assert Strings.f64s([1.5, -0.0, 1.0e300]) == [1.5, -0.0, 1.0e300]
    assert Strings.f32s([1.5, -2.0]) == [1.5, -2.0]
    assert_raise ArgumentError, ~r/ at \[1\]/, fn -> Strings.f32s([1.0, 1.0e300]) end
    assert Strings.rows([[1.0], [], [2.0, 3.0]]) == [[1.0], [], [2.0, 3.0]]

    assert_raise ArgumentError, ~r/ at \[1\]\[2\] must be a float/, fn ->
      Strings.rows([[1.0], [2.0, 3.0, :a]])
    end
  end

  test "a result with infinity or NaN raises" do
    assert Strings.halves([1.0, 2.0], 2.0) == [0.5, 1.0]

    for x <- [0.0, 1.0],
        do: assert_raise(ArithmeticError, fn -> Strings.halves([1.0, x], 0.0) end)
  end

  test "many structs" do
    assert Strings.points(3) == for(i <- 0..2, do: %{x: i, y: 0.5})
  end
end
