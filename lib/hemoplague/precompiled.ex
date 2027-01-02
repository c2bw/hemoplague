defmodule Hemoplague.Precompiled do
  @moduledoc false
  # Libraries that were built elsewhere, for machines without the Blood compiler.
  #
  # An artifact holds the native library of one module for one kind of system, and what the Blood
  # compiler said about the source, which a machine without Blood cannot ask. The author of a
  # package ships a file with the digest of each artifact and of the source that it came from.
  # Artifacts are used only for that very source and with that very digest.

  alias Hemoplague.{Builder, Native, Toolchain}

  @checksums "hemoplague.checksums.json"
  # The layout of artifacts and of the terms inside. Change it with either.
  @format 2

  def checksums, do: @checksums

  @doc """
  The artifact for a build, or nil if the module has to be built here.

  That is so if the author ships no digests, if the source was changed since, or if the user asks
  for it with `config :hemoplague, build: true` or the environment variable `HEMOPLAGUE_BUILD`.
  """
  def find!(%Builder{} = build, url, file) do
    with true <- url != nil and not build_here?(),
         %{} = entry <- entry(build.module),
         true <- entry["source"] == source_digest(build) do
      with {:ok, target} <- wanted(),
           {:ok, name, digest} <- pinned(entry, target),
           {:ok, data} <- read(url, name, digest),
           {:ok, artifact} <- open(data) do
        artifact
      else
        {:error, message} ->
          raise CompileError,
            file: file,
            line: 0,
            description:
              "#{inspect(build.module)}: #{message}\n\nTo build it here with Blood instead, set " <>
                "the environment variable HEMOPLAGUE_BUILD=1, or `config :hemoplague, build: true`"
      end
    else
      _ -> nil
    end
  end

  defp build_here?,
    do:
      Application.get_env(:hemoplague, :build, false) or
        System.get_env("HEMOPLAGUE_BUILD", "") not in ["", "0", "false"]

  defp entry(module) do
    case File.read(@checksums) do
      {:ok, json} -> :json.decode(json)[inspect(module)]
      {:error, _} -> nil
    end
  end

  defp pinned(entry, target) do
    case Enum.find(entry["files"], fn {name, _} -> name =~ "-#{target}-" end) do
      {name, digest} -> {:ok, name, digest}
      nil -> {:error, "there is no precompiled library for #{target}"}
    end
  end

  @doc "Everything that a library is built from, apart from the tools."
  def source_digest(%Builder{} = build) do
    contents = for file <- Builder.files(build), do: {file, File.read!(file)}

    # Written out, as the encoding of terms and structs may change between versions.
    text =
      inspect(
        {contents, build.inline, build.namespaces, build.optimize, Enum.sort(build.structs),
         build.untagged},
        limit: :infinity,
        printable_limit: :infinity
      )

    sha256(text)
  end

  @doc "What the module and its library must agree on. The VM refuses anything else."
  def interface(natives) do
    natives
    |> Enum.map(fn native ->
      found =
        {native.name, Native.arity(native), native.function, native.schedule, native.raise?}

      # Only if it is there, so that libraries made before 0.1.7 still fit.
      if native.max_steps, do: Tuple.insert_at(found, 5, native.max_steps), else: found
    end)
    |> Enum.sort()
  end

  @doc "The kind of system that a library is wanted for, which is this one unless the user names another."
  def wanted do
    with {:ok, nil} <- Toolchain.chosen_target(), do: target()
  end

  @doc "The kind of system: libraries for one do not run on another."
  def target(architecture \\ to_string(:erlang.system_info(:system_architecture))) do
    cond do
      architecture =~ ~r/linux-musl/ -> {:ok, cpu(architecture) <> "-linux-musl"}
      architecture =~ ~r/linux/ -> {:ok, cpu(architecture) <> "-linux-gnu"}
      architecture =~ ~r/apple-darwin/ -> {:ok, cpu(architecture) <> "-macos"}
      true -> {:error, "there are no precompiled libraries for #{architecture}"}
    end
  end

  defp cpu(architecture) do
    case architecture |> String.split("-") |> hd() do
      "arm64" -> "aarch64"
      # On Apple silicon, some builds of Erlang say arm. On Linux, that is 32-bit.
      "arm" -> if architecture =~ "apple-darwin", do: "aarch64", else: "arm"
      cpu -> cpu
    end
  end

  @doc "Packs a built library. Returns the name of the file and its content."
  def pack(build, library, interface, so) do
    {:ok, chosen} = Toolchain.target()
    target = chosen || elem(target(), 1)

    artifact = %{
      format: @format,
      library: library,
      interface: interface,
      # At most 2.17, see hemoplague.h.
      nif_version: min(nif_version(), {2, 17}),
      so: so
    }

    name = "#{inspect(build.module)}-#{target}-#{binary_part(source_digest(build), 0, 16)}.nif"
    {name, :erlang.term_to_binary(artifact, [:compressed, :deterministic, minor_version: 2])}
  end

  # The digest was checked: this is the author's data, as trustworthy as the library itself.
  defp open(data) do
    case :erlang.binary_to_term(data) do
      %{format: @format, nif_version: built} = artifact ->
        if compatible?(built, nif_version()),
          do: {:ok, artifact},
          else:
            {:error,
             "the precompiled library needs NIF version #{version(built)}, and this Erlang has " <>
               "#{version(nif_version())}. Use a newer Erlang/OTP"}

      _ ->
        {:error, "the precompiled library was made by an incompatible version of Hemoplague"}
    end
  end

  # The VM accepts libraries of the same major version, up to its own minor version.
  def compatible?({major, built}, {major, minor}), do: built <= minor
  def compatible?(_, _), do: false

  defp nif_version do
    [major, minor] =
      :erlang.system_info(:nif_version) |> to_string() |> String.split(".")

    {String.to_integer(major), String.to_integer(minor)}
  end

  defp version({major, minor}), do: "#{major}.#{minor}"

  # ---- Getting the file ----

  def cache do
    case System.get_env("HEMOPLAGUE_CACHE", "") do
      "" -> to_string(:filename.basedir(:user_cache, ~c"hemoplague"))
      path -> path
    end
  end

  defp read(url, name, digest) do
    cached = Path.join(cache(), name)

    with {:ok, data} <- File.read(cached), ^digest <- sha256(data) do
      {:ok, data}
    else
      _ ->
        url = String.trim_trailing(url, "/") <> "/" <> URI.encode(name)
        Mix.shell().info("Downloading #{url}")

        with {:ok, data} <- download(url) do
          if sha256(data) == digest do
            store(cached, data)
            {:ok, data}
          else
            {:error,
             "#{url} is not the file that the package was published with: its SHA-256 is " <>
               "#{sha256(data)} instead of #{digest}"}
          end
        end
    end
  end

  # A cache that cannot be written is no reason to fail.
  defp store(path, data) do
    temporary = "#{path}.#{System.unique_integer([:positive])}.#{System.pid()}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(temporary, data),
         do: File.rename(temporary, path)
  end

  def download(url) do
    for app <- [:inets, :ssl, :public_key] do
      Mix.ensure_application!(app)
      {:ok, _} = Application.ensure_all_started(app)
    end

    fetch(url, 5)
  end

  # Follows redirects itself, as each address can need a proxy or not.
  defp fetch(url, redirects) do
    # What follows can be a secret of the server that redirected.
    shown = url |> String.split("?") |> hd()

    with {:ok, ssl} <- ssl(url),
         {:ok, proxy} <- proxy(url),
         :ok <- tunnel(url, shown, proxy) do
      case request(url, ssl, proxy) do
        {:ok, {{_, 200, _}, _, body}} ->
          {:ok, body}

        {:ok, {{_, status, _}, headers, _}} when status in [301, 302, 303, 307, 308] ->
          redirect(url, shown, List.keyfind(headers, ~c"location", 0), redirects)

        {:ok, {{_, status, _}, _, _}} ->
          {:error, "#{shown} answered with status #{status}"}

        {:error, reason} ->
          {:error, "#{shown} could not be downloaded#{through(proxy)}: #{reason(reason)}"}
      end
    end
  end

  defp redirect(_, shown, _, 0), do: {:error, "#{shown} redirects too often"}

  defp redirect(url, shown, {_, location}, redirects) do
    target = url |> URI.merge(to_string(location)) |> to_string()

    if target =~ ~r"\Ahttps?://",
      do: fetch(target, redirects - 1),
      else: {:error, "#{shown} redirects to an address that is not one of http or https"}
  end

  defp redirect(_, shown, nil, _), do: {:error, "#{shown} redirects to nowhere"}

  defp through(nil), do: ""
  defp through(%{name: name}), do: " through the proxy #{name}"

  # The options of a connection, with all certificates of the system, would hide the reason.
  defp reason({:failed_connect, details}) do
    details =
      Enum.map(details, fn
        {kind, options, reason} when is_list(options) -> {kind, reason}
        other -> other
      end)

    inspect({:failed_connect, details})
  end

  defp reason(reason), do: inspect(reason)

  @doc """
  The proxy for an address, from the variables that other tools read, or nil.

  `env` gives the value of an environment variable.
  """
  def proxy(url, env \\ &System.get_env/1) do
    uri = URI.parse(url)
    variable = "#{uri.scheme}_proxy"
    value = setting(variable, env)

    if value == nil or direct?(uri, setting("no_proxy", env) || "") do
      {:ok, nil}
    else
      with false <- value =~ ~r"\A(?!http:)[a-z][a-z0-9+.-]*://"i,
           # A password may have any character, so the last @ counts.
           [_, userinfo, host | port] <-
             Regex.run(
               ~r"\A(?:http://)?(?:(.*)@)?(\[[0-9a-f:.]+\]|[^\s:/@?#\[\]]+)(?::(\d{1,5}))?/?\z"is,
               value
             ),
           port = port |> List.first("80") |> String.to_integer(),
           true <- port in 1..65_535 do
        {:ok,
         %{
           name: "#{host}:#{port}",
           address: {host |> String.trim_leading("[") |> String.trim_trailing("]"), port},
           auth: if(userinfo != "", do: auth(userinfo))
         }}
      else
        # Not the value, which can have a password.
        _ ->
          {:error,
           "the environment variable #{String.upcase(variable)} is not the address of an HTTP " <>
             "proxy, such as http://proxy.example.com:3128. Other kinds, such as SOCKS, are not " <>
             "supported. To download without it, name #{uri.host} in NO_PROXY"}
      end
    end
  end

  defp setting(name, env) do
    Enum.find_value([name, String.upcase(name)], fn name ->
      value = String.trim(env.(name) || "")
      if value != "", do: value
    end)
  end

  defp direct?(%{host: host, port: port}, no_proxy) do
    host = plain(host)

    no_proxy
    |> String.split(~r/[\s,]+/, trim: true)
    |> Enum.any?(fn entry ->
      # An address of IPv6 has a port only after brackets.
      case Regex.run(~r/\A(\[.+\]|[^:]+):(\d+)\z/, entry) do
        [_, name, number] -> number == to_string(port) and covers?(plain(name), host)
        nil -> covers?(plain(entry), host)
      end
    end)
  end

  defp plain(host), do: host |> String.downcase() |> String.replace(~r/[\[\]]|\.\z/, "")

  defp covers?("*", _), do: true

  # A name also stands for those below it, and an address can have the length of a prefix.
  defp covers?(entry, host) do
    [name | bits] = String.split(entry, "/", parts: 2)

    case {address(name), address(host)} do
      {nil, nil} ->
        name = String.replace(name, ~r/\A\*?\./, "")
        host == name or String.ends_with?(host, "." <> name)

      {{net, length}, {address, length}} ->
        case bits |> List.first("#{length}") |> Integer.parse() do
          {size, ""} when size in 0..length//1 ->
            Bitwise.bsr(net, length - size) == Bitwise.bsr(address, length - size)

          _ ->
            false
        end

      _ ->
        false
    end
  end

  # An address as a number and its length in bits, or nil for a name.
  defp address(text) do
    case text |> String.to_charlist() |> :inet.parse_strict_address() do
      {:ok, parts} when tuple_size(parts) == 4 ->
        {parts |> Tuple.to_list() |> Integer.undigits(256), 32}

      {:ok, parts} ->
        {parts |> Tuple.to_list() |> Integer.undigits(65_536), 128}

      {:error, _} ->
        nil
    end
  end

  # As bytes, which need not be UTF-8.
  defp auth(userinfo) do
    [user | password] = String.split(userinfo, ":", parts: 2)
    {URI.decode(user), URI.decode(Enum.join(password))}
  end

  # Asks the proxy for a connection and closes it. `:httpc` waits for its whole timeout if a proxy
  # hangs up instead of answering, and does not say what it answered.
  defp tunnel("https://" <> _ = url, shown, %{address: {host, port}} = proxy) do
    %{host: to, port: to_port} = URI.parse(url)
    to = if to =~ ":", do: "[#{to}]:#{to_port}", else: "#{to}:#{to_port}"

    authorization =
      with {user, password} <- proxy.auth,
           do: "Proxy-Authorization: Basic #{Base.encode64("#{user}:#{password}")}\r\n"

    options = [:binary, family(host), active: false, packet: :http_bin]

    answer =
      with {:ok, socket} <- :gen_tcp.connect(String.to_charlist(host), port, options, 15_000) do
        text = "CONNECT #{to} HTTP/1.1\r\nHost: #{to}\r\n#{authorization}\r\n"
        answer = with :ok <- :gen_tcp.send(socket, text), do: :gen_tcp.recv(socket, 0, 30_000)
        :gen_tcp.close(socket)
        answer
      end

    problem =
      case answer do
        {:ok, {:http_response, _, status, _}} when status in 200..299 -> nil
        {:ok, {:http_response, _, 407, _}} -> "it wants a user name and a password"
        {:ok, {:http_response, _, status, _}} -> "it answered with status #{status}"
        {:ok, _} -> "it did not answer as an HTTP proxy does"
        {:error, reason} -> inspect(reason)
      end

    if problem,
      do: {:error, "#{shown} could not be downloaded#{through(proxy)}: #{problem}"},
      else: :ok
  end

  defp tunnel(_, _, _), do: :ok

  defp family(host), do: if(host =~ ":", do: :inet6, else: :inet)

  @doc "The options for an encrypted connection, which needs the certificates of the system."
  def ssl("http://" <> _), do: {:ok, []}

  def ssl(url) do
    options = [
      verify: :verify_peer,
      depth: 4,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]

    {:ok, [ssl: options]}
  rescue
    _ ->
      {:error,
       "#{url} could not be downloaded, as this system has no certificates of authorities. " <>
         "Install them, on Linux usually with the package ca-certificates"}
  end

  defp request(url, ssl, proxy) do
    options = ssl ++ [timeout: 120_000, connect_timeout: 15_000, autoredirect: false]

    options =
      case proxy do
        %{auth: {user, password}} ->
          bytes = &:binary.bin_to_list/1
          [{:proxy_auth, {bytes.(user), bytes.(password)}} | options]

        _ ->
          options
      end

    request = {String.to_charlist(url), []}
    :httpc.request(:get, request, options, [body_format: :binary], profile(url, proxy))
  end

  # Settings for a proxy belong to a profile of `:httpc`. That of others stays as it is. Each kind of
  # address has its own, as modules that compile at the same time can need both.
  defp profile(_, nil), do: :default

  defp profile(url, %{address: {host, port}}) do
    {profile, option} =
      if url =~ ~r/\Ahttps:/,
        do: {:hemoplague_https, :https_proxy},
        else: {:hemoplague_http, :proxy}

    # Another module may have started it.
    _ = :inets.start(:httpc, profile: profile)
    settings = [{option, {{String.to_charlist(host), port}, []}}, ipfamily: family(host)]
    :ok = :httpc.set_options(settings, profile)
    profile
  end

  # ---- For authors ----

  @doc "The content of the checksum file for the artifacts in a directory."
  def checksums_for(builds, directory) do
    entries =
      for build <- Enum.sort_by(builds, &inspect(&1.module)) do
        source = source_digest(build)

        files =
          directory
          |> Toolchain.wildcard("#{inspect(build.module)}-*-#{binary_part(source, 0, 16)}.nif")
          |> Enum.sort()
          |> Enum.map_join(",\n", &~s(      "#{Path.basename(&1)}": "#{sha256(File.read!(&1))}"))

        if files == "",
          do:
            Mix.raise(
              "#{directory} has no artifact of #{inspect(build.module)} for the present source"
            )

        ~s(  "#{inspect(build.module)}": {\n    "source": "#{source}",\n    "files": {\n#{files}\n    }\n  })
      end

    "{\n" <> Enum.join(entries, ",\n") <> "\n}\n"
  end

  defp sha256(data) do
    # Mix itself uses :crypto, but a project may not list it.
    Mix.ensure_application!(:crypto)
    :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower)
  end

  @doc "Builds by module, of all modules of the project that have the option `:precompiled`."
  def modules do
    for beam <- Toolchain.wildcard(Mix.Project.compile_path(), "*.beam"),
        module = beam |> Path.basename(".beam") |> String.to_atom(),
        Code.ensure_loaded?(module) and function_exported?(module, :__hemoplague__, 0),
        %{precompiled: url} = info when url != nil <- [module.__hemoplague__()],
        do: info
  end
end
