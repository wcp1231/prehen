defmodule Prehen.Agents.Implementation do
  @moduledoc false

  @enforce_keys [:name]
  defstruct [
    :name,
    :module,
    :runtime_id,
    :transport,
    :wrapper,
    :command,
    args: [],
    env: %{},
    opts: %{}
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          module: module() | nil,
          runtime_id: String.t() | nil,
          transport: :stdio | :nif,
          wrapper: atom(),
          command: String.t() | nil,
          args: [String.t()],
          env: map(),
          opts: map()
        }
end
