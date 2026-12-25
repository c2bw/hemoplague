# Hides the "Compiling Blood for ..." lines of the modules that tests compile.
Mix.shell(Mix.Shell.Quiet)

# Keeps the packages of tests out of the user's cache. Blood refuses a cache inside a checkout.
packages = Path.join(System.tmp_dir!(), "hemoplague-packages-#{System.pid()}")
File.mkdir_p!(packages)
File.chmod!(packages, 0o700)
System.put_env("BLOOD_PKG_CACHE", packages)
ExUnit.after_suite(fn _ -> File.rm_rf!(packages) end)

ExUnit.start(exclude: if(match?({:unix, :linux}, :os.type()), do: [], else: [:linux]))
