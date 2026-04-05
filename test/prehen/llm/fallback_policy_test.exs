defmodule Prehen.LLM.FallbackPolicyTest do
  use ExUnit.Case, async: true

  alias Prehen.LLM.FallbackPolicy

  test "allows fallback for provider availability failures" do
    assert FallbackPolicy.retryable?({:upstream_http_error, 429})
    assert FallbackPolicy.retryable?(:timeout)
    assert FallbackPolicy.retryable?(:quota_exhausted)
    assert FallbackPolicy.retryable?(:auth_invalid)
  end

  test "does not allow fallback for request construction bugs" do
    refute FallbackPolicy.retryable?(:invalid_request)
    refute FallbackPolicy.retryable?(:tool_arguments_invalid)
    refute FallbackPolicy.retryable?(:content_policy_refusal)
  end
end
