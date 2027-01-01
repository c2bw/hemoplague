# Hemoplague

[![Hex](https://img.shields.io/hexpm/v/hemoplague.svg)](https://hex.pm/packages/hemoplague)
[![Docs](https://img.shields.io/badge/hex-docs-purple.svg)](https://hexdocs.pm/hemoplague)
[![Check](https://github.com/c2bw/hemoplague/actions/workflows/check.yml/badge.svg)](https://github.com/c2bw/hemoplague/actions/workflows/check.yml)

Write fast native functions for Elixir in [Blood](https://blood-lang.org), as [Rustler](https://github.com/rusterlium/rustler) lets you do in Rust.

```elixir
# lib/my_app/stats.ex
defmodule MyApp.Stats do
  use Hemoplague

  ~B"""
  /// The average, or nothing for an empty list.
  pub fn mean(numbers: Vec<f64>) -> Option<f64> {
      if numbers.len() == 0 { return .None }
      let sum = 0.0
      for x in numbers { sum += x }
      .Some(sum / numbers.len().to_f64())
  }
  """
end
```

```elixir
iex> MyApp.Stats.mean([1.0, 2.0, 4.5])
2.5
iex> MyApp.Stats.mean([])
nil
```

That is all of it. `mix compile` builds the code and loads it as a NIF. The function gets its documentation and typespec from the source, and arguments and results are converted for you.

> **Experimental.** Blood is an early pre-alpha and changes often. This version of Hemoplague works with Blood 0.0.23 and 0.0.25 to 0.0.30 only. See [status](#status).

## Why Hemoplague

- **No glue code.** Write plain Blood functions. There are no annotations and no C.
- **Elixir types.** Lists, maps, tuples, structs, strings, tagged tuples and `nil` go in and come out. For data without a fixed shape, Blood can look into any term.
- **Bugs raise instead of crashing.** An overflow, a bad index or a failed `assert` becomes an exception, and so does an argument of the wrong type.
- **State that stays native.** Elixir can hold a reference to a Blood value. The garbage collector frees it, and many processes can read it at once.
- **Kind to the schedulers.** Long work can run on dirty schedulers or on its own thread, where it can send messages and be cancelled.
- **Easy to ship.** Your users need no compiler if your package has [precompiled libraries](guides/precompiled.md).

It suits computation: parsing, encoding, numeric work, and data structures that Elixir would have to copy. It does not suit wrapping a C library, files or the network: the Blood compiler refuses all of those in your code. For that, use Rustler or a Port.

## Installation

Add Hemoplague to the dependencies in `mix.exs`:

```text
{:hemoplague, "~> 0.1.0"}
```

The machine that compiles also needs

1. Blood 0.0.30:

   ```sh
   curl -fsSLO https://github.com/anomalyco/blood/raw/v0.0.30/tools/install/install.sh
   sh install.sh --version 0.0.30
   ```

2. Clang 16 or later (18 or Apple Clang 17 to build for arm64), and the headers of Erlang (`erlang-dev` on Debian and Ubuntu).

The machine that runs your release needs neither. Check your setup, and create a first module:

```sh
mix deps.get
mix hemoplague.doctor
mix hemoplague.new MyApp.Native
```

Then try `MyApp.Native.add(20, 22)` in `iex -S mix`.

## A tour

### Code in its own file

Larger code belongs in `.blood` files. A module gets every public function of its source:

```blood
// native/math.blood
namespace math

pub fn divide(a: i64, b: i64) -> i64 { a / b }

pub fn checksum(data: [u8]) -> u32 {
    let sum = 0u32
    for byte in data { sum = sum.wrapping_mul(31).wrapping_add(byte.to_u32()) }
    sum
}
```

```elixir
# lib/my_app/math.ex
defmodule MyApp.Math do
  use Hemoplague, source: "native/math.blood"
end
```

```elixir
iex> MyApp.Math.checksum("blood")
93832698
```

### Mistakes become exceptions

```elixir
iex> MyApp.Math.divide(1, 0)
** (Hemoplague.TrapError) MyApp.Math.divide/2 trapped: division_by_zero in native:math.divide at native/math.blood:4

iex> MyApp.Math.divide(1, 2.0)
** (ArgumentError) argument 2 of MyApp.Math.divide/2 must be an integer from -9223372036854775808 to 9223372036854775807 (i64)
```

Errors that you expect are declared with `fails`, and arrive as `{:error, reason}`:

```elixir
# lib/my_app/account.ex
defmodule MyApp.Account do
  use Hemoplague

  ~B"""
  pub enum Problem { NotEnough { missing: u64 } }

  pub fn withdraw(balance: u64, amount: u64) -> u64 fails { Problem } {
      if amount > balance { fail Problem.NotEnough { missing: amount - balance } }
      balance - amount
  }
  """
end
```

```elixir
iex> MyApp.Account.withdraw(10, 4)
{:ok, 6}
iex> MyApp.Account.withdraw(10, 15)
{:error, {:not_enough, %{missing: 5}}}
```

### State in native memory

A struct with a private field stays in Blood, and Elixir gets a reference. `mut` marks the functions that change it:

```elixir
# lib/my_app/seen.ex
defmodule MyApp.Seen do
  use Hemoplague

  ~B"""
  /// Remembers strings.
  pub struct Seen { priv items: Map<str, bool> }

  pub fn new() -> Seen { Seen { items: Map.new<str, bool>() } }

  pub fn put(mut seen: Seen, item: str) { seen.items.insert(item.clone(), true) }

  pub fn member(seen: Seen, item: str) -> bool { seen.items.get(item) ?? false }
  """
end
```

```elixir
iex> seen = MyApp.Seen.new()
iex> MyApp.Seen.put(seen, "a")
:ok
iex> {MyApp.Seen.member(seen, "a"), MyApp.Seen.member(seen, "b")}
{true, false}
```

### Work that takes long

A NIF that runs for more than about a millisecond holds up other processes. Declare such a function to run it elsewhere:

```elixir
# lib/my_app/background.ex
defmodule MyApp.Background do
  use Hemoplague, source: "native/math.blood"

  native :checksum, schedule: :dirty_cpu
  native :start_checksum, function: "checksum", schedule: :thread
end
```

```elixir
iex> MyApp.Background.checksum("blood")
93832698
iex> job = MyApp.Background.start_checksum("blood")
iex> Hemoplague.Job.await(job)
93832698
```

`native` also renames functions, and limits a module to the ones that you name.

## Status

| | Supported |
| --- | --- |
| Blood | 0.0.30 (recommended), 0.0.29, 0.0.28, 0.0.27, 0.0.26, 0.0.25 and 0.0.23 |
| System | Linux on x86-64 and arm64, macOS 15 or later on Apple silicon |
| Elixir | 1.17 or later, with OTP 27 or later |

- **A NIF can still crash the VM.** Recursion that exhausts the stack does, and so would a bug in Blood itself. Read the [safety guide](guides/safety.md) before you use this in production.
- **Traps leak memory.** Blood does not free what a call had allocated when it trapped. Use `fails` for errors that you expect.
- **Other versions of Blood are refused**, as a library could compile and then crash. `config :hemoplague, allow_untested_blood: true` skips the check, at your own risk.
- **Alpine Linux** needs the packages `gcompat`, `libgcc`, `clang`, `lld`, `gcc` and `musl-dev` to build, and none of them to run. Windows and Intel Macs are not supported.

## Documentation

- [Getting started](guides/getting_started.md): a native function, step by step
- [Types](guides/types.md): what can be passed, and how it looks on each side
- [Safety](guides/safety.md): crashes, memory and schedulers
- [Precompiled libraries](guides/precompiled.md): packages whose users need no compiler, with an [example](https://github.com/c2bw/hemoplague_example)
- [Troubleshooting](guides/troubleshooting.md)
- [Architecture](guides/architecture.md): how it works, and why

## License

MIT, see [LICENSE](LICENSE).
