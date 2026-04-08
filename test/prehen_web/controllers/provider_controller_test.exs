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
    conn = get(conn, "/api/providers")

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
      put(conn, "/api/providers/openai/credentials", %{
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
      put(conn, "/api/providers/acme-openai/credentials", %{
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

  test "creates a custom provider and persists it into config.yaml", %{
    conn: conn,
    prehen_home: prehen_home
  } do
    conn =
      post(conn, "/api/providers", %{
        "name" => "moonshot",
        "base_url" => "https://moonshot.example/v1",
        "api_key" => "sk-moonshot"
      })

    assert %{
             "provider" => %{
               "name" => "moonshot",
               "adapter" => "openai_compatible",
               "base_url" => "https://moonshot.example/v1",
               "auth_ref" => "moonshot",
               "status" => "configured"
             },
             "overwritten" => false,
             "cleared_auth_ref" => nil
           } = json_response(conn, 200)

    assert {:ok, body} = File.read(Path.join(prehen_home, "config.yaml"))
    assert body =~ "moonshot:"
    assert body =~ "https://moonshot.example/v1"

    conn = get(build_conn(), "/api/providers")
    assert %{"providers" => providers} = json_response(conn, 200)
    assert Enum.any?(providers, &(&1["name"] == "moonshot" and &1["status"] == "configured"))
  end

  test "overwriting a custom provider clears the old credential association", %{
    conn: conn,
    prehen_home: prehen_home
  } do
    File.write!(Path.join(prehen_home, "config.yaml"), """
    providers:
      moonshot:
        adapter: openai_compatible
        base_url: https://old.moonshot.example/v1
        auth_ref: legacy-moonshot
    profiles: []
    llm_routes: {}
    channels: {}
    mounts: {}
    runtimes: {}
    """)

    File.mkdir_p!(Path.join([prehen_home, "providers", "legacy-moonshot"]))

    File.write!(
      Path.join([prehen_home, "providers", "legacy-moonshot", "credentials.json"]),
      Jason.encode!(%{type: "api_key", api_key: "sk-legacy"})
    )

    conn =
      post(conn, "/api/providers", %{
        "name" => "moonshot",
        "base_url" => "https://new.moonshot.example/v1",
        "api_key" => "sk-new"
      })

    assert %{
             "provider" => %{
               "name" => "moonshot",
               "auth_ref" => "moonshot",
               "status" => "configured"
             },
             "overwritten" => true,
             "cleared_auth_ref" => "legacy-moonshot"
           } = json_response(conn, 200)

    refute File.exists?(
             Path.join([prehen_home, "providers", "legacy-moonshot", "credentials.json"])
           )

    assert File.exists?(Path.join([prehen_home, "providers", "moonshot", "credentials.json"]))
  end
end
