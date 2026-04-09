defmodule Prehen.Agents.Implementation do
  @moduledoc false

  @enforce_keys [:name]
  defstruct [:name, :module, opts: %{}]

  @type t :: %__MODULE__{
          name: String.t(),
          module: module() | nil,
          opts: map()
        }
end
