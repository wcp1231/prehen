defmodule Prehen.MCP.ToolDispatch do
  @moduledoc false

  alias Prehen.MCP.Tools.FS
  alias Prehen.MCP.Tools.Skills
  alias Prehen.Tools.Names

  @fs_edit Names.fs_edit()
  @fs_find Names.fs_find()
  @fs_grep Names.fs_grep()
  @fs_ls Names.fs_ls()
  @fs_read Names.fs_read()
  @fs_write Names.fs_write()
  @skills_search Names.skills_search()
  @skills_load Names.skills_load()

  @tools [
    %{"name" => @fs_edit, "description" => "Edit a file through the VFS"},
    %{"name" => @fs_find, "description" => "Find files through the VFS"},
    %{"name" => @fs_grep, "description" => "Search file contents through the VFS"},
    %{"name" => @fs_ls, "description" => "List directory entries through the VFS"},
    %{"name" => @fs_read, "description" => "Read a file through the VFS"},
    %{"name" => @fs_write, "description" => "Write a file through the VFS"},
    %{"name" => @skills_search, "description" => "Search visible skills"},
    %{"name" => @skills_load, "description" => "Load one visible skill"}
  ]

  @spec call(map(), map()) :: {:ok, map()} | {:error, :method_not_found | :not_found}
  def call(_context, %{"method" => "initialize"}) do
    {:ok,
     %{
       "protocolVersion" => "2025-03-26",
       "capabilities" => %{"tools" => %{}},
       "serverInfo" => %{"name" => "prehen", "version" => "dev"}
     }}
  end

  def call(_context, %{"method" => "notifications/initialized"}) do
    {:ok, %{}}
  end

  def call(context, %{"method" => "tools/list"}) do
    {:ok, %{"tools" => available_tools(context)}}
  end

  def call(context, %{"method" => "tools/call", "params" => %{"name" => name} = params})
      when is_map(context) and is_binary(name) and name != "" do
    if tool_allowed?(context, name) do
      dispatch_tool(context, name, Map.get(params, "arguments", %{}))
    else
      {:error, :method_not_found}
    end
  end

  def call(_context, _payload), do: {:error, :method_not_found}

  defp dispatch_tool(context, name, args) when name == @fs_edit, do: FS.edit(context, args)
  defp dispatch_tool(context, name, args) when name == @fs_find, do: FS.find(context, args)
  defp dispatch_tool(context, name, args) when name == @fs_grep, do: FS.grep(context, args)
  defp dispatch_tool(context, name, args) when name == @fs_ls, do: FS.list(context, args)
  defp dispatch_tool(context, name, args) when name == @fs_read, do: FS.read(context, args)
  defp dispatch_tool(context, name, args) when name == @fs_write, do: FS.write(context, args)
  defp dispatch_tool(context, name, args) when name == @skills_search, do: Skills.search(context, args)
  defp dispatch_tool(context, name, args) when name == @skills_load, do: Skills.load(context, args)
  defp dispatch_tool(_context, _name, _args), do: {:error, :method_not_found}

  defp available_tools(context) do
    Enum.filter(@tools, fn %{"name" => name} -> tool_allowed?(context, name) end)
  end

  defp tool_allowed?(context, name) do
    case capabilities(context) do
      :all -> true
      allowed when is_list(allowed) -> name in allowed
    end
  end

  defp capabilities(context) when is_map(context) do
    Map.get(context, :capabilities) || Map.get(context, "capabilities") || :all
  end
end
