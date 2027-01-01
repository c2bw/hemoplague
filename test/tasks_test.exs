defmodule Hemoplague.TasksTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  test "generated modules work", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)
    assert {_, 0} = Consumer.mix(app, ["hemoplague.new", "MyApp.Fast"])
    assert {_, 0} = Consumer.mix(app, ["hemoplague.new", "Short", "--inline"])
    assert File.read!(Path.join(app, "native/fast.blood")) =~ "namespace fast"

    # The source of the consumer itself is the whole directory, which now has two namespaces.
    File.rm!(Path.join(app, "lib/consumer.ex"))

    assert {"{42, 42}", _, 0} =
             Consumer.run(app, "IO.write inspect({MyApp.Fast.add(20, 22), Short.add(20, 22)})")

    assert {output, 1} = Consumer.mix(app, ["hemoplague.new", "my_app"])
    assert output =~ "must be a name such as MyApp.Native"
  end

  test "a target needs a known name and a compiler", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)

    for {env, message} <- [
          {[{"HEMOPLAGUE_TARGET", "windows"}], "the target must be one of x86_64-linux-gnu"},
          {[{"HEMOPLAGUE_TARGET", "aarch64-linux-gnu"}, {"CC", nil}], "name a C compiler"}
        ] do
      assert {output, 1} = Consumer.mix(app, ["compile"], env)
      assert output =~ message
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

      # Another build of the same is there already, for the system that this runs on.
      assert {_, 0} = Consumer.mix(app, ["compile"])

      for {env, version} <- [{nil, "15.0"}, {"14.0", "14.0"}] do
        env = [{"MACOSX_DEPLOYMENT_TARGET", env}]
        assert {output, 0} = Consumer.mix(app, ["hemoplague.precompile", "--output", "out"], env)
        work = Path.join(app, "_build/dev/lib/consumer/hemoplague/Consumer")
        assert File.regular?(Path.join(work, "nif.so")), output

        for file <- ["nif.so", "libblood.a"] do
          {text, 0} = System.cmd("otool", ["-l", Path.join(work, file)])

          versions =
            ~r/\bminos (\S+)/ |> Regex.scan(text, capture: :all_but_first) |> List.flatten()

          assert {file, Enum.uniq(versions)} == {file, [version]}
        end
      end
    end
  end
end
