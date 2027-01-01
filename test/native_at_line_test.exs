defmodule Hemoplague.NativeAtLineTest do
  use ExUnit.Case, async: true

  alias Hemoplague.Codegen
  alias Hemoplague.Test.Limits

  test "every line of generated Blood code belongs to its native" do
    work = Path.join([Mix.Project.app_path(), "hemoplague", inspect(Limits)])
    blood = File.read!(Path.join(work, "hemoplague_bindings/bindings.blood"))
    lines = String.split(blood, "\n")

    for {text, line} <- Enum.with_index(lines, 1),
        [_, _, index] <- [Regex.run(~r/ fn (limited|f)(\d+)\(/, text)],
        index = String.to_integer(index),
        at <- [line, line + 1],
        Enum.at(lines, at - 1) != "" do
      assert Codegen.native_at_line(Enum.to_list(0..50), blood, at) == index or
               Enum.at(lines, at - 1) =~ "@"
    end
  end
end
