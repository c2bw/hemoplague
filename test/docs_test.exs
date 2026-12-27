defmodule Hemoplague.DocsTest do
  # Builds the modules that the documentation shows, and runs its examples as doctests.
  use ExUnit.Case, async: true

  root = "tmp/docs"
  File.rm_rf!(root)

  for file <- ["README.md", "guides/getting_started.md", "guides/types.md"] do
    @external_resource file
    text = File.read!(file)

    # Blocks of files start with a comment that names the file.
    for [_, path, code] <- Regex.scan(~r"```blood\n// (\S+)\n(.*?)```"s, text) do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), "// #{path}\n" <> code)
    end

    for [_, path, code] <- Regex.scan(~r"```elixir\n# (lib/\S+)\n(.*?)```"s, text) do
      code
      |> String.replace("source: \"native/", "source: \"#{root}/native/")
      |> Code.compile_string(path)
    end
  end

  # The sources are in a temporary directory here, so its name is part of trap messages.
  readme = "tmp/docs/README.md"

  File.write!(
    readme,
    String.replace(
      File.read!("README.md"),
      "at native/math.blood",
      "at #{root}/native/math.blood"
    )
  )

  doctest_file(readme)
  doctest_file("guides/getting_started.md")
  doctest_file("guides/types.md")

  test "the documentation names the supported Blood versions" do
    for version <- Hemoplague.Toolchain.supported_blood(),
        file <- ["README.md", "guides/architecture.md", "CHANGELOG.md"] do
      assert File.read!(file) =~ version
    end
  end
end
