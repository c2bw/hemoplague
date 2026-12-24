defmodule Hemoplague.InlineTest do
  use ExUnit.Case, async: true

  import Hemoplague.Test.CompileError
  alias Hemoplague.Test.Inline

  test "Blood code in an Elixir file" do
    assert Inline.add(1, 2) == 3
    assert Inline.double(4) == 8
  end

  test "traps name the line in the Elixir file" do
    line =
      "test/support/inline.ex"
      |> File.read!()
      |> String.split("\n")
      |> Enum.find_index(&(&1 =~ "xs[9]"))

    error = assert_raise Hemoplague.TrapError, fn -> Inline.trap("") end
    assert error.detail =~ "test/support/inline.ex.blood:#{line + 1}"
  end

  test "errors in the code are reported at their line in the Elixir file" do
    error =
      compile_error("[]", """
      ~B\"\"\"
      pub fn fine() -> i64 { 1 }
      pub fn wrong() -> i64 { true }
      \"\"\"
      """)

    # The helper adds two lines before the body.
    assert {error.file, error.line} == {"native.ex", 5}
    assert error.description =~ "type_mismatch"
  end

  test "misuse is explained" do
    for {opts, body, message} <- [
          {"[]", "", ~r/needs the option :source, or Blood code in ~B/},
          {"source: \"test/native/store.blood\"", "~B\"pub fn a() {}\"", ~r/either the option/},
          {"[discover: true]",
           "~B\"pub fn a() -> u8 { 1 }\"\nnative :a\n~B\"pub fn b() -> u8 { 1 }\"",
           ~r/~B must come before the first `native`/}
        ] do
      assert compile_error(opts, body).description =~ message
    end
  end
end
