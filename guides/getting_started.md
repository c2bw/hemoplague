# Getting started

This guide adds a native function to a Mix project. [Install](readme.html#installation) Blood and run `mix hemoplague.doctor` first.

`mix hemoplague.new MyApp.Native` adds a module and a Blood file with a first function. The rest of this guide does it by hand.

## Write a Blood function

A source file starts with a namespace. Functions that Elixir calls must be `pub`.

```blood
// native/text.blood
namespace text

/// Counts the lines of a text, whether or not the last one ends in a newline.
pub fn count_lines(data: [u8]) -> u64 {
    if data.len == 0 { return 0 }
    let lines = 0u64
    for byte in data { if byte == 10 { lines += 1 } }
    if data[data.len - 1] == 10 { lines } else { lines + 1 }
}

pub fn is_ascii(data: [u8]) -> bool {
    for byte in data { if byte > 127 { return false } }
    true
}
```

## Bind it

`use Hemoplague, source: "native/text.blood"` alone would give the module both functions. Here we rename one and move the other to a dirty scheduler, so we declare them:

```elixir
# lib/my_app/text.ex
defmodule MyApp.Text do
  use Hemoplague, source: "native/text.blood"

  native :count_lines, schedule: :dirty_cpu
  native :ascii?, function: "is_ascii"
end
```

`:function` names the Blood function when Elixir's name for it is different. `:schedule` moves work that may take longer than a millisecond off the normal schedulers; see [safety](safety.md#schedulers).

Types come from the source, too. You can repeat them as a check, as in `native :count_lines, [:binary], :u64`. [Types](types.md) lists what can be passed. With `discover: true`, the module also gets the functions that you did not declare.

To let `mix format` keep these lines without parentheses, add Hemoplague to your `.formatter.exs`:

```text
[import_deps: [:hemoplague], inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]]
```

## Call it

```elixir
iex> MyApp.Text.count_lines("one\ntwo\nthree")
3
iex> MyApp.Text.ascii?("Blüte")
false
```

Natives take their documentation and typespecs from the Blood source. An `@spec` of your own takes the place of the generated one. Write it before the `native`, if there is one. They are ordinary functions: they can be captured, documented and mocked behind a behaviour.

## Change it

Edit the source and run `mix compile`, or `recompile` in IEx. Hemoplague also rebuilds when a declaration, an option, the configuration, the Blood compiler, the C compiler or Erlang changes. If the Blood code has an error, compilation fails and shows it with its place in the source.

## Use several files

`:source` may be a directory. All its `.blood` files are compiled together, and functions of one namespace can call another by its full name, such as `text.is_ascii(data)`. If the files have several namespaces, name the one with your natives:

```text
use Hemoplague, source: "native", namespace: "text"
```

Each module that uses Hemoplague gets a library of its own.

## Send messages

Blood code sends messages through a service with the one operation `send`. You choose its name and the type of the messages, and Hemoplague implements it.

```blood
// native/search.blood
namespace search

pub enum Event { Found(u64), Finished { searched: u64 } }

pub service Events { fn send(to: beam.Pid, message: Event) -> bool }

/// Sends the position of each byte with this value.
pub fn positions(to: beam.Pid, data: [u8], byte: u8) -> () needs { Events } {
    for i in 0..data.len() {
        // False: the process is gone.
        if data[i] == byte && !Events.send(to, .Found(i)) { return }
    }
    let _ = Events.send(to, .Finished { searched: data.len() })
}
```

```elixir
# lib/my_app/search.ex
defmodule MyApp.Search do
  use Hemoplague, source: "native/search.blood"
end
```

```elixir
iex> MyApp.Search.positions(self(), "banana", ?n)
:ok
iex> for _ <- 1..3, do: (receive do message -> message end)
[found: 2, found: 4, finished: %{searched: 6}]
```

## Work in the background

`schedule: :thread` runs a native on a thread of its own. The call returns a `Hemoplague.Job` at once, and the result comes as a message. Use it for work that takes seconds. For shorter work, `schedule: :dirty_cpu` is cheaper and simpler.

```elixir
# lib/my_app/primes.ex
defmodule MyApp.Primes do
  use Hemoplague

  ~B"""
  pub fn count(below: u64) -> u64 needs { beam.Vm } {
      let found: u64 = 0
      for n in 2..below {
          // The result no longer matters if this is true.
          if beam.Vm.cancelled() { return found }
          let d: u64 = 2
          while d * d <= n && n % d != 0 { d += 1 }
          if d * d > n { found += 1 }
      }
      found
  }
  """

  native :count, schedule: :thread
end
```

```elixir
iex> job = MyApp.Primes.count(10_000)
iex> Hemoplague.Job.await(job)
1229
```

A `GenServer` can handle `{ref, {:ok, result}}` and `{ref, {:error, reason}}` in `handle_info/2` instead, where `ref` is `job.ref`. `Hemoplague.Job.cancel/1`, or the end of the process that made the call, makes `beam.Vm.cancelled()` true.

## Use Blood packages

If the directory has a `package.blood` at its top, it is a Blood package and can depend on others:

```text
Package {
    name: "table"
    deps: [Dep { name: "csv", source: .Blood }]
}
```

Run `blood pkg lock` in that directory after each change to `deps`, and keep `package.lock` in version control. Blood fetches the packages when Hemoplague builds, checks them against the lock, and caches them. Files that end in `_tests.blood` are left out, so `blood test` can be used beside `mix test`.

Dependencies have the same [limits](safety.md#what-blood-code-cannot-do) as your own code, whatever `caps` or `ffi` the manifest asks for. Packages that need the network or C libraries therefore do not work. Dependencies on local folders (`.Path`) are not supported.

## Write Blood in the Elixir file

```elixir
# lib/my_app/bits.ex
defmodule MyApp.Bits do
  use Hemoplague

  ~B"""
  pub fn parity(n: u64) -> bool { n.popcount() % 2 == 1 }
  """

  native :odd_parity?, function: "parity"
end
```

```elixir
iex> MyApp.Bits.odd_parity?(7)
true
```

The code needs no `namespace`, and errors and traps show the line in the Elixir file. All `~B` blocks of a module are one source and come before the first `native`.

## Ship it

`mix release` includes the library. Build the release on the same kind of system that will run it: same processor, and a glibc that is not newer. The target needs neither Blood nor a C compiler.
