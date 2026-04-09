defmodule Prehen.Agents.Implementation do
  @moduledoc false

  @enforce_keys [:name]
  defstruct [
    :name,
    :module,
    :transport,
    :command,
    :wrapper,
    args: [],
    env: %{},
    opts: %{}
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          module: module() | nil,
          transport: atom() | nil,
          command: String.t() | nil,
          wrapper: module() | atom() | nil,
          args: [String.t()],
          env: map(),
          opts: map()
        }
end
