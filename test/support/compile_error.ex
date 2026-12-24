defmodule Hemoplague.Test.CompileError do
  @moduledoc false
  import ExUnit.Assertions

  def compile_error(opts, body) do
    # One name for the same source, as signatures are cached by module.
    [source | _] = if body =~ ~s("""), do: String.split(body, ~r/"""\n(?!.*""")/s), else: [""]
    name = "Hemoplague.Test.Bad#{:erlang.phash2({opts, source})}"

    assert_raise CompileError, fn ->
      Code.compile_string(
        "defmodule #{name} do\nuse Hemoplague, #{opts}\n#{body}\nend",
        "native.ex"
      )
    end
  end
end
