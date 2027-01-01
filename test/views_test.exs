defmodule Hemoplague.ViewsTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Job
  alias Hemoplague.Test.Views

  # Each kind of binary that the VM has: on the heap, shared, a part of another, and a part that
  # does not start at a byte, which the VM copies for the call.
  defp kinds do
    large = :binary.copy(<<1, 2, 3, 250>>, 5_000)
    <<_, part::binary-size(500), _::binary>> = large
    <<_::3, shifted::binary-size(300), _::bitstring>> = large
    [large, part, shifted, "", "on the heap", <<0>>, large]
  end

  defp total(parts),
    do: parts |> Enum.map(&(&1 |> :binary.bin_to_list() |> Enum.sum())) |> Enum.sum()

  test "every kind of binary arrives as it is" do
    parts = kinds()
    assert Views.sizes(parts) == Enum.map(parts, &byte_size/1)
    assert Views.same(parts) == parts
    assert for(i <- 0..(length(parts) - 1), do: Views.at(parts, i)) == parts
    assert Views.total(parts) == total(parts)
    assert Views.total_dirty(parts) == total(parts)
  end

  test "lists can be empty or long" do
    assert Views.same([]) == []
    assert Views.total([]) == 0
    assert Views.same(["", "", ""]) == ["", "", ""]
    assert Views.total(List.duplicate(<<1, 2>>, 100_000)) == 300_000
  end

  test "several lists, a binary, a resource and other types go together" do
    assert Views.zip(["a", "b"], ["c", "d"], "-") == ["a-c", "b-d"]
    assert Views.tagged(["a"], {:any, 1}) == {{:any, 1}, 1}

    buffer = Views.buffer()
    assert Views.append(buffer, ["ab", "", "c"]) == 3
    assert Views.append(buffer, ["d"]) == 4
    assert Views.starts_with(buffer, ["a", "bcd"])
    refute Views.starts_with(buffer, ["abcd", "e"])
  end

  test "a job keeps the binaries until it is done" do
    jobs = for i <- 1..20, do: Views.total_in_thread([:binary.copy(<<i>>, 10_000), <<i>>])
    :erlang.garbage_collect()
    assert Enum.map(jobs, &Job.await/1) == for(i <- 1..20, do: i * 10_001)
  end

  test "anything but a list of binaries is refused" do
    total = "argument 1 of Hemoplague.Test.Views.total/1"

    for wrong <- ["binary", :atom, nil, ["a" | "b"]] do
      message = total <> " must be a list, each element a binary"
      assert_raise ArgumentError, message, fn -> Views.total(wrong) end
    end

    for {wrong, at} <- [{[1], 0}, {["a", nil], 1}, {[["a"]], 0}, {[<<1::3>>], 0}] do
      message = total <> " at [#{at}] must be a binary"
      assert_raise ArgumentError, message, fn -> Views.total(wrong) end
    end
  end

  test "an index beyond the list or a binary traps" do
    assert_raise Hemoplague.TrapError, ~r/bounds/, fn -> Views.at(["a"], 1) end
  end

  test "many processes at once see their own binaries" do
    1..48
    |> Task.async_stream(
      fn i ->
        for n <- 1..100 do
          parts = for size <- 1..i, do: :binary.copy(<<i>>, size * n)
          assert Views.total(parts) == i * n * div(i * (i + 1), 2)
        end
      end,
      max_concurrency: 16,
      timeout: 60_000
    )
    |> Stream.run()
  end

  test "no binary is copied" do
    # A copy of these 2 GB would take seconds.
    parts = List.duplicate(:binary.copy(<<1>>, 64_000_000), 32)
    {time, 32} = :timer.tc(fn -> Views.count(parts) end)
    assert time < 500_000
  end
end
