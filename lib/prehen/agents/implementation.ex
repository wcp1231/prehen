defmodule Prehen.Agents.Implementation do
  @moduledoc false

  @enforce_keys [:name, :command, :args, :wrapper]
  defstruct [:name, :runtime_id, :transport, :wrapper, :command, args: [], env: %{}, opts: %{}]

  @type t :: %__MODULE__{
          name: String.t(),
          runtime_id: String.t() | nil,
          transport: :stdio | :nif,
          wrapper: atom(),
          command: String.t() | nil,
          args: [String.t()],
          env: map(),
          opts: map()
        }
end
