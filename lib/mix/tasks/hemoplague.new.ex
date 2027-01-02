defmodule Mix.Tasks.Hemoplague.New do
  @shortdoc "Adds a module with Blood code to the project"
  @moduledoc """
  Adds a module with natives in Blood to the project.

      mix hemoplague.new MyApp.Native

  This creates `lib/my_app/native.ex` and `native/native.blood` with a first function. With
  `--inline`, the Blood code goes into the module instead. Existing files are never overwritten
  without asking.
  """
  use Mix.Task

  import Mix.Generator

  @impl true
  def run(args) do
    case OptionParser.parse!(args, strict: [inline: :boolean]) do
      {opts, [module]} -> generate(module, opts[:inline] == true)
      _ -> Mix.raise("Usage: mix hemoplague.new MODULE [--inline]")
    end
  end

  defp generate(module, inline?) do
    if not (module =~ ~r/\A[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*\z/) do
      Mix.raise("The module must be a name such as MyApp.Native, got: #{module}")
    end

    path = Macro.underscore(module)
    name = Hemoplague.Builder.namespace(module)
    source = "native/#{name}.blood"

    function = """
    /// Adds two integers.
    pub fn add(a: i64, b: i64) -> i64 { a + b }
    """

    if inline? do
      create_file("lib/#{path}.ex", """
      defmodule #{module} do
        use Hemoplague

        ~B\"""
      #{function |> String.trim_trailing() |> String.replace(~r/^/m, "  ")}
        \"""
      end
      """)
    else
      create_file("lib/#{path}.ex", """
      defmodule #{module} do
        use Hemoplague, source: "#{source}"
      end
      """)

      create_file(source, "namespace #{name}\n\n#{function}")
    end

    Mix.shell().info("\nTry it with `iex -S mix`:\n\n    #{module}.add(20, 22)\n")
  end
end
