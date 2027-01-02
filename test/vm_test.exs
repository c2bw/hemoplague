defmodule Hemoplague.VmTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Job
  alias Hemoplague.Test.{NotFound, Vm}

  describe "types of the VM" do
    test "pids" do
      other = spawn(fn -> :ok end)
      assert Vm.same_pid(self()) == self()
      assert Vm.same_pid(other) == other
      assert Vm.pids([self(), other, self()]) == %{self() => 2, other => 1}

      # A pid of another node.
      remote = :erlang.binary_to_term(<<131, 88, 119, 3, "a@b", 0::32, 1::32, 0::32>>)
      assert is_pid(remote)

      for bad <- [remote, :self, make_ref(), 1, nil, hd(Port.list())] do
        assert_raise ArgumentError, ~r/must be the pid of a process on this node/, fn ->
          Vm.same_pid(bad)
        end
      end
    end

    test "any term, also in a resource" do
      function = fn x -> x + 1 end
      resource = Vm.cell(:inner)

      for term <- [
            nil,
            [],
            {:a, 1.5, "x", ~c"y"},
            %{a: [1 | 2], b: <<1::3>>},
            2 ** 300,
            self(),
            make_ref(),
            function,
            &String.length/1,
            hd(Port.list()),
            resource,
            String.duplicate("long", 1000),
            ~D[2026-12-24]
          ] do
        assert Vm.same_term(term) === term
        cell = Vm.cell(term)
        :erlang.garbage_collect()
        assert Vm.cell_term(cell) === term
        assert Vm.cell_term(cell) === term
      end

      assert Vm.same_term(function).(1) == 2
      assert Vm.cell_term(Vm.same_term(resource)) == :inner
    end

    test "iodata" do
      for data <- ["", "abc", [], ["a", [?b, "c"] | "d"], [String.duplicate("x", 5000), 0]] do
        assert Vm.bytes(data) == IO.iodata_to_binary(data)
      end

      for bad <- [nil, [256], [:a], 1, <<1::3>>, ["a" | 1]] do
        assert_raise ArgumentError, ~r/must be iodata/, fn -> Vm.bytes(bad) end
      end
    end

    test "integers of any size" do
      edges =
        for bits <- [7, 8, 31, 32, 59, 60, 63, 64, 65, 127, 128, 2039, 2040, 2048, 9000],
            offset <- [-1, 0, 1],
            sign <- [1, -1],
            do: sign * (2 ** bits + offset)

      random =
        for _ <- 1..500, do: (:rand.uniform(2 ** :rand.uniform(700)) - 1) * Enum.random([1, -1])

      for x <- [0, 1, -1] ++ edges ++ random do
        assert Vm.same_integer(x) === x
        assert Vm.square(x) === x * x
      end

      for bad <- [1.0, "1", nil, self()] do
        assert_raise ArgumentError, ~r/must be an integer/, fn -> Vm.square(bad) end
      end
    end

    test "untagged enums" do
      for x <- [1, -1, 1.5, "text", [1, 2], []], do: assert(Vm.same_scalar(x) === x)

      for bad <- [nil, :whole, {:whole, 1}, 2 ** 64, [1.5]] do
        assert_raise ArgumentError, ~r/must be one of an integer.*, a float.*, a string/, fn ->
          Vm.same_scalar(bad)
        end
      end
    end
  end

  describe "raise: true" do
    test "raises exceptions as such and other errors as ErlangError" do
      assert Vm.find!("a") == 1
      assert_raise NotFound, "b was not found", fn -> Vm.find!("b") end
      assert Vm.find("b") == {:error, %NotFound{key: "b"}}
      assert Vm.check!("x") == :ok
      assert Vm.check("") == {:error, :empty}
      assert %ErlangError{original: :empty} = catch_error_struct(fn -> Vm.check!("") end)
    end
  end

  defp catch_error_struct(function) do
    function.()
  rescue
    error -> error
  end

  describe "messages" do
    test "arrive in order while and after the native runs" do
      assert Vm.count(self(), 3) == 3
      assert_received {:progress, 0}
      assert_received {:progress, 1}
      assert_received {:progress, 2}
      assert_received {:done, %{total: 3}}
    end

    test "to a dead process are refused" do
      {pid, monitor} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^monitor, _, _, _}
      assert Vm.count(pid, 3) == 0
    end

    test "with NaN trap" do
      assert Vm.ratio(self(), 1.0, 2.0)
      assert_received {:ratio, 0.5}
      assert_raise Hemoplague.TrapError, fn -> Vm.ratio(self(), 0.0, 0.0) end
      refute_received _
    end
  end

  describe "schedule: :thread" do
    test "answers with a message" do
      assert %Job{module: Vm, ref: ref} = Vm.total_in_thread(<<1, 2, 3>>)
      assert_receive {^ref, {:ok, 6}}

      data = :crypto.strong_rand_bytes(1_000_000)
      assert data |> Vm.total_in_thread() |> Job.await() == Vm.total(data)
    end

    test "passes on every way to fail" do
      assert "b" |> Vm.find_in_thread() |> Job.await() == {:error, %NotFound{key: "b"}}
      assert_raise NotFound, fn -> "b" |> Vm.find_in_thread!() |> Job.await() end
      assert_raise ArgumentError, fn -> :b |> Vm.find_in_thread() |> Job.await() end

      assert_raise Hemoplague.TrapError, fn ->
        self() |> Vm.ratio_in_thread(0.0, 0.0) |> Job.await()
      end
    end

    test "keeps its arguments, and waits for a resource without a scheduler" do
      cell = Vm.cell(String.duplicate("x", 100))
      job = Vm.cell_term_in_thread(cell)
      :erlang.garbage_collect()
      assert Job.await(job) == String.duplicate("x", 100)
    end

    test "sends messages" do
      job = Vm.count_in_thread(self(), 2)
      assert Job.await(job) == 2
      assert_received {:progress, 0}
      assert_received {:progress, 1}
      assert_received {:done, _}
    end

    test "can be cancelled" do
      job = Vm.wait(self())
      assert_receive {:progress, 0}
      assert Job.yield(job, 20) == nil
      assert Job.cancel(job) == :ok
      assert is_integer(Job.await(job))

      job = Vm.wait(self())
      assert {:timeout, _} = catch_exit(Job.await(job, 10))
      # `await` cancelled it.
      assert {:ok, _} = Job.yield(job)
      assert_raise ArgumentError, fn -> Vm.__hemoplague_cancel__(make_ref()) end
    end

    test "is cancelled when the caller ends" do
      test = self()
      spawn(fn -> Vm.wait(test) end)
      assert_receive {:done, _}, 2000
    end

    test "many at once" do
      jobs = for n <- 1..300, do: {n, Vm.total_in_thread(<<n::16>>)}
      for {n, job} <- jobs, do: assert(Job.await(job) == div(n, 256) + rem(n, 256))
    end
  end

  test "typespecs" do
    {:ok, specs} = Code.Typespec.fetch_specs(Vm)

    specs =
      for {{name, _}, [spec]} <- specs,
          into: %{},
          do: {name, name |> Code.Typespec.spec_to_quoted(spec) |> Macro.to_string()}

    assert specs[:find!] =~ ":: 0..18_446_744_073_709_551_615"
    assert specs[:wait] =~ "pid()) :: Hemoplague.Job.t()"
    assert specs[:square] == "square(integer()) :: integer()"
    assert specs[:bytes] == "bytes(iodata()) :: binary()"
  end

  test "cancelling a job of a module that is gone does nothing" do
    job = %Job{module: Hemoplague.Test.Gone, ref: make_ref()}
    assert Job.cancel(job) == :ok
    # Its reference belongs to the library before a reload.
    assert Job.cancel(%{job | module: Vm}) == :ok
  end

  test "a long call counts against the time of its process" do
    reductions = fn size ->
      data = :binary.copy(<<1>>, size)
      {_, before} = Process.info(self(), :reductions)
      Vm.total(data)
      {_, later} = Process.info(self(), :reductions)
      later - before
    end

    # A whole time slice has 4,000.
    assert reductions.(10) < 1_000
    assert reductions.(50_000_000) >= 3_900
  end

  test "the kinds of traps are those of the compiler" do
    {:ok, blood} = Hemoplague.Toolchain.blood()
    # The compiler only answers inside of a workspace.
    work = Path.join(Mix.Project.app_path(), "hemoplague/Hemoplague.Test.Vm")
    store = Path.join(System.tmp_dir!(), "hemoplague-test-traps-#{System.pid()}")
    on_exit(fn -> File.rm_rf!(store) end)
    options = [cd: work, env: [{"BLOOD_DB", store}]]
    {output, 0} = System.cmd(blood.path, ["show", "std.rt.TRAP_*"], options)

    found =
      for [_, name, code] <- Regex.scan(~r/const std\.rt\.TRAP_(\w+): u8 = (\d+);/, output),
          do: {String.to_integer(code), String.downcase(name)}

    assert length(found) > 10

    header = File.read!("priv/include/hemoplague.h")
    [_, kinds] = Regex.run(~r/kinds\[\] = \{(.*?)\};/s, header)
    kinds = ~r/"(\w+)"/ |> Regex.scan(kinds, capture: :all_but_first) |> List.flatten()
    for {code, name} <- found, do: assert(Enum.at(kinds, code) == name)
  end

  test "a variant that was too deep does not change later errors" do
    deep = Enum.reduce(1..100, {:leaf, 1}, fn _, tree -> {:node, [tree]} end)
    assert Vm.known({:leaf, 1}, ["a"])
    refute Vm.known(deep, ["a"])

    assert_raise ArgumentError, ~r/argument 2 of .* at \[0\] must be a string/, fn ->
      Vm.known(deep, [:x])
    end
  end

  test "a job can send a value with levels from a deep recursion" do
    tree = {:node, [{:leaf, 1}]}
    assert Job.await(Vm.send_from(self(), tree, 10_000)) == 5001
    assert_received ^tree
  end

  test "a message with too many levels says so" do
    assert Vm.send_tree(self(), 64)
    assert_received {:node, _}

    error = assert_raise Hemoplague.TrapError, fn -> Vm.send_tree(self(), 65) end
    assert Exception.message(error) =~ "has_nan_or_too_many_levels"
  end
end
