defmodule PrehenWeb.ProviderControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  @endpoint PrehenWeb.Endpoint

  setup do
    previous_prehen_home = System.get_env("PREHEN_HOME")

    prehen_home =
      Path.join(
        System.tmp_dir!(),
        "prehen_provider_controller_#{System.unique_integer([:positive])}"
      )

    System.put_env("PREHEN_HOME", prehen_home)
    File.mkdir_p!(prehen_home)

    File.write!(Path.join(prehen_home, "config.yaml"), """
    providers:
      acme-openai:
        adapter: openai_compatible
        base_url: https://llm.acme.test/v1
      openai:
        adapter: openai_compatible
        base_url: https://api.openai.com/v1
        auth_ref: openai
    profiles: []
    llm_routes: {}
    channels: {}
    mounts: {}
    runtimes: {}
    """)

    on_exit(fn ->
      case previous_prehen_home do
        nil -> System.delete_env("PREHEN_HOME")
        value -> System.put_env("PREHEN_HOME", value)
      end

      File.rm_rf(prehen_home)
    end)

    %{conn: build_conn(), prehen_home: prehen_home}
  end

  test "lists configured providers with credential status", %{conn: conn} do
    conn = get(conn, "/providers")

    assert %{"providers" => providers} = json_response(conn, 200)

    assert Enum.find(providers, &(&1["name"] == "acme-openai")) == %{
             "name" => "acme-openai",
             "adapter" => "openai_compatible",
             "base_url" => "https://llm.acme.test/v1",
             "auth_ref" => "acme-openai",
             "status" => "missing"
           }

    assert Enum.find(providers, &(&1["name"] == "openai")) == %{
             "name" => "openai",
             "adapter" => "openai_compatible",
             "base_url" => "https://api.openai.com/v1",
             "auth_ref" => "openai",
             "status" => "missing"
           }
  end

  test "stores api key credentials", %{conn: conn, prehen_home: prehen_home} do
    conn =
      put(conn, "/providers/openai/credentials", %{
        "type" => "api_key",
        "api_key" => "sk-test"
      })

    assert %{"provider" => %{"name" => "openai", "status" => "configured"}} =
             json_response(conn, 200)

    assert {:ok, body} =
             File.read(Path.join([prehen_home, "providers", "openai", "credentials.json"]))

    assert body =~ "\"api_key\":\"sk-test\""
  end

  test "stores api key credentials for a custom provider that omits auth_ref", %{
    conn: conn,
    prehen_home: prehen_home
  } do
    conn =
      put(conn, "/providers/acme-openai/credentials", %{
        "type" => "api_key",
        "api_key" => "sk-acme"
      })

    assert %{
             "provider" => %{
               "name" => "acme-openai",
               "auth_ref" => "acme-openai",
               "status" => "configured"
             }
           } = json_response(conn, 200)

    assert {:ok, body} =
             File.read(Path.join([prehen_home, "providers", "acme-openai", "credentials.json"]))

    assert body =~ "\"api_key\":\"sk-acme\""
  end
end
