defmodule Hemoplague.TwoBuildsTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  # Mix 1.17 lets two builds of a project run at once, for example from an editor and a shell.
  # Later versions do so only if told to.
  test "two builds of a project at once do not disturb each other", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)
    # Mix itself does not stand two builds there.
    mix_exs = File.read!(Path.join(app, "mix.exs"))
    without = String.replace(mix_exs, "deps:", "consolidate_protocols: false, deps:")
    Consumer.write!(app, "mix.exs", without)
    assert {_, 0} = Consumer.mix(app, ["deps.compile"])

    builds =
      for i <- 0..2 do
        Task.async(fn ->
          Process.sleep(i * 300)
          Consumer.mix(app, ["compile"], [{"MIX_OS_CONCURRENCY_LOCK", "0"}])
        end)
      end

    for {output, status} <- Task.await_many(builds, 170_000), do: assert(status == 0, output)
    directory = Path.join(app, "_build/dev/lib/consumer/hemoplague")

    assert {"3", _, 0} = Consumer.run(app, "IO.puts(Consumer.add(1, 2))")

    # The last one is kept, to look at, and nothing else.
    assert Enum.sort(File.ls!(directory)) == ["Consumer", "Consumer.library"]
    assert File.regular?(Path.join(directory, "Consumer/nif.c"))
  end

  test "a build moves the last one away before it deletes it", %{tmp_dir: tmp_dir} do
    # Deleting it in its place takes time, in which another build can put its files there and lose
    # some of them. If no file can be deleted, only a move makes room.
    [work, new] = for name <- ["Work", "New"], do: Path.join(tmp_dir, name)
    inside = Path.join(work, "inside")
    for directory <- [inside, new], do: File.mkdir_p!(directory)
    File.write!(Path.join(inside, "old"), "")
    File.write!(Path.join(new, "new"), "")
    File.chmod!(inside, 0o500)

    on_exit(fn ->
      for path <- Path.wildcard(Path.join(tmp_dir, "*/inside")), do: File.chmod!(path, 0o700)
    end)

    Hemoplague.Toolchain.replace(new, work)
    assert File.ls!(work) == ["new"]
  end

  test "builds that were killed leave nothing behind for long", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(Path.join(tmp_dir, "app"))
    # Blood refuses a store inside a checkout.
    cache = Path.join(System.tmp_dir!(), "hemoplague-test-#{System.pid()}")
    on_exit(fn -> File.rm_rf!(cache) end)
    env = [{"HEMOPLAGUE_CACHE", cache}, {"TMPDIR", nil}]
    # Elixir stops all other modules when one fails.
    Consumer.write!(
      app,
      "lib/bad.ex",
      "defmodule Bad do\n  Process.sleep(800)\n  raise \"bad\"\nend"
    )

    assert {_, 0} = Consumer.mix(app, ["deps.compile"])

    for _ <- 1..3 do
      assert {output, 1} = Consumer.mix(app, ["compile"], env)
      assert output =~ "** (RuntimeError) bad"
      # Nothing of this module is there for the next one.
      refute File.exists?(Path.join(app, "_build/dev/lib/consumer/ebin/Elixir.Consumer.beam"))
    end

    assert length(unfinished(cache)) <= 1

    File.rm!(Path.join(app, "lib/bad.ex"))
    # The library itself may have been ready in time.
    source = File.read!(Path.join(app, "native/math.blood"))
    Consumer.write!(app, "native/math.blood", source <> "pub fn two() -> i64 { 2 }\n")
    directory = Path.join(app, "_build/dev/lib/consumer/hemoplague")
    # By a process of another container, which may still run, and one that cannot.
    for name <- ["Consumer~00000000-1", "Gone~00000000-2"],
        do: File.mkdir_p!(Path.join(directory, name))

    File.touch!(Path.join(directory, "Gone~00000000-2"), System.os_time(:second) - 7200)
    assert {_, 0} = Consumer.mix(app, ["compile"], env)
    assert unfinished(cache) == []

    assert Enum.sort(File.ls!(directory)) ==
             ["Consumer", "Consumer.library", "Consumer~00000000-1"]

    # Those of older versions are too large to keep.
    {:ok, %{version: version}} = Hemoplague.Toolchain.blood()
    if Version.match?(version, ">= 0.0.26"), do: assert_kept(app, cache, env)
  end

  defp assert_kept(app, cache, env) do
    assert [store] = stores(cache)

    # The next build starts from there. One that nobody used for long goes away.
    File.write!(Path.join([cache, "stores", store, "marker"]), "")
    old = Path.join([cache, "stores", String.duplicate("0", 32)])
    File.mkdir!(old)
    File.touch!(old, System.os_time(:second) - 40 * 86_400)
    source = File.read!(Path.join(app, "native/math.blood"))
    Consumer.write!(app, "native/math.blood", source <> "pub fn one() -> i64 { 1 }\n")
    assert {_, 0} = Consumer.mix(app, ["compile"], env)
    assert stores(cache) == [store]
    assert File.exists?(Path.join([cache, "stores", store, "marker"]))
  end

  defp stores(cache) do
    case File.ls(Path.join(cache, "stores")) do
      {:ok, names} -> names
      {:error, :enoent} -> []
    end
  end

  defp unfinished(cache), do: Enum.filter(stores(cache), &(&1 =~ "~"))

  test "a cache that Blood would refuse does not matter", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(Path.join(tmp_dir, "app"))
    assert {_, 0} = Consumer.mix(app, ["deps.compile"])

    builds =
      for {cache, i} <- Enum.with_index([Path.join(tmp_dir, "in_checkout"), "/proc/nowhere"]) do
        Task.async(fn ->
          env = [{"HEMOPLAGUE_CACHE", cache}, {"MIX_BUILD_PATH", Path.join(tmp_dir, "build#{i}")}]
          Consumer.mix(app, ["compile"], env)
        end)
      end

    for {output, status} <- Task.await_many(builds, 170_000), do: assert(status == 0, output)
  end

  test "the last build stays to look at after a change that was undone", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)
    source = File.read!(Path.join(app, "native/math.blood"))
    assert {_, 0} = Consumer.mix(app, ["compile"])
    Consumer.write!(app, "native/math.blood", String.replace(source, "add", "plus"))
    assert {_, 1} = Consumer.mix(app, ["compile"])
    Consumer.write!(app, "native/math.blood", source)
    assert {_, 0} = Consumer.mix(app, ["compile"])
    work = Path.join(app, "_build/dev/lib/consumer/hemoplague/Consumer")
    for file <- ["nif.c", "nif.so"], do: assert(File.regular?(Path.join(work, file)))
  end
end
