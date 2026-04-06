defmodule Prehen.LLM.ModelRefTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.ModelRef

  test "parses direct provider and model refs" do
    assert {:ok, {:provider_model, "openai", "gpt-4.1-mini"}} =
             ModelRef.parse("openai/gpt-4.1-mini")
  end

  test "parses route refs" do
    assert {:ok, {:route, "coder_default"}} = ModelRef.parse("prehen/coder_default")
  end

  test "rejects bare model ids" do
    assert {:error, :invalid_model_ref} = ModelRef.parse("gpt-4.1-mini")
    assert {:error, :invalid_model_ref} = ModelRef.parse("coder_default")
  end

  test "rejects malformed refs" do
    assert {:error, :invalid_model_ref} = ModelRef.parse("openai/")
    assert {:error, :invalid_model_ref} = ModelRef.parse("/gpt-4.1-mini")
    assert {:error, :invalid_model_ref} = ModelRef.parse("prehen/")
    assert {:error, :invalid_model_ref} = ModelRef.parse("openai/gpt-4.1/mini")
    assert {:error, :invalid_model_ref} = ModelRef.parse("prehen/coder/default")
  end
end
