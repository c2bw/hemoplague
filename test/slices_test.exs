defmodule Hemoplague.SlicesTest do
  use ExUnit.Case, async: true

  alias Hemoplague.{Job, TrapError}
  alias Hemoplague.Test.Slices

  @size 10_000

  setup do
    %{data: for(i <- 1..@size, into: <<>>, do: <<rem(i * 7, 251)>>)}
  end

  # What a binary keeps alive: its own bytes, or those of the binary that it is a part of.
  defp kept(binary), do: :binary.referenced_byte_size(binary)

  defp assert_shared(slice, expected) do
    assert slice == expected
    assert kept(slice) == @size
  end

  test "a part of an argument is not copied, on any scheduler", %{data: data} do
    expected = binary_part(data, 10, 500)
    assert_shared(Slices.part(data, 10, 510), expected)
    assert_shared(Slices.part_dirty(data, 10, 510), expected)
    assert_shared(Job.await(Slices.part_in_thread(data, 10, 510)), expected)
  end

  test "a part can start and end where the argument does", %{data: data} do
    assert_shared(Slices.part(data, 0, @size), data)
    assert_shared(Slices.part(data, 0, 100), binary_part(data, 0, 100))
    assert_shared(Slices.part(data, 9_900, @size), binary_part(data, 9_900, 100))
  end

  test "up to 64 bytes are copied, and keep nothing else alive", %{data: data} do
    for size <- [0, 1, 64] do
      slice = Slices.part(data, 5, 5 + size)
      assert slice == binary_part(data, 5, size)
      # OTP 27 gives the size of such small binaries in bits.
      assert kept(slice) <= 8 * size
    end

    assert_shared(Slices.part(data, 5, 70), binary_part(data, 5, 65))
  end

  test "parts inside of other types are not copied", %{data: data} do
    {left, right} = {binary_part(data, 0, 5_000), binary_part(data, 5_000, 5_000)}

    assert %{left: a, right: b} = Slices.halves(data)
    assert {c, d} = Slices.split(data, 5_000)
    assert {:pair, %{key: e, value: f}} = Slices.token(data, 5_000)
    for slice <- [a, c, e], do: assert_shared(slice, left)
    for slice <- [b, d, f], do: assert_shared(slice, right)

    assert {:word, word} = Slices.token(data, 0)
    assert_shared(word, data)
    assert_shared(Slices.rest(data), binary_part(data, 1, @size - 1))
    assert {:ok, rest} = Slices.checked(data, 1)
    assert_shared(rest, binary_part(data, 1, @size - 1))
    assert Slices.checked(data, @size + 1) == {:error, :too_far}
  end

  test "each part belongs to the argument that it came from", %{data: data} do
    other = :binary.copy("x", 300)
    assert_shared(Slices.second(data, other, 7), binary_part(data, 7, @size - 7))
    assert_shared(Slices.second(other, data, 7), binary_part(data, 7, @size - 7))
  end

  test "an argument can be a part itself, also one that does not start at a byte", %{data: data} do
    part = binary_part(data, 100, 1_000)
    assert_shared(Slices.part(part, 10, 200), binary_part(data, 110, 190))

    <<_::3, shifted::binary-size(1_000), _::bitstring>> = data
    slice = Slices.part(shifted, 10, 200)
    assert slice == binary_part(shifted, 10, 190)
    assert Slices.part(slice, 1, 100) == binary_part(shifted, 11, 99)
  end

  test "what is not in an argument is copied", %{data: data} do
    assert Slices.copied(data) == data
    store = Slices.store(binary_part(data, 0, 1_000))
    assert kept(Slices.copied(binary_part(data, 0, 1_000))) == 1_000
    stored = Slices.stored(store, "")
    assert stored == binary_part(data, 0, 1_000)
    assert kept(stored) == 1_000
    assert_shared(Slices.stored(store, data), data)
  end

  test "a message has a copy, as it is built in an environment of its own", %{data: data} do
    expected = binary_part(data, 1, @size - 1)
    assert_shared(Slices.send(self(), data), expected)
    assert_received message
    assert message == expected
    assert kept(message) == @size - 1
  end

  test "a trap leaves nothing behind for the next call", %{data: data} do
    assert_raise TrapError, fn -> Slices.part(data, 0, @size + 1) end
    other = :binary.copy("y", @size)
    assert_shared(Slices.part(other, 0, 100), :binary.copy("y", 100))
  end

  test "parts stay valid when nobody has the argument any more" do
    slices =
      for i <- 1..200 do
        line = :binary.copy(<<rem(i, 9) + ?0>>, 1_000)
        {i, Slices.lines(:binary.copy(line <> "\n", 20))}
      end

    for _ <- 1..3, do: :erlang.garbage_collect()
    _ = for i <- 1..200, do: :binary.copy(<<i>>, 20_000)

    for {i, lines} <- slices do
      assert List.last(lines) == ""
      line = :binary.copy(<<rem(i, 9) + ?0>>, 1_000)
      assert Enum.take(lines, 20) == List.duplicate(line, 20)
    end
  end

  test "many processes at once get parts of their own arguments" do
    1..48
    |> Task.async_stream(
      fn i ->
        for n <- 1..200 do
          data = :binary.copy(<<i>>, 1_000 + n)
          slice = Slices.part(data, n, n + 900)
          assert slice == :binary.copy(<<i>>, 900)
          assert kept(slice) == 1_000 + n
        end
      end,
      max_concurrency: 16,
      timeout: 60_000
    )
    |> Stream.run()
  end
end
