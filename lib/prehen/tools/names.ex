defmodule Prehen.Tools.Names do
  @moduledoc false

  @all [
    "fs_edit",
    "fs_find",
    "fs_grep",
    "fs_ls",
    "fs_read",
    "fs_write",
    "skills_load",
    "skills_search"
  ]

  def all, do: @all
  def fs_edit, do: "fs_edit"
  def fs_find, do: "fs_find"
  def fs_grep, do: "fs_grep"
  def fs_ls, do: "fs_ls"
  def fs_read, do: "fs_read"
  def fs_write, do: "fs_write"
  def skills_load, do: "skills_load"
  def skills_search, do: "skills_search"
end
