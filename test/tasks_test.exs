defmodule Hemoplague.TasksTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  test "generated modules work", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)
    assert {_, 0} = Consumer.mix(app, ["hemoplague.new", "MyApp.Fast"])
    assert {_, 0} = Consumer.mix(app, ["hemoplague.new", "Short", "--inline"])
    # Keywords of Blood.
    assert {_, 0} = Consumer.mix(app, ["hemoplague.new", "MyApp.Match"])
    assert {_, 0} = Consumer.mix(app, ["hemoplague.new", "Loop", "--inline"])
    assert File.read!(Path.join(app, "native/fast.blood")) =~ "namespace fast"

    # The source of the consumer itself is the whole directory, which now has two namespaces.
    File.rm!(Path.join(app, "lib/consumer.ex"))

    code =
      "IO.write inspect(for m <- [MyApp.Fast, Short, MyApp.Match, Loop], do: m.add(20, 22) - 40)"

    assert {"[2, 2, 2, 2]", _, 0} = Consumer.run(app, code)

    assert {output, 1} = Consumer.mix(app, ["hemoplague.new", "my_app"])
    assert output =~ "must be a name such as MyApp.Native"
  end

  test "a target needs a known name and a compiler", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)
    {:ok, this} = Hemoplague.Precompiled.target()
    other = Enum.find(["aarch64-linux-gnu", "x86_64-linux-gnu"], &(&1 != this))

    for {env, message} <- [
          {[{"HEMOPLAGUE_TARGET", "windows"}], "the target must be one of x86_64-linux-gnu"},
          {[{"HEMOPLAGUE_TARGET", other}, {"CC", nil}], "name a C compiler"}
        ] do
      assert {output, 1} = Consumer.mix(app, ["compile"], env)
      assert output =~ message
    end
  end

  if :os.type() == {:unix, :linux} do
    test "the name of this system is a target without a C compiler named", %{tmp_dir: tmp_dir} do
      app = Consumer.create!(tmp_dir)
      {:ok, target} = Hemoplague.Precompiled.target()
      env = [{"HEMOPLAGUE_TARGET", target}, {"CC", nil}]
      assert {"42", _, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)", env)
    end
  end

  test "CC can have arguments, and a target decides the build", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)

    if System.find_executable("clang") do
      # This system by its name as a target.
      {:ok, target} = Hemoplague.Precompiled.target()

      env =
        if target =~ "linux-gnu", do: [{"HEMOPLAGUE_TARGET", target}], else: []

      env = [{"CC", "clang -DSOME_ARGUMENT=1"} | env]
      assert {"42", _, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)", env)
      # Without the setting, another build is needed.
      assert {"42", output, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)")
      assert output =~ "Compiling Blood"
    end
  end

  if :os.type() == {:unix, :darwin} do
    test "precompiled libraries are for one version of macOS", %{tmp_dir: tmp_dir} do
      app = Consumer.create!(tmp_dir)

      Consumer.write!(app, "lib/consumer.ex", """
      defmodule Consumer do
        use Hemoplague, source: "native", precompiled: "http://localhost/none"
      end
      """)

      # A build of the same source for another version is there already.
      assert {_, 0} = Consumer.mix(app, ["compile"], [{"MACOSX_DEPLOYMENT_TARGET", "14.0"}])

      assert {output, 0} = Consumer.mix(app, ["hemoplague.precompile", "--output", "out"])
      work = Path.join(app, "_build/dev/lib/consumer/hemoplague/Consumer")
      assert File.regular?(Path.join(work, "nif.so")), output

      for file <- ["nif.so", "libblood.a"] do
        {text, 0} = System.cmd("otool", ["-l", Path.join(work, file)])

        versions =
          ~r/\bminos (\S+)/ |> Regex.scan(text, capture: :all_but_first) |> List.flatten()

        assert {file, Enum.uniq(versions)} == {file, ["15.0"]}
      end
    end
  end
end
