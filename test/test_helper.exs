defmodule PrehenWeb.ChannelCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      use ExUnit.Case, async: false
      import Phoenix.ChannelTest

      @endpoint PrehenWeb.Endpoint
    end
  end
end

Code.require_file("support/builtin_agent_fixture.ex", __DIR__)

prehen_home =
  Path.join(
    System.tmp_dir!(),
    "prehen_test_home_#{System.unique_integer([:positive, :monotonic])}"
  )

File.mkdir_p!(prehen_home)
System.put_env("PREHEN_HOME", prehen_home)

ExUnit.start()
