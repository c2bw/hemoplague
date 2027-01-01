defmodule Hemoplague.PrecompiledTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Precompiled
  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  test "only https needs certificates" do
    assert Precompiled.ssl("http://127.0.0.1/a") == {:ok, []}
    assert {:ok, [ssl: options]} = Precompiled.ssl("https://example.com/a")
    assert options[:verify] == :verify_peer
  end

  test "an author publishes and a user without compilers installs", %{tmp_dir: tmp_dir} do
    www = Path.join(tmp_dir, "www")
    File.mkdir_p!(www)
    {:ok, _} = Application.ensure_all_started(:inets)

    {:ok, server} =
      :inets.start(:httpd,
        port: 0,
        bind_address: {127, 0, 0, 1},
        server_name: ~c"localhost",
        server_root: String.to_charlist(tmp_dir),
        document_root: String.to_charlist(www)
      )

    port = :httpd.info(server)[:port]
    app = Consumer.create!(Path.join(tmp_dir, "app"))

    Consumer.write!(app, "lib/consumer.ex", """
    defmodule Consumer do
      use Hemoplague, source: "native", precompiled: "http://127.0.0.1:#{port}/v1"
    end
    """)

    # The author.
    assert {output, 0} = Consumer.mix(app, ["hemoplague.precompile", "--output", "../www/v1"])
    assert output =~ "Wrote ../www/v1/Consumer-"
    assert {_, 0} = Consumer.mix(app, ["hemoplague.precompile", "--checksums", "../www/v1"])
    checksums = File.read!(Path.join(app, "hemoplague.checksums.json"))
    assert %{"Consumer" => %{"files" => files}} = :json.decode(checksums)
    assert [name] = Map.keys(files)
    {:ok, target} = Precompiled.target()
    assert name =~ "Consumer-#{target}-"

    # A user, who has no compiler and an empty cache.
    fresh = fn cache ->
      File.rm_rf!(Path.join(app, "_build"))

      [
        {"HEMOPLAGUE_BLOOD", "/nonexistent"},
        {"CC", "/nonexistent"},
        {"HEMOPLAGUE_CACHE", Path.join(tmp_dir, cache)}
      ]
    end

    user = fresh.("cache")
    assert {"42", output, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)", user)
    assert output =~ "Downloading http://127.0.0.1:#{port}/v1/Consumer-"
    refute output =~ "Compiling Blood"
    assert {"42", output, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)", user)
    refute output =~ "Compiling"

    # A compiler that turns up later is no reason to rebuild.
    assert {"42", output, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)")
    refute output =~ "Compiling"

    # A file that is not the published one.
    artifact = Path.join([www, "v1", name])
    original = File.read!(artifact)
    File.write!(artifact, original <> "x")
    assert {output, 1} = Consumer.mix(app, ["compile"], fresh.("cache2"))
    assert output =~ "is not the file that the package was published with"
    assert output =~ "HEMOPLAGUE_BUILD=1"

    # No server, but the file is in the cache.
    File.rm!(artifact)
    assert {output, 1} = Consumer.mix(app, ["compile"], fresh.("cache2"))
    assert output =~ "answered with status 404"
    assert {"42", _, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)", fresh.("cache"))

    # A changed source needs a build, even if the old library is at hand.
    Consumer.write!(
      app,
      "native/math.blood",
      "namespace math\n\npub fn add(a: i64, b: i64) -> i64 { a - b }\n"
    )

    assert {"-2", output, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)")
    assert output =~ "Compiling Blood for Consumer"
    :inets.stop(:httpd, server)
  end

  test "targets" do
    for {architecture, target} <- [
          {"x86_64-pc-linux-gnu", "x86_64-linux-gnu"},
          {"aarch64-unknown-linux-gnu", "aarch64-linux-gnu"},
          {"x86_64-alpine-linux-musl", "x86_64-linux-musl"},
          {"aarch64-apple-darwin24.1.0", "aarch64-macos"},
          {"arm-apple-darwin20.3.0", "aarch64-macos"},
          {"arm-unknown-linux-gnueabihf", "arm-linux-gnu"},
          {"arm-buildroot-linux-musleabihf", "arm-linux-musl"}
        ],
        do: assert(Precompiled.target(architecture) == {:ok, target})

    assert {:error, _} = Precompiled.target("win32")
  end

  test "versions of the NIF interface" do
    assert Precompiled.compatible?({2, 17}, {2, 17})
    assert Precompiled.compatible?({2, 17}, {2, 18})
    refute Precompiled.compatible?({2, 18}, {2, 17})
    refute Precompiled.compatible?({2, 17}, {3, 0})
  end
end
