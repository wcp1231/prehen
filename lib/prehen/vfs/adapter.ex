defmodule Prehen.VFS.Adapter do
  @moduledoc false

  @callback list(map(), map()) :: {:ok, map()} | {:error, atom()}
  @callback find(map(), map()) :: {:ok, map()} | {:error, atom()}
  @callback grep(map(), map()) :: {:ok, map()} | {:error, atom()}
  @callback read_text(map(), map()) :: {:ok, map()} | {:error, atom()}
  @callback write_text(map(), map()) :: {:ok, map()} | {:error, atom()}
  @callback edit_text(map(), map()) :: {:ok, map()} | {:error, atom()}
end
