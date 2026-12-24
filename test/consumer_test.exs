# Tests of one module run one after another, so each of these slow tests has its own.

defmodule Hemoplague.ConsumerRebuildTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000
  @building "Compiling Blood for Consumer"

  setup %{tmp_dir: tmp_dir}, do: %{app: Consumer.create!(tmp_dir)}

  test "builds once, then only after a change", %{app: app} do
    assert {output, 0} = Consumer.mix(app, ["compile"])
    assert output =~ @building
    refute output =~ "warning"
    assert [library] = Consumer.libraries(app)

    assert {"84", output, 0} = Consumer.run(app, "IO.puts Consumer.twice(42)")
    refute output =~ "Compiling"

    # A changed source, of the same size.
    Consumer.write!(
      app,
      "native/math.blood",
      "namespace math\n\npub fn add(a: i64, b: i64) -> i64 { a - b }\n"
    )

    assert {"-2", output, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)")
    assert output =~ @building
    assert [changed] = Consumer.libraries(app)
    assert changed != library

    # A new file in the source directory.
    Consumer.write!(app, "native/extra.blood", "namespace math\n\npub fn one() -> i64 { 1 }\n")
    assert {output, 0} = Consumer.mix(app, ["compile"])
    assert output =~ @building

    # A deleted library.
    assert [library] = Consumer.libraries(app)
    File.rm!(library)
    assert {"-2", output, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)")
    assert output =~ @building

    # Nothing but the build directory was written to.
    assert File.ls!(Path.join(app, "priv")) == ["keep.txt"]
    assert Enum.sort(File.ls!(app)) -- ["mix.lock"] == ~w(_build config lib mix.exs native priv)
    assert File.ls!(Path.join(app, "native")) |> Enum.sort() == ["extra.blood", "math.blood"]

    assert {_, 0} = Consumer.mix(app, ["clean"])
    refute File.exists?(Path.join(app, "_build/dev/lib/consumer"))
  end
end

defmodule Hemoplague.ConsumerCompilerTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000
  @building "Compiling Blood for Consumer"

  setup %{tmp_dir: tmp_dir}, do: %{app: Consumer.create!(tmp_dir)}

  test "rebuilds for another compiler, and keeps a build when it is unusable", %{app: app} do
    env = Consumer.fake_blood!(app, "blood 0.0.22 (one)")
    assert {output, 0} = Consumer.mix(app, ["compile"], env)
    assert output =~ @building

    Consumer.fake_blood!(app, "blood 0.0.22 (two)")
    assert {output, 0} = Consumer.mix(app, ["compile"], env)
    assert output =~ @building
    assert {output, 0} = Consumer.mix(app, ["compile"], env)
    refute output =~ @building

    Consumer.fake_blood!(app, "blood 9.9.9 (new)")
    assert {"42", output, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)", env)
    refute output =~ @building
  end
end

defmodule Hemoplague.ConsumerToolchainTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  setup %{tmp_dir: tmp_dir}, do: %{app: Consumer.create!(tmp_dir)}

  test "refuses an untested or missing compiler, unless configured", %{app: app} do
    env = Consumer.fake_blood!(app, "blood 9.9.9 (new)")
    assert {output, 1} = Consumer.mix(app, ["compile"], env)
    assert output =~ ~r"Blood 9.9.9 at \S+ has not been tested"

    assert {output, 1} = Consumer.mix(app, ["compile"], [{"HEMOPLAGUE_BLOOD", "/missing/blood"}])
    assert output =~ "the configured Blood compiler /missing/blood is not an executable file"
    assert output =~ "mix hemoplague.doctor"

    config = "import Config\nconfig :hemoplague, allow_untested_blood: true\n"
    Consumer.write!(app, "config/config.exs", config)
    assert {"42", _, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)", env)
  end
end

defmodule Hemoplague.ConsumerErrorTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  setup %{tmp_dir: tmp_dir}, do: %{app: Consumer.create!(tmp_dir)}

  test "an error in Blood code fails the build with its place, and a fix repairs it", %{app: app} do
    assert {_, 0} = Consumer.mix(app, ["compile"])

    Consumer.write!(
      app,
      "native/math.blood",
      "namespace math\n\npub fn add(a: i64, b: i64) -> i64 { a + c }\n"
    )

    assert {output, 1} = Consumer.mix(app, ["compile"])
    assert output =~ "native/math.blood:3"
    assert output =~ "unbound_name"

    Consumer.write!(
      app,
      "native/math.blood",
      "namespace math\n\npub fn add(a: i64, b: i64) -> i64 { a + b }\n"
    )

    assert {"42", _, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)")
  end
end

defmodule Hemoplague.ConsumerReleaseTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  setup %{tmp_dir: tmp_dir}, do: %{app: Consumer.create!(tmp_dir)}

  test "works in a release that was moved", %{app: app, tmp_dir: tmp_dir} do
    assert {output, 0} = Consumer.mix(app, ["release", "--quiet"], [{"MIX_ENV", "prod"}])
    refute output =~ "warning"
    moved = Path.join(tmp_dir, "moved")
    File.rename!(Path.join(app, "_build/prod/rel/consumer"), moved)
    File.rm_rf!(Path.join(app, "_build"))

    code =
      "IO.puts(Consumer.add(20, 22)); IO.puts(try do Consumer.add(9223372036854775807, 1) rescue e -> Exception.message(e) end)"

    assert {output, 0} =
             System.cmd(Path.join(moved, "bin/consumer"), ["eval", code], stderr_to_stdout: true)

    assert [
             "42",
             "Consumer.add/2 trapped: integer_overflow in native:math.add at native/math.blood:3"
           ] = String.split(output, "\n", trim: true)

    assert [_] = Path.wildcard(Path.join(moved, "lib/consumer-0.1.0/ebin/*.so"))
    assert Path.wildcard(Path.join(moved, "**/libblood.a")) == []
  end
end
