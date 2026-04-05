defmodule Prehen.Providers.CredentialStoreTest do
  use ExUnit.Case, async: true

  alias Prehen.Providers.CredentialStore

  test "writes and reads api_key credentials by auth_ref" do
    root =
      Path.join(System.tmp_dir!(), "prehen_provider_store_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)

    assert :ok = CredentialStore.put(root, "openai", %{type: "api_key", api_key: "sk-test"})
    assert {:ok, credential} = CredentialStore.fetch(root, "openai")
    assert credential.type == "api_key"
    assert credential.api_key == "sk-test"
  end

  test "returns unavailable when credentials are missing" do
    root =
      Path.join(
        System.tmp_dir!(),
        "prehen_provider_store_empty_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)

    assert {:error, :not_found} = CredentialStore.fetch(root, "openai")
  end
end
