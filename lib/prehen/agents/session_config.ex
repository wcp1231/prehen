defmodule Prehen.Agents.SessionConfig do
  @moduledoc false

  @enforce_keys [:profile_name, :provider, :model, :prompt_profile]
  defstruct [
    :profile_name,
    :provider,
    :model,
    :llm_route,
    :runtime_id,
    :transport_id,
    :prompt_profile,
    :workspace_policy,
    :implementation,
    :mount_table,
    :cwd,
    :home,
    :tmp_dir,
    :workspace,
    :profile_dir,
    :system_prompt,
    :session_id,
    :session_dir
  ]

  @type t :: %__MODULE__{
          profile_name: String.t(),
          provider: String.t(),
          model: String.t(),
          llm_route: String.t() | nil,
          runtime_id: String.t() | nil,
          transport_id: atom() | String.t() | nil,
          prompt_profile: String.t(),
          workspace_policy: map() | nil,
          implementation: module() | struct() | map() | nil,
          mount_table: map() | struct() | nil,
          cwd: String.t() | nil,
          home: String.t() | nil,
          tmp_dir: String.t() | nil,
          workspace: String.t() | nil,
          profile_dir: String.t() | nil,
          system_prompt: String.t() | nil,
          session_id: String.t() | nil,
          session_dir: String.t() | nil
        }
end
