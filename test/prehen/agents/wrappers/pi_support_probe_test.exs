defmodule Prehen.Agents.Wrappers.PiSupportProbeTest do
  use ExUnit.Case, async: false

  alias Prehen.Agents.Wrappers.PiSupportProbe

  test "classifies cli argument rejection as cli_contract_mismatch" do
    assert {:error,
            %{
              reason: :cli_contract_mismatch,
              phase: :support_probe,
              stderr_excerpt: excerpt
            }} =
             PiSupportProbe.classify_exit(
               2,
               "",
               "error: unexpected argument '--mode' found\n"
             )

    assert excerpt =~ "unexpected argument '--mode' found"
  end

  test "classifies missing session header as protocol_header_invalid" do
    assert {:error, %{reason: :protocol_header_invalid, phase: :stdout_header}} =
             PiSupportProbe.classify_stdout_failure(:invalid_header, "", "{\"type\":\"agent_start\"}\n")
  end

  test "classifies invalid events as protocol_event_invalid" do
    assert {:error,
            %{
              reason: :protocol_event_invalid,
              phase: :stdout_events,
              stdout_excerpt: excerpt
            }} =
             PiSupportProbe.classify_stdout_failure(:invalid_event, "", "{\"foo\":\"bar\"}\n")

    assert excerpt =~ "\"foo\":\"bar\""
  end

  test "classifies support probe timeouts with structured excerpts" do
    run_launch = %{command: "pi", args: [], env: %{}}

    assert {:error,
            %{
              reason: :probe_timeout,
              phase: :support_probe,
              stdout_excerpt: "{\"type\":\"session\"}",
              stderr_excerpt: "waiting"
            }} =
             PiSupportProbe.run(run_launch, fn ^run_launch ->
               {:error, {:timeout, "{\"type\":\"session\"}\n", "waiting\n"}}
             end)
  end

  test "classifies unknown protocol failures with a stable fallback" do
    assert {:error,
            %{
              reason: :protocol_failure,
              phase: :stdout_protocol,
              detail: "unexpected protocol failure: :surprise"
            }} =
             PiSupportProbe.classify_stdout_failure(:surprise, "stderr", "stdout")
  end

  test "passes through raw probe launch errors for preflight classification" do
    run_launch = %{command: "pi", args: [], env: %{}}

    assert {:error, :relay_script_missing} =
             PiSupportProbe.run(run_launch, fn ^run_launch ->
               {:error, :relay_script_missing}
             end)
  end
end
