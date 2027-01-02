defmodule Hemoplague.CompileErrorTest do
  use ExUnit.Case, async: true

  import Hemoplague.Test.CompileError

  @types "test/fixtures/bad/types.blood"

  describe "declarations" do
    test "are validated" do
      for {body, message} <- [
            {"native \"f\"", ~r/must be an atom/},
            {"native :\"f() evil\"", ~r/must be an atom such as/},
            {"native :add, function: :add", ~r/needs the name of its Blood function/},
            {"native :add, schedule: :dirty_io",
             ~r/must be :normal, :dirty_cpu, \{:dirty_cpu, above: size\} or :thread/},
            {"native :add, schedule: {:dirty_cpu, above: -1}", ~r/must be :normal/},
            {"native :add, schedule: {:dirty_cpu, over: 1}", ~r/must be :normal/},
            {"native :add, shedule: :normal",
             ~r/takes the options :function, :schedule, :max_steps and :raise/},
            {"native :add\nnative :add", ~r/native add\/2 is declared twice/},
            {"native :add, raise: :yes", ~r/:raise of native :add must be true or false/},
            {"def add(a, 0), do: a\nnative :add", ~r/defines add\/2 itself/},
            {"native :add\ndefoverridable add: 2\ndef add(a, b), do: super(a, b) + 1",
             ~r/defines add\/2 itself/},
            {"native :ad", ~r/no public function `bad.ad`. Did you mean "add"\?/},
            {"native :f, function: \"f(); evil\"", ~r/no public function/},
            {"native :hidden", ~r/no public function `bad.hidden`/},
            {"native :writes", ~r/cannot be bound: `bad.writes` changes its parameter `a`/},
            {"native :clock", ~r/cannot be bound: `bad.clock` needs `std.sys.Clock`/}
          ] do
        assert compile_error("source: #{inspect(@types)}", body).description =~ message
      end
    end

    test "are reported at their line" do
      error =
        compile_error("source: #{inspect(@types)}", "native :add\nnative :g")

      assert {error.file, error.line} == {"native.ex", 4}
    end
  end

  test "options are validated" do
    for {opts, message} <- [
          {"source: :math", ~r/:source must be a path such as/},
          {"sauce: \"x\"", ~r/takes the options/},
          {"source: \"test/fixtures/missing.blood\"", ~r/no .blood file was found/},
          {"source: \"/etc\"", ~r/inside the project/},
          {"source: \"../x.blood\"", ~r/inside the project/},
          {"source: #{inspect(@types)}, optimize: 9", ~r/:optimize must be/},
          {"source: #{inspect(@types)}, namespace: \"a b\"", ~r/:namespace must be/},
          {"source: #{inspect(@types)}, namespace: :bad", ~r/:namespace must be a string/},
          {"source: #{inspect(@types)}, namespace: \"good\"", ~r/must be one of .*: bad/},
          {"source: #{inspect(@types)}, schedule: :dirty_io", ~r/:schedule must be/},
          {"source: #{inspect(@types)}, discover: 1", ~r/:discover must be/},
          {"source: #{inspect(@types)}, discover: false", ~r/declares no native/},
          {"source: \"test/fixtures/two\"", ~r/several namespaces: one, two/},
          {"source: \"test/fixtures/bad/nameless.blood\"", ~r/needs a namespace/}
        ] do
      assert compile_error(opts, "").description =~ message
    end
  end

  test "a declaration that does not match its function is reported at the declaration" do
    for {native, correct} <- [
          {"native :add, [:i64, :i64], :i64", "native :add, [:i32, :i64], :i64"},
          {"native :add, [:i32], :i64", "native :add, [:i32, :i64], :i64"},
          {"native :wrong_result, [:i64], :i64", "native :wrong_result, [:i64], :i32"},
          {"native :failing, [:i64], :i64",
           "native :failing, [:i64], {:result, :i64, \"bad.Failure\"}"}
        ] do
      error = compile_error("source: #{inspect(@types)}", native)
      assert {error.file, error.line} == {"native.ex", 3}, error.description
      assert error.description =~ "does not match its Blood function"
      assert error.description =~ "Declare it as `#{correct}`, or leave the types out"
    end
  end
end

