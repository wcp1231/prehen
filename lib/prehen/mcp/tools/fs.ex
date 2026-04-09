defmodule Prehen.MCP.Tools.FS do
  @moduledoc false

  alias Prehen.Observability.TraceCollector
  alias Prehen.Tools.Names
  alias Prehen.VFS
  alias Prehen.VFS.MountTable

  @stable_errors [
    :not_found,
    :invalid_arguments,
    :invalid_path,
    :permission_denied,
    :read_only_mount,
    :unsupported_binary,
    :result_too_large,
    :adapter_not_implemented
  ]

  @spec list(map(), map()) :: {:ok, map()} | {:error, atom()}
  def list(context, args), do: dispatch(Names.fs_ls(), context, args, :list)

  @spec read(map(), map()) :: {:ok, map()} | {:error, atom()}
  def read(context, args), do: dispatch(Names.fs_read(), context, args, :read_text)

  @spec find(map(), map()) :: {:ok, map()} | {:error, atom()}
  def find(context, args), do: dispatch(Names.fs_find(), context, args, :find)

  @spec grep(map(), map()) :: {:ok, map()} | {:error, atom()}
  def grep(context, args), do: dispatch(Names.fs_grep(), context, args, :grep)

  @spec write(map(), map()) :: {:ok, map()} | {:error, atom()}
  def write(context, args), do: dispatch(Names.fs_write(), context, args, :write_text)

  @spec edit(map(), map()) :: {:ok, map()} | {:error, atom()}
  def edit(context, args), do: dispatch(Names.fs_edit(), context, args, :edit_text)

  defp dispatch(tool_name, context, args, operation) when is_map(context) and is_map(args) do
    table = mount_table(context)
    raw_virtual_path = default_virtual_path(args, operation)
    {virtual_path, mount} = audit_target(table, raw_virtual_path)

    result =
      case table do
        nil ->
          {:error, :not_found}

        table ->
          case apply(VFS, operation, [table, args]) do
            {:ok, result} -> {:ok, stringify_keys(result)}
            {:error, reason} -> {:error, normalize_error(reason)}
          end
      end

    audit(tool_name, context, virtual_path, mount, result)
    result
  end

  defp dispatch(_tool_name, _context, _args, _operation), do: {:error, :not_found}

  defp mount_table(context) do
    Map.get(context, :mount_table) || Map.get(context, "mount_table")
  end

  defp default_virtual_path(args, operation) do
    Map.get(args, "path") || Map.get(args, :path) || default_path_for(operation)
  end

  defp default_path_for(operation) when operation in [:list, :read_text, :find, :grep],
    do: "/workspace"

  defp default_path_for(_operation), do: nil

  defp audit_target(%MountTable{} = table, path) when is_binary(path) do
    case MountTable.resolve_path(table, path) do
      {:ok, mount, suffix} -> {canonical_virtual_path(mount, suffix), mount}
      {:error, _reason} -> {path, nil}
    end
  end

  defp audit_target(_table, path), do: {path, nil}

  defp canonical_virtual_path(mount, ""), do: mount.target
  defp canonical_virtual_path(mount, suffix), do: Path.join(mount.target, suffix)

  defp audit(tool_name, context, virtual_path, mount, result) do
    TraceCollector.record_sync(%{
      type: "mcp.fs.tool",
      session_id: session_id(context),
      profile_id: profile_id(context),
      tool_name: tool_name,
      virtual_path: virtual_path,
      mount_id: mount_id(mount),
      access_mode: access_mode(mount),
      result: audit_result(result),
      error: audit_error(result)
    })
  end

  defp session_id(context), do: Map.get(context, :session_id) || Map.get(context, "session_id")
  defp profile_id(context), do: Map.get(context, :profile_id) || Map.get(context, "profile_id")
  defp mount_id(nil), do: nil
  defp mount_id(mount), do: Map.get(mount, :id)
  defp access_mode(nil), do: nil
  defp access_mode(mount), do: mount |> Map.get(:access) |> normalize_access_mode()

  defp normalize_access_mode(access) when is_atom(access), do: Atom.to_string(access)
  defp normalize_access_mode(access) when is_binary(access), do: access
  defp normalize_access_mode(_access), do: nil

  defp audit_result({:ok, _result}), do: "ok"
  defp audit_result({:error, _reason}), do: "error"
  defp audit_result(_result), do: "error"

  defp audit_error({:error, reason}) when is_atom(reason), do: Atom.to_string(reason)
  defp audit_error({:error, reason}) when is_binary(reason), do: reason
  defp audit_error(_result), do: nil

  defp normalize_error(:invalid_args), do: :invalid_arguments
  defp normalize_error(:eacces), do: :permission_denied
  defp normalize_error(:eperm), do: :permission_denied
  defp normalize_error(:enoent), do: :not_found
  defp normalize_error(:enotdir), do: :not_found
  defp normalize_error(reason) when reason in @stable_errors, do: reason
  defp normalize_error(_reason), do: :not_found

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      {to_string(key), value}
    end)
  end

  defp stringify_keys(other), do: other
end
