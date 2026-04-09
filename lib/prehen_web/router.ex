defmodule PrehenWeb.Router do
  use Phoenix.Router

  import Phoenix.Controller

  pipeline :browser do
    plug(:accepts, ["html"])
  end

  pipeline :api do
    plug(:accepts, ["json"])
  end

  scope "/", PrehenWeb do
    pipe_through(:browser)

    get("/", RootController, :show)
    get("/app", InboxPageController, :show)
  end

  scope "/", PrehenWeb do
    get("/mcp/v1", MCPController, :stream)
  end

  scope "/", PrehenWeb do
    pipe_through(:api)

    get("/healthz", OpsController, :healthz)
    get("/version", OpsController, :version)
    get("/auth/providers/:provider/start", ProviderAuthController, :start)
    get("/auth/providers/:provider/callback", ProviderAuthController, :callback)
    get("/auth/providers/:provider/status", ProviderAuthController, :status)
    post("/auth/providers/:provider/disconnect", ProviderAuthController, :disconnect)
    post("/mcp/v1", MCPController, :handle)
  end

  scope "/llm/openai/v1", PrehenWeb do
    post("/chat/completions", LLMOpenAIController, :create_chat_completion)
    post("/responses", LLMOpenAIController, :create_response)
  end

  scope "/api", PrehenWeb do
    pipe_through(:api)

    get("/agents", AgentController, :index)
    post("/providers", ProviderController, :create)
    get("/providers", ProviderController, :index)
    put("/providers/:provider/credentials", ProviderController, :put_credentials)

    get("/sessions", InboxController, :index)
    post("/sessions", InboxController, :create)
    get("/sessions/:id", InboxController, :show)
    get("/sessions/:id/history", InboxController, :history)
    delete("/sessions/:id", InboxController, :delete)
    post("/sessions/:id/messages", SessionController, :create_message)
  end
end
