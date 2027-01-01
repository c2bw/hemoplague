defmodule Hemoplague.CpuTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Test.Consumer

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  test "the processor decides the build", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)
    generic = [{"BLOOD_CPU", "generic"}]
    assert {_, 0} = Consumer.mix(app, ["compile"], [{"BLOOD_CPU", nil}])
    default = Consumer.libraries(app)

    assert {"42", output, 0} = Consumer.run(app, "IO.puts Consumer.add(20, 22)", generic)
    assert output =~ "Compiling Blood"
    assert [library] = Consumer.libraries(app)
    assert [library] != default

    # The configuration does the same, and comes first.
    Consumer.write!(app, "config/config.exs", """
    import Config
    config :hemoplague, cpu: "generic"
    """)

    assert {_, 0} = Consumer.mix(app, ["compile"], [{"BLOOD_CPU", "native"}])
    assert Consumer.libraries(app) == [library]
  end

  @tag :linux
  test "precompiled libraries run on any processor, unless one is chosen", %{tmp_dir: tmp_dir} do
    app = Consumer.create!(tmp_dir)

    Consumer.write!(app, "lib/consumer.ex", """
    defmodule Consumer do
      use Hemoplague, source: "native", precompiled: "http://localhost/none"
    end
    """)

    precompile = fn directory, env ->
      assert {_, 0} = Consumer.mix(app, ["hemoplague.precompile", "--output", directory], env)
      assert [file] = Path.wildcard(Path.join([app, directory, "*.nif"]))
      :erlang.binary_to_term(File.read!(file)).so
    end

    # An ordinary build first, which must not be taken for the portable one.
    unset = [{"BLOOD_CPU", nil}]
    assert {_, 0} = Consumer.mix(app, ["compile"], [{"HEMOPLAGUE_BUILD", "1"} | unset])
    [ordinary] = Consumer.libraries(app)
    ordinary = File.read!(ordinary)

    portable = precompile.("portable", unset)
    assert portable == precompile.("generic", [{"BLOOD_CPU", "generic"}])
    assert portable != ordinary

    if to_string(:erlang.system_info(:system_architecture)) =~ "x86_64" do
      chosen = precompile.("chosen", [{"BLOOD_CPU", "x86-64-v3"}])
      assert avx?(tmp_dir, chosen)
      refute avx?(tmp_dir, portable)
    end
  end

  defp avx?(directory, so) do
    path = Path.join(directory, "disassemble.so")
    File.write!(path, so)
    assert {output, 0} = System.cmd("objdump", ["-d", path])
    output =~ "%ymm"
  end
end
