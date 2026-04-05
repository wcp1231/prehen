defmodule Prehen.Home do
  @moduledoc false

  @default_dir ".prehen"
  @profiles_dir "profiles"

  @spec root() :: String.t()
  def root do
    System.get_env("PREHEN_HOME") || Path.join(System.user_home!(), @default_dir)
  end

  @spec config_path() :: String.t()
  def config_path, do: path("config.yaml")

  @spec profiles_root() :: String.t()
  def profiles_root, do: path(@profiles_dir)

  @spec path(String.t() | [String.t()]) :: String.t()
  def path(relative_path) when is_binary(relative_path), do: Path.join(root(), relative_path)
  def path(relative_path) when is_list(relative_path), do: Path.join([root() | relative_path])

  @spec ensure_layout() :: :ok | {:error, term()}
  def ensure_layout do
    with :ok <- ensure_dir(root()),
         :ok <- ensure_dir(profiles_root()) do
      :ok
    end
  end

  defp ensure_dir(path) do
    case File.mkdir_p(path) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
