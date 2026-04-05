defmodule Prehen.MCP.Tools.FS do
  @moduledoc false

  alias Prehen.VFS

  @spec list(map(), map()) :: {:ok, map()} | {:error, :method_not_found | :not_found}
  def list(context, args), do: dispatch(context, args, :list)

  @spec read(map(), map()) :: {:ok, map()} | {:error, :method_not_found | :not_found}
  def read(context, args), do: dispatch(context, args, :read_text)

  @spec find(map(), map()) :: {:ok, map()} | {:error, :method_not_found | :not_found}
  def find(context, args), do: dispatch(context, args, :find)

  @spec grep(map(), map()) :: {:ok, map()} | {:error, :method_not_found | :not_found}
  def grep(context, args), do: dispatch(context, args, :grep)

  @spec write(map(), map()) :: {:ok, map()} | {:error, :method_not_found | :not_found}
  def write(context, args), do: dispatch(context, args, :write_text)

  @spec edit(map(), map()) :: {:ok, map()} | {:error, :method_not_found | :not_found}
  def edit(context, args), do: dispatch(context, args, :edit_text)

  defp dispatch(context, args, operation) when is_map(context) and is_map(args) do
    case mount_table(context) do
      nil ->
        {:error, :not_found}

      table ->
        case apply(VFS, operation, [table, args]) do
          {:ok, result} -> {:ok, stringify_keys(result)}
          {:error, _reason} -> {:error, :not_found}
        end
    end
  end

  defp dispatch(_context, _args, _operation), do: {:error, :not_found}

  defp mount_table(context) do
    Map.get(context, :mount_table) || Map.get(context, "mount_table")
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      {to_string(key), value}
    end)
  end

  defp stringify_keys(other), do: other
end
