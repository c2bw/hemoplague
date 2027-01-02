defmodule Hemoplague.LimitsTest do
  use ExUnit.Case, async: true

  import Hemoplague.Test.CompileError
  alias Hemoplague.{Job, TrapError}
  alias Hemoplague.Test.Limits

  describe "max_steps" do
    defp exceeded(call) do
      error = assert_raise TrapError, call
      assert error.kind == :step_budget_exceeded
      assert Exception.message(error) =~ "test/native/limits.blood"
    end

    test "stops endless work on every scheduler" do
      endless = 1_000_000_000_000
      for call <- [&Limits.spin/1, &Limits.spin_dirty/1], do: exceeded(fn -> call.(endless) end)
      exceeded(fn -> Job.await(Limits.spin_in_thread(endless)) end)
      exceeded(fn -> Limits.nothing(endless) end)
      # The next call has all of its steps again.
      for _ <- 1..3, do: assert(Limits.spin(2_000) == Limits.spin_freely(2_000))
    end

    test "stops a recursion before it exhausts the stack" do
      assert is_integer(Limits.deep(100))
      exceeded(fn -> Limits.deep(100_000_000) end)
    end

    test "works for every kind of argument and result" do
      assert Limits.cut("abc", "name", 1) == {"name", "bc"}
      exceeded(fn -> Limits.cut("abc", "name", 1_000_000) end)
      assert Limits.beside("a", "text") == {<<1>>, "text"}
      assert {:ok, _} = Limits.checked(1)
      assert Limits.checked(11) == {:error, %{n: 11}}
      assert is_integer(Limits.checked!(1))
      assert_raise ErlangError, fn -> Limits.checked!(11) end
      assert Limits.nothing(1) == :ok

      tally = Limits.tally()
      assert Limits.add(tally, 2) == 2
      assert Limits.value(tally) == 2
      assert Limits.finish(tally, [1]) == 3
      assert is_integer(Limits.report(self(), 5))
      assert_received 5
    end

    test "must be a positive integer" do
      for wrong <- [0, -1, 1.0, :infinity, nil, Integer.pow(2, 63)] do
        error =
          compile_error("source: \"test/native/limits.blood\"", """
          native :spin, max_steps: #{inspect(wrong)}
          """)

        assert error.description =~ ":max_steps of native :spin must be an integer from 1"
      end
    end
  end

  describe "schedule: {:dirty_cpu, above: size}" do
    # Whether a call runs on a dirty scheduler. Traces show all of those as number 0.
    defp dirty?(call) do
      parent = self()

      pid =
        spawn_link(fn ->
          receive do: (:go -> call.())
          send(parent, {:done, self()})
          receive do: (:stop -> :ok)
        end)

      :erlang.trace(pid, true, [:running, :scheduler_id])
      send(pid, :go)
      assert_receive {:done, ^pid}, 30_000
      :erlang.trace(pid, false, [:running, :scheduler_id])
      send(pid, :stop)
      0 in schedulers(pid)
    end

    defp schedulers(pid) do
      receive do
        {:trace, ^pid, :in, _, scheduler} -> [scheduler | schedulers(pid)]
        {:trace, ^pid, :out, _, _} -> schedulers(pid)
      after
        100 -> []
      end
    end

    test "moves only large calls to a dirty scheduler" do
      over = fn size -> fn -> Limits.spin_over(:binary.copy("x", size), 10) end end
      refute dirty?(over.(0))
      refute dirty?(over.(1_000))
      assert dirty?(over.(1_001))
      # What the other kinds do, as a check of the check.
      refute dirty?(fn -> Limits.spin(10) end)
      assert dirty?(fn -> Limits.spin_dirty(10) end)
    end

    test "adds up binaries, lists, what is in a list, and maps" do
      sizes = fn parts, names -> fn -> Limits.sizes(parts, names) end end
      names = Map.new(1..600, &{"#{&1}", &1})
      refute dirty?(sizes.(List.duplicate("", 400), names))
      assert dirty?(sizes.(List.duplicate("", 401), names))
      refute dirty?(sizes.([:binary.copy("a", 999)], %{}))
      assert dirty?(sizes.([:binary.copy("a", 1_000)], %{}))
    end

    test "gives the same results below and above" do
      for size <- [0, 999, 1_000, 1_001, 100_000] do
        data = :binary.copy("x", size)
        assert Limits.spin_over(data, 10) == rem(Limits.spin(10) + size, Integer.pow(2, 64))
      end

      assert Limits.sizes(List.duplicate("a", 5_000), %{"a" => 1}) == 5_001
      assert Limits.sizes([:binary.copy("a", 5_000)], %{}) == 1
      assert Limits.sizes([], %{}) == 0
      assert_raise ArgumentError, fn -> Limits.sizes(["a" | "b"], %{}) end
      assert_raise ArgumentError, fn -> Limits.sizes(List.duplicate(1, 5_000), %{}) end
    end
  end
end
