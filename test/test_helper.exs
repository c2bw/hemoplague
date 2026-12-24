# Hides the "Compiling Blood for ..." lines of the modules that tests compile.
Mix.shell(Mix.Shell.Quiet)
ExUnit.start(exclude: if(match?({:unix, :linux}, :os.type()), do: [], else: [:linux]))
