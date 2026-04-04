defmodule Prehen.VFS.Layout do
  @moduledoc false

  defstruct [:cwd, :home, :tmp_dir, aliases: %{}]

  @type t :: %__MODULE__{
          cwd: String.t(),
          home: String.t(),
          tmp_dir: String.t(),
          aliases: map()
        }

  @spec build(term()) :: t()
  def build(_profile_name) do
    %__MODULE__{
      cwd: "/workspace",
      home: "/home/user",
      tmp_dir: "/tmp",
      aliases: %{
        "/home/user" => "/workspace"
      }
    }
  end
end