# Modules run at the same time, and each of these tests waits for the Blood compiler.
defmodule Hemoplague.CompileErrorSourceTest do
  use ExUnit.Case, async: true

  import Hemoplague.Test.CompileError

  test "a source without a function for Elixir says why" do
    error = compile_error("source: \"test/fixtures/bad/unsupported.blood\"", "")
    assert error.description =~ "unsupported has no public function that Elixir can call"

    for reason <- [
          "`unsupported.a` is generic",
          "`unsupported.b` takes or returns a function",
          "`unsupported.c` has an array of fixed size. Use a `Vec`",
          "`unsupported.d` returns the resource `unsupported.Handle` in a `Map`",
          "`unsupported.e` takes an `Option` inside an `Option`, as both would be nil",
          "`unsupported.f` uses the generic type `unsupported.Pair`",
          "`unsupported.g` has several error types in `fails`",
          "`unsupported.h` uses `unsupported.Twin`, whose variants are not distinct atoms",
          "`unsupported.i` takes a view inside another type. Use an owned type",
          "`unsupported.j` takes a view inside another type. Use an owned type",
          "`unsupported.k` changes its parameter `x`, which only works for resources"
        ] do
      assert error.description =~ reason
    end
  end

  test "a resource that threads cannot share is refused" do
    error = compile_error("source: \"test/fixtures/bad/unshared.blood\"", "")
    assert error.description =~ "contains something that threads cannot share"
  end

  test "a resource cannot keep a borrowed argument" do
    error = compile_error("source: \"test/fixtures/bad/kept_view.blood\"", "")
    assert error.description =~ "only borrowed, such as `[u8]`"
    assert error.description =~ "Portable"
  end

  @tag :tmp_dir
  test "functions with names that Elixir cannot define are listed with the way out", context do
    source = context.tmp_dir |> Path.join("capital.blood") |> Path.relative_to_cwd()

    File.write!(
      source,
      "namespace capital\npub fn Upper(x: i64) -> i64 { x }\npub fn module_info() -> i64 { 1 }\n"
    )

    error = compile_error("source: #{inspect(source)}", "")
    assert error.description =~ "`capital.Upper` has a name that starts with a capital letter"
    assert error.description =~ "native :upper, function: \"Upper\""
    assert error.description =~ "`capital.module_info` has a name that Elixir keeps for itself"
  end

  test "an error in Blood code is reported at its place in the source" do
    error =
      compile_error("source: \"test/fixtures/bad/syntax.blood\"", "native :add")

    # Editors only know the file of the module. The line there is that of the `native`.
    assert {error.file, error.line} == {"native.ex", 3}
    assert error.description =~ ~r/\Atest\/fixtures\/bad\/syntax\.blood:3: /
    assert error.description =~ "syntax_error"
  end
end

# Modules run at the same time, and each of these tests waits for the Blood compiler.
defmodule Hemoplague.CompileErrorStructsTest do
  use ExUnit.Case, async: true

  import Hemoplague.Test.CompileError

  test ":structs is validated" do
    for {structs, message} <- [
          {"[]", ~r/:structs must be a map/},
          {"%{\"terms.Nope\" => Hemoplague.Test.Person}", ~r/no public function uses a struct/},
          {"%{\"terms.Person\" => Enum}", ~r/Enum, given in :structs .* is not a struct/},
          {"%{\"terms.Person\" => No.Such}",
           ~r/No.Such, given in :structs .* could not be loaded/},
          {"%{\"terms.Person\" => Range}",
           ~r/%Range{} has the fields \[:first, :last, :step\], but terms.Person has \[:age, /}
        ] do
      opts = "source: \"test/native/terms\", namespace: \"terms\", structs: #{structs}"
      assert compile_error(opts, "native :person").description =~ message
    end
  end
end

# Modules run at the same time, and each of these tests waits for the Blood compiler.
defmodule Hemoplague.CompileErrorAccessTest do
  use ExUnit.Case, async: true

  import Hemoplague.Test.CompileError

  test "Blood code gets no access to I/O, raw memory or C" do
    for {file, native, message} <- [
          {"clock", "native :now", "std.sys.Clock"},
          {"unsafe", "native :peek", "cannot provide `std.Unsafe`"},
          {"libc", "native :stop", ~r"ffi"i}
        ] do
      error = compile_error("source: \"test/fixtures/bad/#{file}.blood\"", native)
      assert error.file == "native.ex"
      assert error.description =~ ~r/\Atest\/fixtures\/bad\/#{file}\.blood(:\d+)?: /
      assert error.description =~ message
    end
  end
end
