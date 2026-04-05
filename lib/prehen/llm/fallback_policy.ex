defmodule Prehen.LLM.FallbackPolicy do
  @moduledoc false

  def retryable?(:timeout), do: true
  def retryable?(:network_error), do: true
  def retryable?(:provider_unavailable), do: true
  def retryable?(:model_unavailable), do: true
  def retryable?(:quota_exhausted), do: true
  def retryable?(:auth_invalid), do: true

  def retryable?({:upstream_http_error, status})
      when status in [408, 409, 425, 429, 500, 502, 503, 504],
      do: true

  def retryable?(_reason), do: false
end
