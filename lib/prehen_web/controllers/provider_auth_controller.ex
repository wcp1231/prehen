defmodule PrehenWeb.ProviderAuthController do
  use Phoenix.Controller, formats: [:json]

  @message "provider auth routes are not implemented yet"

  def start(conn, params), do: not_implemented(conn, params)
  def callback(conn, params), do: not_implemented(conn, params)
  def status(conn, params), do: not_implemented(conn, params)
  def disconnect(conn, params), do: not_implemented(conn, params)

  defp not_implemented(conn, %{"provider" => provider}) do
    conn
    |> put_status(:not_implemented)
    |> json(%{
      "error" => %{
        "type" => "not_implemented",
        "provider" => provider,
        "message" => @message
      }
    })
  end
end
