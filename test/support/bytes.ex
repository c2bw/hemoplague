defmodule Hemoplague.Test.Bytes do
  use Hemoplague, source: "test/native/calc", namespace: "bytes", optimize: 3

  native :length, [:binary], :u64
  native :at, [:binary, :u64], :u8
  native :checksum, [:binary], :u32, schedule: :dirty_cpu
  native :equal?, [:binary, :binary], :bool, function: "is_equal"
end
