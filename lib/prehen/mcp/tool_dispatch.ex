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
      case dispatch_tool(context, name, normalize_arguments(Map.get(params, "arguments", %{}))) do
        {:ok, result} -> {:ok, wrap_tool_result(name, result)}
        {:error, reason} -> {:error, reason}
      end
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

  defp dispatch_tool(context, name, args) when name == @skills_search,
    do: Skills.search(context, args)

  defp dispatch_tool(context, name, args) when name == @skills_load,
    do: Skills.load(context, args)

  defp dispatch_tool(_context, _name, _args), do: {:error, :method_not_found}

  defp normalize_arguments(nil), do: %{}
  defp normalize_arguments(arguments), do: arguments

  defp wrap_tool_result(name, result) when is_map(result) do
    Map.merge(result, %{
      "content" => [%{"type" => "text", "text" => tool_result_text(name, result)}],
      "structuredContent" => result,
      "isError" => false
    })
  end

  defp tool_result_text(name, %{"content" => content})
       when name == @fs_read and is_binary(content),
       do: content

  defp tool_result_text(name, %{"body" => body}) when name == @skills_load and is_binary(body),
    do: body

  defp tool_result_text(name, %{"entries" => entries}) when name == @fs_ls and is_list(entries) do
    entries
    |> Enum.map(fn entry ->
      kind = Map.get(entry, "kind", "file")
      suffix = if kind == "dir", do: "/", else: ""
      "#{kind}: #{Map.get(entry, "name", "")}#{suffix}"
    end)
    |> Enum.join("\n")
  end

  defp tool_result_text(name, %{"paths" => paths}) when name == @fs_find and is_list(paths),
    do: Enum.join(paths, "\n")

  defp tool_result_text(name, %{"matches" => matches})
       when name == @fs_grep and is_list(matches) do
    matches
    |> Enum.map(fn match -> "#{Map.get(match, "path", "")}:#{Map.get(match, "line", "")}" end)
    |> Enum.join("\n")
  end

  defp tool_result_text(name, %{"skills" => skills})
       when name == @skills_search and is_list(skills) do
    case skills do
      [] ->
        "No skills found."

      _ ->
        skills
        |> Enum.map(fn skill ->
          summary = Map.get(skill, "summary", "")
          "#{Map.get(skill, "id", "")}: #{Map.get(skill, "name", "")}#{summary_suffix(summary)}"
        end)
        |> Enum.join("\n")
    end
  end

  defp tool_result_text(name, %{"path" => path, "bytes_written" => bytes})
       when name in [@fs_write, @fs_edit] and is_binary(path) and is_integer(bytes) do
    "path=#{path}\nbytes_written=#{bytes}"
  end

  defp tool_result_text(_name, result), do: Jason.encode!(result)

  defp available_tools(context) do
    tools()
    |> Enum.filter(fn %{"name" => name} -> tool_allowed?(context, name) end)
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

  defp tool_definition(name, description, input_schema) do
    %{
      "name" => name,
      "description" => description,
      "inputSchema" => input_schema
    }
  end

  defp fs_ls_schema do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string", "description" => "Virtual path to list"}
      }
    }
  end

  defp fs_read_schema do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string", "description" => "Virtual file path to read"}
      }
    }
  end

  defp fs_find_schema do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string", "description" => "Virtual root path to search"},
        "pattern" => %{"type" => "string", "description" => "Glob pattern to match"}
      },
      "required" => ["pattern"]
    }
  end

  defp fs_grep_schema do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string", "description" => "Virtual root path to search"},
        "pattern" => %{"type" => "string", "description" => "Substring to search for"}
      },
      "required" => ["pattern"]
    }
  end

  defp fs_write_schema do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string", "description" => "Virtual file path to write"},
        "content" => %{"type" => "string", "description" => "Full file contents"}
      },
      "required" => ["path", "content"]
    }
  end

  defp fs_edit_schema do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string", "description" => "Virtual file path to edit"},
        "oldText" => %{"type" => "string", "description" => "Exact text to replace"},
        "newText" => %{"type" => "string", "description" => "Replacement text"}
      },
      "required" => ["path", "newText"]
    }
  end

  defp skills_search_schema do
    %{
      "type" => "object",
      "properties" => %{
        "query" => %{"type" => "string", "description" => "Search query"}
      }
    }
  end

  defp skills_load_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "string", "description" => "Skill id from skills_search"}
      },
      "required" => ["id"]
    }
  end

  defp summary_suffix(""), do: ""
  defp summary_suffix(summary), do: " - #{summary}"

  defp tools do
    [
      tool_definition(@fs_edit, "Edit a file through the VFS", fs_edit_schema()),
      tool_definition(@fs_find, "Find files through the VFS", fs_find_schema()),
      tool_definition(@fs_grep, "Search file contents through the VFS", fs_grep_schema()),
      tool_definition(@fs_ls, "List directory entries through the VFS", fs_ls_schema()),
      tool_definition(@fs_read, "Read a file through the VFS", fs_read_schema()),
      tool_definition(@fs_write, "Write a file through the VFS", fs_write_schema()),
      tool_definition(@skills_search, "Search visible skills", skills_search_schema()),
      tool_definition(@skills_load, "Load one visible skill", skills_load_schema())
    ]
  end
end
