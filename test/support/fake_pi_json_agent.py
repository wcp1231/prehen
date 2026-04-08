#!/usr/bin/env python3

import json
import os
import sys
import time


def emit(event):
    sys.stdout.write(json.dumps(event, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def encode(event):
    return json.dumps(event, separators=(",", ":"))


def emit_raw(line):
    sys.stdout.write(line)
    sys.stdout.flush()


def emit_stderr(line):
    sys.stderr.write(line)
    sys.stderr.flush()


def argv_turn_text():
    args = sys.argv[1:]
    filtered = []
    skip_next = False

    for arg in args:
        if skip_next:
            skip_next = False
            continue

        if arg in {
            "run",
            "--stdio-json",
            "--model",
            "--session-dir",
            "--session-id",
            "--workspace",
            "--system-prompt",
            "--mcp-url",
            "--mcp-token",
        }:
            skip_next = True
            continue

        if (
            arg.startswith("--stdio-json=")
            or arg.startswith("--model=")
            or arg.startswith("--session-dir=")
            or arg.startswith("--session-id=")
            or arg.startswith("--workspace=")
            or arg.startswith("--system-prompt=")
            or arg.startswith("--mcp-url=")
            or arg.startswith("--mcp-token=")
        ):
            continue

        filtered.append(arg)

    return " ".join(filtered) or os.environ.get("FAKE_PI_TURN_TEXT", "")


def read_stdin_message(mode):
    if mode == "wait_for_eof_before_header":
        raw = sys.stdin.read()
    else:
        raw = sys.stdin.readline()

    if raw == "":
        return {"raw": "", "message": None}

    stripped = raw.strip()

    if stripped == "":
        return {"raw": raw, "message": None}

    try:
        message = json.loads(stripped)
    except json.JSONDecodeError:
        message = None

    return {"raw": raw, "message": message}


def turn_text(stdin_message):
    message = stdin_message.get("message") or {}

    if message.get("type") == "message" and isinstance(message.get("text"), str):
        return message["text"]

    return argv_turn_text()


def option_value(name):
    args = sys.argv[1:]

    for index, arg in enumerate(args):
        if arg == name and index + 1 < len(args):
            return args[index + 1]

        prefix = f"{name}="

        if arg.startswith(prefix):
            return arg[len(prefix) :]

    return None


def write_exit_marker():
    marker = os.environ.get("FAKE_PI_EXIT_MARKER")

    if marker:
        with open(marker, "w", encoding="utf-8") as handle:
            handle.write("exited\n")


def write_launch_marker():
    marker = os.environ.get("FAKE_PI_LAUNCH_MARKER")

    if marker:
        with open(marker, "w", encoding="utf-8") as handle:
            handle.write("launched\n")


def write_launch_capture(stdin_message):
    capture_path = os.environ.get("FAKE_PI_CAPTURE_PATH")

    if not capture_path:
        return

    payload = {
        "cwd": os.getcwd(),
        "args": sys.argv[1:],
        "argv": sys.argv[1:],
        "stdin": stdin_message.get("raw", ""),
        "stdin_message": stdin_message.get("message"),
        "runtime_model_arg": option_value("--model"),
        "session_dir_arg": option_value("--session-dir"),
        "session_id_arg": option_value("--session-id"),
        "workspace_arg": option_value("--workspace"),
        "system_prompt_arg": option_value("--system-prompt"),
        "mcp_url_arg": option_value("--mcp-url"),
        "mcp_token_arg": option_value("--mcp-token"),
        "mcp_url_env": os.environ.get("PREHEN_MCP_URL"),
        "mcp_token_env": os.environ.get("PREHEN_MCP_TOKEN"),
        "prehen_api_key_env": os.environ.get("PREHEN_API_KEY"),
        "prehen_base_url_env": os.environ.get("PREHEN_BASE_URL"),
        "prehen_provider_env": os.environ.get("PREHEN_PROVIDER"),
        "prehen_model_env": os.environ.get("PREHEN_MODEL"),
        "prehen_prompt_profile_env": os.environ.get("PREHEN_PROMPT_PROFILE"),
        "prehen_workspace_env": os.environ.get("PREHEN_WORKSPACE"),
    }

    with open(capture_path, "w", encoding="utf-8") as handle:
        json.dump(payload, handle)


def emit_help_contract():
    contract = os.environ.get("FAKE_PI_HELP_CONTRACT", "none")

    if contract == "http_flags":
        sys.stdout.write("--mcp-url <url>\n--mcp-token <token>\n")
        sys.stdout.flush()
        return True

    if contract == "http_env":
        sys.stdout.write("PREHEN_MCP_URL\nPREHEN_MCP_TOKEN\n")
        sys.stdout.flush()
        return True

    if contract == "none":
        sys.stdout.write("--model <model>\n")
        sys.stdout.flush()
        return True

    return False


def main():
    mode = os.environ.get("FAKE_PI_MODE", "happy")

    if "--help" in sys.argv[1:]:
        emit_help_contract()
        return

    stdin_message = read_stdin_message(mode)
    assistant_text = f"echo:{turn_text(stdin_message)}"

    write_launch_marker()
    write_launch_capture(stdin_message)

    if mode == "invalid_header":
        emit({"type": "not_session", "version": 3, "id": "fake_pi_session"})
        return

    if mode == "delayed_nonzero":
        emit({"type": "session", "version": 3, "id": "fake_pi_session", "cwd": os.getcwd()})
        time.sleep(0.35)
        sys.exit(17)

    emit({"type": "session", "version": 3, "id": "fake_pi_session", "cwd": os.getcwd()})

    if mode == "nonzero_exit":
        sys.exit(17)

    if mode == "event_then_nonzero":
        emit({"type": "agent_start"})
        sys.exit(17)

    if mode == "unknown_event_then_nonzero":
        emit({"foo": "bar"})
        sys.exit(17)

    if mode == "auth_error_then_nonzero":
        emit_stderr("Error: No API key found for github-copilot.\n")
        emit_stderr("Use /login or set an API key environment variable.\n")
        sys.exit(17)

    if mode == "malformed_after_header":
        emit_raw("{not-json}\n")
        return

    if mode == "same_chunk_after_agent_end":
        emit_raw(
            "\n".join(
                [
                    encode({"type": "agent_start"}),
                    encode({"type": "turn_start"}),
                    encode(
                        {
                            "type": "message_update",
                            "message": {"role": "assistant", "content": []},
                            "assistantMessageEvent": {
                                "type": "text_delta",
                                "delta": assistant_text,
                            },
                        }
                    ),
                    encode(
                        {
                            "type": "message_end",
                            "message": {
                                "role": "assistant",
                                "content": [{"type": "text", "text": assistant_text}],
                            },
                        }
                    ),
                    encode(
                        {
                            "type": "turn_end",
                            "message": {
                                "role": "assistant",
                                "content": [{"type": "text", "text": assistant_text}],
                            },
                            "toolResults": [],
                        }
                    ),
                    encode(
                        {
                            "type": "agent_end",
                            "messages": [
                                {
                                    "role": "assistant",
                                    "content": [{"type": "text", "text": assistant_text}],
                                }
                            ],
                        }
                    ),
                    encode({"type": "post_agent_end_ping"}),
                    "",
                ]
            )
        )
        return

    if mode == "queue_update_and_compaction":
        assistant_text = "queued"

    emit({"type": "agent_start"})
    emit({"type": "turn_start"})

    if mode == "message_lifecycle":
        emit(
            {
                "type": "message_start",
                "message": {
                    "role": "user",
                    "content": [{"type": "text", "text": turn_text(stdin_message)}],
                },
            }
        )
        emit(
            {
                "type": "message_end",
                "message": {
                    "role": "user",
                    "content": [{"type": "text", "text": turn_text(stdin_message)}],
                },
            }
        )

    if mode == "queue_update_and_compaction":
        emit({"type": "queue_update", "steering": [], "followUp": []})
        emit({"type": "compaction_start", "reason": "threshold"})
        emit({"type": "compaction_end"})
        emit({"type": "auto_retry_start"})
        emit({"type": "auto_retry_end"})

    if mode == "support_probe_queue_update_and_compaction":
        emit({"type": "queue_update", "steering": [], "followUp": []})
        emit({"type": "compaction_start", "reason": "threshold"})
        emit({"type": "compaction_end"})
        emit({"type": "auto_retry_start"})
        emit({"type": "auto_retry_end"})
        time.sleep(0.35)
        sys.exit(17)

    if mode == "busy":
        time.sleep(1.5)

    if mode == "same_chunk_after_agent_end_invalid":
        emit_raw(
            "\n".join(
                [
                    encode(
                        {
                            "type": "message_update",
                            "message": {"role": "assistant", "content": []},
                            "assistantMessageEvent": {
                                "type": "text_delta",
                                "delta": assistant_text,
                            },
                        }
                    ),
                    encode(
                        {
                            "type": "message_end",
                            "message": {
                                "role": "assistant",
                                "content": [{"type": "text", "text": assistant_text}],
                            },
                        }
                    ),
                    encode(
                        {
                            "type": "turn_end",
                            "message": {
                                "role": "assistant",
                                "content": [{"type": "text", "text": assistant_text}],
                            },
                            "toolResults": [],
                        }
                    ),
                    encode(
                        {
                            "type": "agent_end",
                            "messages": [
                                {
                                    "role": "assistant",
                                    "content": [{"type": "text", "text": assistant_text}],
                                }
                            ],
                        }
                    ),
                    encode({"type": "post_agent_end_ping"}),
                    "",
                ]
            )
        )
        return

    emit(
        {
            "type": "message_update",
            "message": {"role": "assistant", "content": []},
            "assistantMessageEvent": {
                "type": "text_delta",
                "delta": assistant_text,
            },
        }
    )
    emit(
        {
            "type": "message_end",
            "message": {
                "role": "assistant",
                "content": [{"type": "text", "text": assistant_text}],
            },
        }
    )

    emit(
        {
            "type": "turn_end",
            "message": {
                "role": "assistant",
                "content": [{"type": "text", "text": assistant_text}],
            },
            "toolResults": [],
        }
    )
    emit(
        {
            "type": "agent_end",
            "messages": [
                {
                    "role": "assistant",
                    "content": [{"type": "text", "text": assistant_text}],
                }
            ],
        }
    )

    if mode == "linger_after_end":
        time.sleep(1.0)
        emit({"type": "post_agent_end_ping"})
        write_exit_marker()


if __name__ == "__main__":
    main()
