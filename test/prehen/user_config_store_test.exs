defmodule Prehen.UserConfigStoreTest do
  use ExUnit.Case, async: false

  alias Prehen.Home
  alias Prehen.Providers.CredentialStore
  alias Prehen.UserConfig
  alias Prehen.UserConfigStore

  setup do
    previous_prehen_home = System.get_env("PREHEN_HOME")

    prehen_home =
      Path.join(
        System.tmp_dir!(),
        "prehen_user_config_store_#{System.unique_integer([:positive])}"
      )

    System.put_env("PREHEN_HOME", prehen_home)
    File.mkdir_p!(prehen_home)

    on_exit(fn ->
      case previous_prehen_home do
        nil -> System.delete_env("PREHEN_HOME")
        value -> System.put_env("PREHEN_HOME", value)
      end

      File.rm_rf(prehen_home)
    end)

    %{prehen_home: prehen_home}
  end

  test "creates config.yaml when adding a custom provider to an empty home", %{
    prehen_home: prehen_home
  } do
    assert {:ok, result} =
             UserConfigStore.upsert_openai_compatible_provider(prehen_home, %{
               name: "acme-openai",
               base_url: "https://llm.acme.test/v1",
               api_key: "sk-acme"
             })

    assert result.provider.name == "acme-openai"
    assert result.provider.auth_ref == "acme-openai"
    assert result.provider.status == "configured"
    assert result.overwritten == false
    assert is_nil(result.cleared_auth_ref)

    assert {:ok, config} = UserConfig.load()
    assert config.providers["acme-openai"]["adapter"] == "openai_compatible"
    assert config.providers["acme-openai"]["base_url"] == "https://llm.acme.test/v1"
    assert config.providers["acme-openai"]["auth_ref"] == "acme-openai"

    assert {:ok, %{type: "api_key", api_key: "sk-acme"}} =
             CredentialStore.fetch(prehen_home, "acme-openai")
  end

  test "overwrites an existing custom provider and clears the previous credential association", %{
    prehen_home: prehen_home
  } do
    File.write!(Home.config_path(), """
    profiles:
      - id: coder
        label: Coder
        implementation:
          name: builtin_agent
          opts: {}
        default_provider: acme-openai
        default_model: gpt-4.1-mini
    providers:
      acme-openai:
        adapter: openai_compatible
        base_url: https://old.acme.test/v1
        auth_ref: legacy-acme
    llm_routes: {}
    channels: {}
    mounts: {}
    """)

    assert :ok =
             CredentialStore.put(prehen_home, "legacy-acme", %{
               type: "api_key",
               api_key: "sk-legacy"
             })

    assert {:ok, result} =
             UserConfigStore.upsert_openai_compatible_provider(prehen_home, %{
               name: "acme-openai",
               base_url: "https://new.acme.test/v1",
               api_key: "sk-new"
             })

    assert result.provider.name == "acme-openai"
    assert result.provider.base_url == "https://new.acme.test/v1"
    assert result.provider.auth_ref == "acme-openai"
    assert result.overwritten == true
    assert result.cleared_auth_ref == "legacy-acme"

    assert {:ok, config} = UserConfig.load()
    assert config.providers["acme-openai"]["base_url"] == "https://new.acme.test/v1"
    assert config.providers["acme-openai"]["auth_ref"] == "acme-openai"
    assert {:error, :not_found} = CredentialStore.fetch(prehen_home, "legacy-acme")

    assert {:ok, %{type: "api_key", api_key: "sk-new"}} =
             CredentialStore.fetch(prehen_home, "acme-openai")
  end
end
