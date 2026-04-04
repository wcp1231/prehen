defmodule Prehen.VFS do
  @moduledoc false

  alias Prehen.VFS.Adapters.Local
  alias Prehen.VFS.Mount
  alias Prehen.VFS.MountTable

  @spec list(MountTable.t(), map()) :: {:ok, map()} | {:error, term()}
  def list(table, args), do: dispatch(table, args, :list)

  @spec find(MountTable.t(), map()) :: {:ok, map()} | {:error, term()}
  def find(table, args), do: dispatch(table, args, :find)

  @spec grep(MountTable.t(), map()) :: {:ok, map()} | {:error, term()}
  def grep(table, args), do: dispatch(table, args, :grep)

  @spec read_text(MountTable.t(), map()) :: {:ok, map()} | {:error, term()}
  def read_text(table, args), do: dispatch(table, args, :read_text)

  @spec adapter_for(Mount.t()) :: module() | :adapter_not_implemented
  def adapter_for(%Mount{type: :local}), do: Local
  def adapter_for(_mount), do: :adapter_not_implemented

  @spec ensure_supported(module() | :adapter_not_implemented) ::
          :ok | {:error, :adapter_not_implemented}
  def ensure_supported(:adapter_not_implemented), do: {:error, :adapter_not_implemented}
  def ensure_supported(_adapter), do: :ok

  defp dispatch(%MountTable{} = table, args, operation) when is_map(args) do
    path = Map.get(args, "path", "/workspace")

    with {:ok, mount, suffix} <- MountTable.resolve_path(table, path),
         adapter <- adapter_for(mount),
         :ok <- ensure_supported(adapter) do
      apply(adapter, operation, [%{mount: mount, relative_path: suffix}, args])
    end
  end

  defp dispatch(_table, _args, _operation), do: {:error, :invalid_args}
end
