defmodule Hemoplague.Test.Types do
  use Hemoplague, source: "test/native/types.blood"

  for type <- ~w(i8 i16 i32 i64 u8 u16 u32 u64 f32 f64)a, do: native(type, [type], type)
  native :negate, [:bool], :bool

  native :mixed,
         [:i8, :u8, :i16, :u16, :i32, :u32, :i64, :u64, :f32, :f64, :bool, :binary],
         :f64
end
