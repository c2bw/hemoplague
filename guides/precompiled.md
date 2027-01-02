# Precompiled libraries

A package that uses Hemoplague normally needs Blood and a C compiler on the machine of everyone who depends on it. Its author can publish built libraries instead.

## For authors

[hemoplague_example](https://github.com/c2bw/hemoplague_example) is a small package that does all of this, with workflows for GitHub that you can copy.

Name the address where the files will be:

```text
defmodule MyLib.Native do
  @version Mix.Project.config()[:version]

  use Hemoplague,
    source: "native",
    precompiled: "https://github.com/me/my_lib/releases/download/v#{@version}"
end
```

For each release:

1. On every kind of system that you support, build the files. CI is the place for this, as each must be built on its own kind of system:

   ```sh
   mix hemoplague.precompile --output precompiled
   ```

2. Publish the files at that address, for example as assets of a GitHub release.
3. Collect the files of all systems in one directory on your machine, and write down their digests:

   ```sh
   mix hemoplague.precompile --checksums precompiled
   ```

4. Add `hemoplague.checksums.json` and your Blood sources to `:files` of the package, and publish it to Hex.

5. Include the licence of Blood. Its runtime is part of every library, and the MIT license asks for its [notice](https://github.com/anomalyco/blood/blob/dev/LICENSE) in all copies. Parts of Blood's standard library have [notices of their own](https://github.com/anomalyco/blood/blob/dev/THIRD-PARTY-NOTICES.md).

A library runs on Erlang/OTP 27 and later, whichever version it was built with. Build on the **oldest glibc** that you support: a library does not run on an older one.

On a Mac, libraries are for macOS 15 and later, whichever version you build on. Blood compiles for that version and offers no other.

### Processors

On Linux, `mix hemoplague.precompile` builds for `generic`, so that the library runs on every x86-64 or arm64 processor. Blood's own default is faster for some code, but needs AVX2 on x86-64 and the dot product instructions on arm64. On a processor without them, the library would crash the VM of your user. On macOS the default fits all of Apple silicon, and is used.

If you know where your library runs, choose the processor with `BLOOD_CPU` or `config :hemoplague, cpu: ...`:

```sh
BLOOD_CPU=x86-64-v3 mix hemoplague.precompile --output precompiled
```

### Building for another system

`HEMOPLAGUE_TARGET` and a C compiler for that system replace a machine of that kind. For Alpine Linux, you can also build on Alpine itself, see the [README](../README.md#status). From another system:

```sh
HEMOPLAGUE_TARGET=x86_64-linux-musl CC="clang --target=x86_64-alpine-linux-musl --sysroot=/path/to/alpine" \
  mix hemoplague.precompile --output precompiled
```

The targets are `x86_64-linux-gnu`, `x86_64-linux-musl`, `aarch64-linux-gnu` and `aarch64-linux-musl`. Blood needs `ld.lld` for a different processor. macOS can only be built on a Mac.

A file is a few hundred kilobytes and is named after the module, the system and the source, such as `MyLib.Native-x86_64-linux-gnu-1f0c5e….nif`.

## For users

There is nothing to do. When the package is compiled, Hemoplague downloads the file for your system, compares its SHA-256 with the one in the package, and keeps it in a cache. A file with another digest is refused.

| Setting | Effect |
| --- | --- |
| `HEMOPLAGUE_BUILD=1`, or `config :hemoplague, build: true` | Build with Blood instead of downloading |
| `HEMOPLAGUE_TARGET=aarch64-linux-gnu`, or `config :hemoplague, target: ...` | Download the file for that system instead of this one |
| `HTTPS_PROXY=http://proxy:3128` | Download through an HTTP proxy, with `http://user:password@...` if it wants that. `HTTP_PROXY` is for addresses with `http`, and `NO_PROXY` lists names and networks to reach without one |
| `HEMOPLAGUE_CACHE=/path` | The directory of the cache. Put the files there to install without a network |

Mix does not look at dependencies again that it has compiled. If you build for more than one system, give each a directory of its own, such as `MIX_BUILD_PATH=_build/arm64`, or run `mix deps.compile` after each change of `HEMOPLAGUE_TARGET`. Otherwise a release could contain libraries for the wrong one.

## When a library is built after all

A precompiled library is used only for the exact source that it was made from. If a source, `package.lock`, `:optimize`, `:namespace` or `:structs` differs, or if there is no `hemoplague.checksums.json`, Hemoplague builds with Blood. While you develop the package, your changes therefore take effect at once.

If the source fits but there is no file for the system, compilation fails and says so. It does not fall back to a build that would then fail for another reason.

## Trust

The digest proves that you got the file that the author of the package meant. It does not prove what is in it: a native library can do anything that the VM can. Set `HEMOPLAGUE_BUILD=1` to build from the source in the package, where the [limits for Blood code](safety.md#what-blood-code-cannot-do) apply.
