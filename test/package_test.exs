defmodule Hemoplague.PackageTest do
  use ExUnit.Case, async: true

  import Hemoplague.Test.CompileError
  import ExUnit.CaptureIO

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    root = Path.relative_to_cwd(tmp_dir)
    System.put_env("BLOOD_PKG_CACHE", Path.expand("tmp/blood-packages"))
    %{root: root}
  end

  defp write!(root, files) do
    for {path, text} <- files do
      path = Path.join(root, path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end
  end

  defp git!(directory, args) do
    identity = ["-c", "user.name=test", "-c", "user.email=test@localhost"]

    assert {output, 0} =
             System.cmd("git", identity ++ args, cd: directory, stderr_to_stdout: true)

    String.trim(output)
  end

  defp compile(name, opts) do
    capture_io(fn ->
      Code.compile_string("defmodule #{name} do\n  use Hemoplague, #{opts}\nend", "package.ex")
    end)

    Module.concat([name])
  end

  test "a source can be a package with dependencies", %{root: root} do
    write!(root, %{
      "dep/package.blood" => "Package { name: \"shout\" }\n",
      "dep/shout.blood" =>
        "namespace shout\npub struct Loud { text: str }\n" <>
          "pub fn loud(s: str) -> Loud { Loud { text: \"${s}!\" } }\n"
    })

    dep = Path.join(root, "dep")
    git!(dep, ["init", "-q"])
    git!(dep, ["add", "."])
    git!(dep, ["commit", "-q", "-m", "x"])
    commit = git!(dep, ["rev-parse", "HEAD"])

    write!(root, %{
      "native/package.blood" => """
      Package {
          name: "my-app.greet"
          deps: [Dep { name: "shout", source: .Git { url: "file://#{Path.expand(dep)}", rev: "#{commit}" } }]
      }
      """,
      "native/greet.blood" =>
        "namespace greet\npub fn hello(s: str) -> shout.Loud { shout.loud(s) }\n",
      # Not part of a build.
      "native/greet_tests.blood" => "namespace other\ntest \"x\" { assert false }\n"
    })

    source = "source: #{inspect(Path.join(root, "native"))}"

    error = compile_error(source, "")
    assert error.description =~ "external dependency needs blood pkg lock"
    assert error.description =~ "Run `blood pkg lock` in #{root}/native"

    {:ok, blood} = Hemoplague.Toolchain.blood()

    assert {_, 0} =
             Hemoplague.Toolchain.run_blood(blood.path, ["pkg", "lock"],
               cd: Path.join(root, "native")
             )

    module = compile("Hemoplague.Test.Packaged", source)
    assert module.hello("abc") == %{text: "abc!"}
    refute module.__mix_recompile__?()

    # The lock is an input like the sources.
    File.write!(Path.join(root, "native/package.lock"), "\n", [:append])
    assert module.__mix_recompile__?()
  end

  test "a package can use the types of the VM", %{root: root} do
    code = "namespace p\npub fn same(pid: beam.Pid) -> beam.Pid { pid }\n"
    write!(root, %{"p/package.blood" => "Package { name: \"p\" }\n", "p/p.blood" => code})
    source = "source: #{inspect(Path.join(root, "p"))}"
    assert compile("Hemoplague.Test.PackagedVm", source).same(self()) == self()
  end

  test "the manifest of the source cannot grant itself access", %{root: root} do
    code = """
    namespace c
    extern service P { fn pid() -> i32 = "getpid"; }
    pub fn pid() -> i32 { provide { P } { P.pid() } }
    """

    for {field, message} <- [
          {"caps: [.Clock]", "requires capability .Clock, not granted"},
          {"ffi: .Some { value: Ffi { symbols: [\"getpid\"] } }", ~r"ffi"i}
        ] do
      write!(root, %{
        "c/package.blood" => "Package {\n    name: \"c\"\n    #{field}\n}\n",
        "c/c.blood" => code
      })

      error = compile_error("source: #{inspect(Path.join(root, "c"))}", "")
      assert error.description =~ message
    end
  end

  test "manifests in the wrong place are refused", %{root: root} do
    write!(root, %{
      "a/x/package.blood" => "Package { name: \"x\" }\n",
      "a/x/x.blood" => "namespace x\npub fn f() -> u8 { 1 }\n",
      "b/package.blood" => "Package { }\n",
      "b/x.blood" => "namespace x\npub fn f() -> u8 { 1 }\n"
    })

    assert compile_error("source: #{inspect(Path.join(root, "a"))}", "").description =~
             "in its top directory"

    assert compile_error("source: #{inspect(Path.join(root, "b"))}", "").description =~
             "no line with the name of the package"
  end
end
