# Troubleshooting

Start with `mix hemoplague.doctor`. It checks everything that a build needs and builds a small library.

## The Blood compiler was not found

Hemoplague looks at `config :hemoplague, blood: "..."`, the environment variable `HEMOPLAGUE_BLOOD`, the `PATH` and `~/.blood/bin/blood`, in this order.

## Blood x.y.z has not been tested

Blood changes incompatibly between releases. Install a supported version beside yours and point to it:

```sh
sh install.sh --version 0.0.30 --no-default
export HEMOPLAGUE_BLOOD="$HOME/.blood/toolchains/v0.0.30/blood"
```

To try your version anyway, set `config :hemoplague, allow_untested_blood: true`. Hemoplague ignores a `toolchain` pin in Blood projects and always uses the compiler that it found.

## A function is missing in my module

The build says why it skipped a function; `mix compile --force` shows it again. [Types](types.md#functions-that-elixir-cannot-call) lists the reasons. If the module declares any `native`, it has only those: set `discover: true` to get the others as well.

## A native does not match its Blood function

The message shows the signature in Blood and the declaration that fits. You can also leave the types out.

## External dependency needs blood pkg lock

Run `blood pkg lock` in the directory with your `package.blood`. The file `package.lock` belongs beside it.

## erl_nif.h was not found

Install the development files of Erlang, such as `erlang-dev` on Debian and Ubuntu. Versions built with asdf, mise or kerl include them.

## The native library could not be loaded

`Hemoplague.LoadError` gives the reason of the system. After moving a build to another machine, `GLIBC_... not found` means that it was built with a newer glibc: build on the older system. If the file is missing, run `mix compile`.

## The VM dies with "Illegal instruction"

The library was built for a newer processor than the one it runs on. By default, Blood needs AVX2 on x86-64, and the dot product instructions on arm64 Linux. This matters if you build a release on one machine and run it on another. Set `config :hemoplague, cpu: "generic"`, or the environment variable `BLOOD_CPU=generic`, and build again. Precompiled libraries made with Hemoplague 0.1.5 or earlier have the same problem: build them here with `HEMOPLAGUE_BUILD=1` as well.

## A deleted module left its library behind

When you delete or rename a module, its `.so` stays in `_build`, and would become part of a release. Run `mix clean`, or build releases from a clean checkout.

## Looking at the generated code

The sources of the last build of each module are in `_build/<env>/lib/<app>/hemoplague/<Module>`: `nif.c`, `exports.h` and `hemoplague_bindings/bindings.blood`.
