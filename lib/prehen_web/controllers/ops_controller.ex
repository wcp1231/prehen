defmodule PrehenWeb.OpsController do
  use Phoenix.Controller, formats: [:json]

  def healthz(conn, _params) do
    json(conn, %{"status" => "ok"})
  end

  def version(conn, _params) do
    json(conn, %{
      "app" => "prehen",
      "version" => to_string(Application.spec(:prehen, :vsn))
    })
  end
end
