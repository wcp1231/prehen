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

  @spec write_text(MountTable.t(), map()) :: {:ok, map()} | {:error, term()}
  def write_text(table, args), do: dispatch_mutating(table, args, :write_text)

  @spec edit_text(MountTable.t(), map()) :: {:ok, map()} | {:error, term()}
  def edit_text(table, args), do: dispatch_mutating(table, args, :edit_text)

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

  defp dispatch_mutating(%MountTable{} = table, %{"path" => path} = args, operation)
       when is_binary(path) do
    with {:ok, mount, suffix} <- MountTable.resolve_path(table, path),
         :ok <- ensure_writable(mount),
         adapter <- adapter_for(mount),
         :ok <- ensure_supported(adapter) do
      apply(adapter, operation, [%{mount: mount, relative_path: suffix}, args])
    end
  end

  defp dispatch_mutating(_table, _args, _operation), do: {:error, :invalid_args}

  defp ensure_writable(%Mount{access: :read_write}), do: :ok
  defp ensure_writable(_mount), do: {:error, :read_only_mount}
end
