defmodule Hemoplague.TypesTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.{Bytes, Calc, Types}

  @integers for bits <- [8, 16, 32, 64],
                {sign, min, max} <- [
                  {"i", -Integer.pow(2, bits - 1), Integer.pow(2, bits - 1) - 1},
                  {"u", 0, Integer.pow(2, bits) - 1}
                ],
                do: {:"#{sign}#{bits}", min, max}

  for {type, min, max} <- @integers do
    test "#{type} holds its whole range and refuses everything else" do
      for value <- [unquote(min), 0, 1, unquote(max)] do
        assert apply(Types, unquote(type), [value]) === value
      end

      for value <- [unquote(min) - 1, unquote(max) + 1, Integer.pow(2, 200), -Integer.pow(2, 200)] do
        assert_raise ArgumentError, ~r/from #{unquote(min)} to #{unquote(max)}/, fn ->
          apply(Types, unquote(type), [value])
        end
      end

      for value <- [1.0, :one, nil, "1", [1], {1}, %{}, self()] do
        assert_raise ArgumentError, fn -> apply(Types, unquote(type), [value]) end
      end
    end
  end

  test "f64 keeps every bit" do
    for value <- [0.0, -0.0, 0.1, -1.5, 5.0e-324, 1.7976931348623157e308] do
      assert <<Types.f64(value)::float>> == <<value::float>>
    end
  end

  test "f32 rounds to the nearest value and refuses what is out of range" do
    <<largest::float-32>> = <<0x7F7FFFFF::32>>
    <<nearest::float-32>> = <<0.1::float-32>>
    assert Types.f32(1.5) === 1.5
    assert Types.f32(0.1) === nearest
    assert Types.f32(largest) === largest
    assert_raise ArgumentError, ~r/within the range of f32/, fn -> Types.f32(1.0e39) end
  end

  test "floats do not take integers" do
    assert_raise ArgumentError, ~r/argument 1 of .*f64\/1 must be a float/, fn -> Types.f64(1) end
    assert_raise ArgumentError, fn -> Types.f32(1) end
  end

  test "float results that Erlang cannot hold raise" do
    assert Calc.multiply(1.5, 2.0) === 3.0

    for {a, b} <- [{1.0, 0.0}, {-1.0, 0.0}, {0.0, 0.0}] do
      assert_raise ArithmeticError, ~r/divide_floats\/2 returned NaN or infinity/, fn ->
        Calc.divide_floats(a, b)
      end
    end
  end

  test "bool takes true and false only" do
    assert Types.negate(true) === false
    assert Types.negate(false) === true

    for value <- [nil, 0, 1, "true", :yes] do
      assert_raise ArgumentError, ~r/must be a boolean/, fn -> Types.negate(value) end
    end
  end

  test "every argument arrives in its place" do
    assert Types.mixed(-1, 2, -3, 4, -5, 6, -7, 8, 1.5, 2.5, true, "abc") ===
             -1 + 4 - 9 + 16 - 25 + 36 - 49 + 64 + 33 + 13.5 + 25.0
  end

  test "the message names the argument and the function" do
    error = assert_raise ArgumentError, fn -> Calc.add(1, :two) end

    assert error.message ==
             "argument 2 of Hemoplague.Test.Calc.add/2 must be an integer from " <>
               "-9223372036854775808 to 9223372036854775807 (i64)"
  end

  test "binaries of any size" do
    assert Bytes.length("") == 0
    assert Bytes.checksum("") == 0
    assert Bytes.checksum("ab") == ?a * 31 + ?b

    large = :binary.copy(<<0, 1, 255>>, 10_000_000)
    assert Bytes.length(large) == 30_000_000
    assert Bytes.equal?(large, :binary.copy(large))
    assert Bytes.equal?(large, large)
    refute Bytes.equal?(large, binary_part(large, 1, byte_size(large) - 1))
  end

  test "sub-binaries and unaligned binaries" do
    data = :crypto.strong_rand_bytes(1000)

    assert Bytes.checksum(binary_part(data, 7, 500)) ==
             Bytes.checksum(:binary.copy(binary_part(data, 7, 500)))

    <<_::3, unaligned::binary-size(100), _::bitstring>> = data
    assert Bytes.at(unaligned, 99) == :binary.at(unaligned, 99)
  end

  test "only whole binaries are binaries" do
    for value <- [<<1::3>>, ~c"list", [<<1>>], :atom, nil, 1] do
      assert_raise ArgumentError, ~r/must be a binary/, fn -> Bytes.length(value) end
    end
  end
end
