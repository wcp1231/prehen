defmodule Prehen.VFS.LayoutTest do
  use ExUnit.Case, async: true

  alias Prehen.VFS.Layout

  test "default session layout keeps canonical paths separate from shell aliases" do
    layout = Layout.build("coder")

    assert layout.cwd == "/workspace"
    assert layout.home == "/home/user"
    assert layout.tmp_dir == "/tmp"
    assert layout.aliases["/home/user"] == "/workspace"
    assert map_size(layout.aliases) == 1
  end

  test "layout is independent of the profile name" do
    assert Layout.build("coder") == Layout.build("reviewer")
  end
end
