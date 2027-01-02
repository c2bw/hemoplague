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

    # For another system, without a compiler for it. The content does not matter here.
    other = Enum.find(["aarch64-linux-gnu", "x86_64-linux-gnu"], &(&1 != target))
    other_name = String.replace(name, target, other)
    File.cp!(Path.join([www, "v1", name]), Path.join([www, "v1", other_name]))
    assert {_, 0} = Consumer.mix(app, ["hemoplague.precompile", "--checksums", "../www/v1"])
    user = fresh.("cache3")
    for_other = [{"HEMOPLAGUE_TARGET", other} | user]
    assert {output, 0} = Consumer.mix(app, ["compile"], for_other)
    assert output =~ "/v1/#{other_name}"
    assert {output, 0} = Consumer.mix(app, ["compile"], for_other)
    refute output =~ "Downloading"
    # Another target needs another file.
    assert {output, 0} = Consumer.mix(app, ["compile"], user)
    assert output =~ "/v1/#{name}"

    # Through a proxy, which is the only one that knows the file.
    content = File.read!(Path.join([www, "v1", name]))
    proxy = serve!(fn _ -> reply(content) end)
    address = "http://me:secret@127.0.0.1:#{proxy}"
    user = [{"HTTP_PROXY", address}]
    assert {output, 0} = Consumer.mix(app, ["compile"], user ++ fresh.("cache4"))
    assert output =~ "Downloading"
    assert_received {:request, "GET http://127.0.0.1:" <> _ = request}
    assert request =~ ~r/proxy-authorization: Basic #{Base.encode64("me:secret")}/i

    code = ~s|IO.inspect(elem(Hemoplague.Precompiled.download("https://example.invalid/a"), 0))|
    user = [{"HTTPS_PROXY", address} | user]
    assert {":error", _, 0} = Consumer.run(app, code, user)
    assert_received {:request, "CONNECT example.invalid:443" <> _}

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

  # Answers each request with what `answer` gives for it, and sends the request to the test.
  defp serve!(answer, options \\ [ip: {127, 0, 0, 1}]) do
    test = self()
    {:ok, listener} = :gen_tcp.listen(0, options ++ [:binary, active: false])

    spawn_link(fn ->
      for _ <- Stream.cycle([:ok]) do
        {:ok, socket} = :gen_tcp.accept(listener)
        request = request(socket, "")
        send(test, {:request, request})
        :gen_tcp.send(socket, answer.(request))
        :gen_tcp.close(socket)
      end
    end)

    {:ok, port} = :inet.port(listener)
    port
  end

  defp request(socket, text) do
    if text =~ "\r\n\r\n" do
      text
    else
      {:ok, more} = :gen_tcp.recv(socket, 0)
      request(socket, text <> more)
    end
  end

  test "the settings for a proxy" do
    settings = &Precompiled.proxy(&1, fn name -> &2[name] end)
    https = "https://a.b/c"
    assert settings.(https, %{}) == {:ok, nil}
    assert settings.(https, %{"HTTP_PROXY" => "http://p:1"}) == {:ok, nil}
    assert settings.(https, %{"HTTPS_PROXY" => ""}) == {:ok, nil}

    for {value, address, auth} <- [
          {"p:3128", {"p", 3128}, nil},
          {"http://p", {"p", 80}, nil},
          {"HTTP://p:80/", {"p", 80}, nil},
          {"http://[::1]:81", {"::1", 81}, nil},
          {"http://u%40x:y:z@p:8080/", {"p", 8080}, {"u@x", "y:z"}},
          {"http://u:a#b/c@d€@p:8080", {"p", 8080}, {"u", "a#b/c@d€"}}
        ] do
      assert {:ok, %{address: ^address, auth: ^auth}} =
               settings.(https, %{"https_proxy" => value})
    end

    for value <- [
          "socks5://p:1",
          "https://u:secret@p:1",
          "http://",
          "http://p:abc",
          "http://p:70000",
          "http://p/x"
        ] do
      assert {:error, message} = settings.(https, %{"HTTPS_PROXY" => value})
      assert message =~ "HTTPS_PROXY is not the address of an HTTP proxy"
      refute message =~ "secret"
    end
  end

  test "NO_PROXY" do
    for {no_proxy, url, direct?} <- [
          {"*", "https://a.b/", true},
          {"x.y, a.b", "https://a.b/", true},
          {"x.y\n\ta.b", "https://a.b/", true},
          {".b", "https://a.b/", true},
          {"*.b", "https://a.b/", true},
          {"b", "https://a.b/", true},
          {"A.b", "https://a.B/", true},
          {"a.b:443", "https://a.b/", true},
          {"a.b:80", "https://a.b/", false},
          {"x.a.b", "https://a.b/", false},
          {".a.b.c", "https://a.b/", false},
          {"", "https://a.b/", false},
          {"::1", "https://[::1]/", true},
          {"[::1]", "https://[::1]/", true},
          {"[::1]:443", "https://[::1]/", true},
          {"[::1]:80", "https://[::1]/", false},
          {"fe80::ab:1234", "https://[fe80::ab:1234]/", true},
          {"fe80::/10", "https://[fe80::1]/", true},
          {"10.0.0.0/8", "https://10.1.2.3/", true},
          {"10.0.0.0/8", "https://11.1.2.3/", false},
          {"10.0.0.0/8", "https://a.b/", false},
          {"10.0.0.0/99", "https://10.0.0.0/", false},
          {"0.1", "https://10.0.0.1/", false}
        ] do
      env = %{"HTTPS_PROXY" => "http://p:1", "NO_PROXY" => no_proxy}
      {:ok, proxy} = Precompiled.proxy(url, &env[&1])
      assert {no_proxy, url, proxy == nil} == {no_proxy, url, direct?}
    end
  end

  # The variables belong to the whole VM, so each call is in one of its own.
  defp download(urls, env) do
    unset =
      for name <- ~w(http_proxy https_proxy no_proxy),
          n <- [name, String.upcase(name)],
          do: {n, nil}

    code = """
    Mix.start()
    for url <- #{inspect(urls)} do
      {time, result} = :timer.tc(fn -> Hemoplague.Precompiled.download(url) end, :second)
      IO.puts(inspect({time < 20, result}))
    end
    """

    {output, 0} =
      System.cmd("elixir", ["-pa", Mix.Project.compile_path(), "-e", code],
        env: Map.to_list(Map.merge(Map.new(unset), Map.new(env))),
        stderr_to_stdout: true
      )

    output
  end

  test "a proxy that hangs up or refuses is reported at once" do
    silent = serve!(fn _ -> "" end)
    full = serve!(fn _ -> "HTTP/1.1 407 No\r\ncontent-length: 0\r\n\r\n" end)

    for {port, message} <- [{silent, ":closed"}, {full, "a user name and a password"}] do
      output =
        download(["https://a.test/x?secret"], [{"HTTPS_PROXY", "u:hidden@127.0.0.1:#{port}"}])

      assert output =~
               "{true, {:error, \"https://a.test/x could not be downloaded through the proxy"

      assert output =~ "127.0.0.1:#{port}: "
      assert output =~ message
      refute output =~ "hidden"
    end
  end

  test "each address of a redirect has its own way" do
    target = serve!(fn _ -> reply("direct") end)
    proxy = serve!(fn "GET http://a.test/" <> _ -> redirect("http://127.0.0.1:#{target}/x") end)
    loop = serve!(fn _ -> redirect("/again") end)
    env = [{"HTTP_PROXY", "http://ü:€@127.0.0.1:#{proxy}"}, {"NO_PROXY", "127.0.0.0/8"}]
    output = download(["http://a.test/", "http://127.0.0.1:#{loop}/"], env)
    assert output =~ ~s({true, {:ok, "direct"}})
    assert output =~ "redirects too often"
    assert_received {:request, "GET http://a.test/" <> _ = request}
    assert request =~ Base.encode64("ü:€")
  end

  test "a proxy with an address of IPv6" do
    case :gen_tcp.listen(0, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}]) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        port = serve!(fn _ -> reply("six") end, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}])
        assert download(["http://a.test/"], [{"http_proxy", "http://[::1]:#{port}"}]) =~ ~s("six")

      # Some containers have none.
      {:error, _} ->
        :ok
    end
  end

  defp reply(body),
    do:
      "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: #{byte_size(body)}\r\n\r\n#{body}"

  defp redirect(to),
    do: "HTTP/1.1 302 Found\r\nconnection: close\r\nlocation: #{to}\r\ncontent-length: 0\r\n\r\n"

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
