defmodule Hemoplague.ServiceErrorTest do
  use ExUnit.Case, async: true

  import Hemoplague.Test.CompileError

  @code """
  ~B\"\"\"
  namespace native
  pub enum Mixed { One(u8), Two }
  pub struct Gone { id: u64 }
  pub service Log { fn send(to: beam.Pid, message: str) -> bool; fn flush() -> bool }
  pub service Wrong { fn send(message: str) -> bool }
  pub fn clock() -> u64 needs { std.sys.Clock } { std.sys.Clock.now() }
  pub fn wrong() -> bool needs { Wrong } { Wrong.send("a") }
  pub fn log(to: beam.Pid) -> bool needs { Log } { Log.send(to, "a") }
  pub fn mixed(x: Mixed) -> u8 { 1 }
  pub fn plain() -> u8 { 1 }
  pub fn forge() -> beam.Pid { provide { std.Unsafe } { beam.pid_from_raw(7) } }
  pub fn forge_literal() -> beam.Pid { beam.Pid { raw: 7 } }
  \"\"\"
  """

  test "services other than those of Hemoplague are refused" do
    for {native, message} <- [
          {"native :clock",
           ~r/needs `std.sys.Clock`. Blood code in a NIF can only use `beam.Vm`/},
          {"native :wrong", ~r/needs `native.Wrong`.*the one operation `send/s},
          # Blood itself finds the operation that nobody implements.
          {"native :log", ~r/flush/}
        ] do
      assert compile_error("[]", @code <> native).description =~ message
    end
  end

  test "Blood code cannot make up a pid" do
    assert compile_error("[]", @code <> "native :forge").description =~ "std.Unsafe"
    assert compile_error("[]", @code <> "native :forge_literal").description =~ "priv"
  end

  test "options are checked" do
    for {opts, native, message} <- [
          {"[]", "native :plain, raise: true", ~r/has no error to raise/},
          {"untagged: :x", "native :plain", ~r/:untagged must be a list/},
          {"untagged: [\"native.Nope\"]", "native :plain",
           ~r/no public function uses an enum of that name/},
          {"untagged: [\"native.Mixed\"]", "native :mixed",
           ~r/:untagged but has a variant without exactly one value/}
        ] do
      assert compile_error(opts, @code <> native).description =~ message
    end
  end
end
