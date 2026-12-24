# Hemoplague

Write Elixir NIFs in the [Blood](https://blood-lang.org) programming language.

Write plain Blood functions:

```blood
// native/math.blood
namespace math

pub fn add(a: i64, b: i64) -> i64 { a + b }

pub fn divide(a: i64, b: i64) -> i64 { a / b }

pub fn checksum(data: [u8]) -> u32 {
    let sum = 0u32
    for byte in data { sum = sum.wrapping_mul(31).wrapping_add(byte.to_u32()) }
    sum
}
```

Name the file in a module:

```elixir
# lib/my_app/native.ex
defmodule MyApp.Native do
  use Hemoplague, source: "native/math.blood"
end
```

Then call them. `mix compile` builds the library, and rebuilds it when something changes.

```elixir
iex> MyApp.Native.add(20, 22)
42
iex> MyApp.Native.checksum("blood")
93832698

iex> MyApp.Native.add(20, 22.0)
** (ArgumentError) argument 2 of MyApp.Native.add/2 must be an integer from -9223372036854775808 to 9223372036854775807 (i64)

iex> MyApp.Native.divide(1, 0)
** (Hemoplague.TrapError) MyApp.Native.divide/2 trapped: division_by_zero in native:math.divide at native/math.blood:6
```

Functions are found by asking the Blood compiler, and get their documentation and typespecs from the source. Declare them to choose, rename or schedule them:

```elixir
# lib/my_app/chosen.ex
defmodule MyApp.Chosen do
  use Hemoplague, source: "native/math.blood"

  native :checksum, schedule: :dirty_cpu
  # Types are optional. If given, they must match the source.
  native :plus, [:i64, :i64], :i64, function: "add"
end
```

```elixir
iex> MyApp.Chosen.plus(1, 2)
3
```

For something small, skip the file:

```elixir
# lib/my_app/inline.ex
defmodule MyApp.Inline do
  use Hemoplague

  ~B"""
  /// The number of bits that are set.
  pub fn ones(n: u64) -> u64 { n.popcount() }
  """
end
```

```elixir
iex> MyApp.Inline.ones(255)
8
```

- **No glue code.** The Blood source needs no annotations, and there is no C to write.
- **Rich types.** Strings, binaries, lists, maps, tuples, structs, enums, `Option` and `Result`, or any term at all, for data without a fixed shape. See [types](guides/types.md).
- **Native resources.** Return a Blood value with private fields, and Elixir holds a reference to it. Many processes can read one at the same time.
- **Traps become exceptions.** Overflow, division by zero, a bad index or a failed `assert` ends the call, not the VM. `fails` becomes `{:error, reason}`.
- **Nothing is truncated.** An argument that does not fit its type raises.
- **Messages and background work.** Blood code sends typed messages to processes, and long work runs on its own thread and can be cancelled.
- **Blood packages.** Sources can have dependencies, pinned by `package.lock`.
- **Nothing to install for your users.** Packages can ship [precompiled libraries](guides/precompiled.md).
- **Computation only.** The Blood compiler refuses I/O, threads, C calls and raw memory access in your sources.

## Status

Experimental. Blood calls itself an early pre-alpha that changes without backward compatibility, so each version of Hemoplague supports the exact Blood versions it was tested with.

| | Supported |
| --- | --- |
| Blood | 0.0.22 |
| System | Linux with glibc on x86-64 and arm64. macOS on Apple silicon. |
| Elixir | 1.17 or later. Tested: 1.17 and 1.18 with OTP 27, 1.20 with OTP 29 |

Libraries for Alpine Linux and for arm64 can be [built elsewhere](guides/precompiled.md#building-for-another-system). We ran those for Alpine. Those for arm64 we only linked, and tested builds made on arm64 itself. Windows and Intel Macs are not supported.

**Other versions of Blood are refused**, as a changed compiler could make a library that compiles and then crashes. A daily CI job runs all tests with the newest release of Blood, so support for a version that passes can follow quickly. `config :hemoplague, allow_untested_blood: true` skips the check, at your own risk.

**A NIF can still crash the VM.** Deep recursion that exhausts the stack does, and so would a bug in Blood itself. Read the [safety guide](guides/safety.md) first.

## Installation

You need, on the machine that compiles:

1. Blood 0.0.22, from its [installer](https://github.com/anomalyco/blood):

   ```sh
   curl -fsSLO https://github.com/anomalyco/blood/raw/v0.0.22/tools/install/install.sh
   sh install.sh --version 0.0.22
   ```

2. Clang 16 or later, which Blood uses, and the headers of Erlang (`erlang-dev` on Debian and Ubuntu).

Hemoplague is not on Hex yet. Add it as a path or Git dependency:

```text
{:hemoplague, path: "../hemoplague"}
```

Then check the machine:

```sh
mix hemoplague.doctor
```

The machine that runs your release needs none of this.

## Documentation

- [Getting started](guides/getting_started.md)
- [Types](guides/types.md)
- [Safety](guides/safety.md): crashes, memory and schedulers
- [Precompiled libraries](guides/precompiled.md)
- [Architecture](guides/architecture.md): how it works, and why
- [Troubleshooting](guides/troubleshooting.md)

## License

MIT, see [LICENSE](LICENSE).
