# Modules run at the same time, and each of these tests waits for several builds.

defmodule Hemoplague.OddPathTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  test "directories can have names that are patterns", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(Path.join(tmp_dir, "a [b] {c,d}?"))
    Consumer.write!(app, "native/[x]/math.blood", "namespace math\npub fn one() -> i64 { 1 }\n")

    Consumer.write!(app, "lib/consumer.ex", """
    defmodule Consumer do
      use Hemoplague, source: "native/[x]"
    end
    """)

    assert {"1", _, 0} = Consumer.run(app, "IO.puts Consumer.one()")
    Consumer.write!(app, "native/[x]/math.blood", "namespace math\npub fn one() -> i64 { 2 }\n")
    assert {"2", _, 0} = Consumer.run(app, "IO.puts Consumer.one()")
    # The library of the first build is gone.
    names = File.ls!(Path.join(app, "_build/dev/lib/consumer/ebin"))
    assert [_] = Enum.filter(names, &(Path.extname(&1) == ".so"))
  end
end

defmodule Hemoplague.DamagedTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  test "damaged files of earlier builds do not matter", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)
    # Outside of this checkout, where Blood would refuse a store.
    cache = Path.join(System.tmp_dir!(), "hemoplague-damaged-#{System.pid()}")
    on_exit(fn -> File.rm_rf!(cache) end)
    env = [{"HEMOPLAGUE_CACHE", cache}]
    assert {_, 0} = Consumer.mix(app, ["compile"], env)
    library = Path.join(app, "_build/dev/lib/consumer/hemoplague/Consumer.library")
    source = File.read!(Path.join(app, "native/math.blood"))

    for {name, i} <- Enum.with_index(["one", "two"]) do
      # Blood 0.0.23 and 0.0.25 have no store that is kept.
      for file <- Path.wildcard(Path.join(cache, "stores/*/**/HEAD")), do: File.write!(file, "")
      File.write!(library, binary_part(File.read!(library), 0, 20))
      Consumer.write!(app, "native/math.blood", source <> "pub fn #{name}() -> i64 { #{i} }\n")
      assert {output, 0} = Consumer.mix(app, ["compile"], env)
      refute output =~ "store"
    end

    # An error in the code is still one.
    Consumer.write!(app, "native/math.blood", String.replace(source, "a + b", "store + b"))
    assert {output, 1} = Consumer.mix(app, ["compile"], env)
    assert output =~ "native/math.blood:3"
  end

  test "the doctor and an empty setting leave no store behind", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)
    cache = Path.join(System.tmp_dir!(), "hemoplague-doctor-cache-#{System.pid()}")
    on_exit(fn -> File.rm_rf!(cache) end)
    assert {_, 0} = Consumer.mix(app, ["hemoplague.doctor"], [{"HEMOPLAGUE_CACHE", cache}])
    assert Path.wildcard(Path.join(cache, "stores/*")) == []
    code = "IO.puts(Hemoplague.Precompiled.cache() != \"\")"
    assert {"true", _, 0} = Consumer.run(app, code, [{"HEMOPLAGUE_CACHE", ""}])
  end
end
