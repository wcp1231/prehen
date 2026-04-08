#!/usr/bin/env python3

import base64
import json
import os
import selectors
import signal
import struct
import subprocess
import sys

PROCESS = None
CHUNK_SIZE = 4096


def emit(event):
    payload = json.dumps(event, separators=(",", ":")).encode("utf-8")

    try:
        sys.stdout.buffer.write(struct.pack(">I", len(payload)))
        sys.stdout.buffer.write(payload)
        sys.stdout.buffer.flush()
    except BrokenPipeError:
        devnull = os.open(os.devnull, os.O_WRONLY)
        os.dup2(devnull, sys.stdout.fileno())
        raise SystemExit(0)


def terminate_child(_signum, _frame):
    global PROCESS

    if PROCESS is not None and PROCESS.poll() is None:
        PROCESS.terminate()

    raise SystemExit(0)


def read_exact(fd, size):
    chunks = []
    remaining = size

    while remaining > 0:
        chunk = os.read(fd, remaining)
        if not chunk:
            return None
        chunks.append(chunk)
        remaining -= len(chunk)

    return b"".join(chunks)


def read_bootstrap(fd):
    payload = read_frame(fd)
    if payload is None:
        raise SystemExit(1)

    message = json.loads(payload.decode("utf-8"))
    if message.get("type") != "bootstrap":
        raise SystemExit(1)

    return message["config"]


def read_frame(fd):
    header = read_exact(fd, 4)
    if header is None:
        return None

    length = struct.unpack(">I", header)[0]
    return read_exact(fd, length)


def main():
    global PROCESS

    signal.signal(signal.SIGTERM, terminate_child)
    signal.signal(signal.SIGINT, terminate_child)

    stdin_fd = sys.stdin.fileno()
    config = read_bootstrap(stdin_fd)

    env = {key: str(value) for key, value in config.get("env", {}).items()}
    child_env = os.environ.copy()
    child_env.update(env)

    try:
        PROCESS = subprocess.Popen(
            [config["command"], *config.get("args", [])],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=child_env,
            cwd=config.get("cwd") or None,
        )
    except FileNotFoundError as exc:
        emit_spawn_error(exc, 127)
        return
    except PermissionError as exc:
        emit_spawn_error(exc, 126)
        return
    except OSError as exc:
        emit_spawn_error(exc, 126)
        return

    selector = selectors.DefaultSelector()
    selector.register(PROCESS.stdout, selectors.EVENT_READ, "stdout")
    selector.register(PROCESS.stderr, selectors.EVENT_READ, "stderr")
    open_streams = {"stdout", "stderr"}
    close_stdin_after_bootstrap = bool(config.get("close_stdin_after_bootstrap"))

    if close_stdin_after_bootstrap:
        try:
            PROCESS.stdin.close()
        except OSError:
            pass
    else:
        selector.register(stdin_fd, selectors.EVENT_READ, "stdin")

    while True:
        if PROCESS.poll() is not None and not open_streams:
            break

        for key, _mask in selector.select(timeout=0.1):
            stream_type = key.data
            fd = key.fd if key.fd is not None else key.fileobj.fileno()

            if stream_type == "stdin":
                if not handle_stdin_command(selector, key.fileobj):
                    try:
                        selector.unregister(key.fileobj)
                    except Exception:
                        pass
                continue

            chunk = os.read(fd, CHUNK_SIZE)

            if not chunk:
                selector.unregister(key.fileobj)
                open_streams.discard(stream_type)
                if hasattr(key.fileobj, "close"):
                    key.fileobj.close()
                continue

            emit({"type": stream_type, "data": base64.b64encode(chunk).decode("ascii")})

    status = PROCESS.wait()
    emit({"type": "exit_status", "status": status})


def handle_stdin_command(selector, stdin_fd):
    payload = read_frame(stdin_fd)

    if payload is None:
        close_child_stdin()
        return False

    message = json.loads(payload.decode("utf-8"))
    message_type = message.get("type")

    if message_type == "stdin_write":
        try:
            PROCESS.stdin.write(base64.b64decode(message["data"]))
            PROCESS.stdin.flush()
        except BrokenPipeError:
            return False

        return True

    if message_type == "stdin_close":
        close_child_stdin()
        return False

    return True


def close_child_stdin():
    try:
        PROCESS.stdin.close()
    except OSError:
        pass


def emit_spawn_error(exc, status):
    emit({"type": "stderr", "data": base64.b64encode(str(exc).encode("utf-8")).decode("ascii")})
    emit({"type": "exit_status", "status": status})


if __name__ == "__main__":
    main()
