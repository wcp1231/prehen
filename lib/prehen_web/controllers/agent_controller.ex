defmodule PrehenWeb.AgentController do
  use Phoenix.Controller, formats: [:json]

  alias Prehen.Agents.Profile
  alias Prehen.Agents.Registry

  def index(conn, _params) do
    profiles = Registry.all()
    default_agent = profiles |> List.first() |> then(&if &1, do: &1.name, else: nil)

    agents =
      profiles
      |> Enum.map(fn profile ->
        {provider, model} = profile_default_llm(profile)

        %{
          agent: profile.name,
          name: Profile.display_name(profile),
          default: profile.name == default_agent,
          provider: provider,
          model: model
        }
        |> maybe_put_description(Profile.description(profile))
      end)
      |> Enum.sort_by(& &1.agent)

    json(conn, %{agents: agents})
  end

  defp maybe_put_description(agent, nil), do: agent
  defp maybe_put_description(agent, description), do: Map.put(agent, :description, description)

  defp profile_default_llm(%Profile{} = profile) do
    default_llm = profile.default_llm || %{}

    provider =
      profile.default_provider ||
        Map.get(default_llm, :provider) ||
        Map.get(default_llm, "provider")

    model =
      profile.default_model ||
        Map.get(default_llm, :model) ||
        Map.get(default_llm, "model")

    {provider, model}
  end
end
