defmodule PrehenWeb.RootController do
  use Phoenix.Controller, formats: [:html]

  def show(conn, _params) do
    redirect(conn, to: "/app")
  end
end
