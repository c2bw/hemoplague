defmodule Hemoplague.BuildTest do
  use ExUnit.Case, async: true

  alias Hemoplague.{Builder, Native, Toolchain}

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  @build %Builder{
    module: Some.Module,
    sources: ["test/native/store.blood"],
    namespaces: ["store"],
    optimize: nil
  }

  test "generated C compiles without warnings", %{tmp_dir: tmp_dir} do
    {:ok, include} = Toolchain.erlang_include()

    for {module, namespaces} <- [
          {Hemoplague.Test.Types, ["types"]},
          {Hemoplague.Test.Terms, ["terms", "geo"]},
          {Hemoplague.Test.Store, ["store"]}
        ] do
      # The one that the build of this project has made.
      work = Path.join([Mix.Project.app_path(), "hemoplague", inspect(module)])
      assert File.read!(Path.join(work, "nif.c")) =~ "ERL_NIF_INIT(#{module}"
      assert File.read!(Path.join(work, "hemoplague_bindings/bindings.blood")) =~ hd(namespaces)

      for compiler <- ["gcc", "clang"],
          path = System.find_executable(compiler),
          define <- ["-DHP_WARN_SLOW", "-DHP_OTHER"] do
        args =
          ~w(-std=c11 -O2 -Wall -Wextra -Wpedantic -Wconversion -Wshadow -Werror -fPIC -c nif.c) ++
            [define, "-DHP_BUILD=\"x\"", "-o", Path.join(tmp_dir, "nif.o"), "-isystem", include] ++
            ["-I", Path.expand("priv/include")]

        assert {"", 0} = Toolchain.run(path, args, cd: work)
      end
    end
  end

  test "the same input gives the same library", %{tmp_dir: tmp_dir} do
    {:ok, toolchain} = Toolchain.find()

    [a, b] =
      ["a", "b"]
      |> Task.async_stream(
        fn name ->
          work = Path.join(tmp_dir, name)
          library = Builder.read_library!(@build, toolchain, work)
          natives = Native.all(library, :normal, __ENV__)
          File.read!(Builder.compile!(@build, library, natives, toolchain, work))
        end,
        timeout: 60_000
      )
      |> Enum.map(&elem(&1, 1))

    assert a == b
  end

  test "warnings of Blood do not hide its answers" do
    # Blood 0.0.22 left such a cache where the umask is 0002, and later versions warn about it.
    root = Path.join(System.tmp_dir!(), "hemoplague-cache-#{System.pid()}")
    cache = Path.join(root, "blood")
    File.mkdir_p!(cache)
    on_exit(fn -> File.rm_rf!(root) end)
    File.chmod!(root, 0o700)
    File.chmod!(cache, 0o775)

    assert {output, 0} =
             System.cmd("mix", ["hemoplague.doctor"],
               stderr_to_stdout: true,
               env: [{"MIX_ENV", "test"}, {"XDG_CACHE_HOME", root}]
             )

    assert output =~ "Ready to build"
  end

  test "mix hemoplague.doctor checks the machine" do
    {:ok, %{version: version}} = Toolchain.blood()

    assert {output, 0} =
             System.cmd("mix", ["hemoplague.doctor"],
               stderr_to_stdout: true,
               env: [{"MIX_ENV", "test"}]
             )

    for name <- ["Platform", "Blood: #{version}", "C compiler", "Erlang headers", "Test build"],
        do: assert(output =~ "[ok] #{name}")

    assert output =~ "Ready to build"

    assert {output, 1} =
             System.cmd("mix", ["hemoplague.doctor"],
               stderr_to_stdout: true,
               env: [{"MIX_ENV", "test"}, {"CC", "no-such-cc"}]
             )

    assert output =~ "[error] C compiler: the configured C compiler no-such-cc was not found"
  end
end
