import { describe, expect, it, vi, beforeEach } from "vitest";
import { useSessionStore } from "./sessionStore";

const { joinSessionChannel, replaySession } = vi.hoisted(() => ({
  joinSessionChannel: vi.fn(),
  replaySession: vi.fn(),
}));

vi.mock("../lib/channel", () => ({
  joinSessionChannel,
}));

vi.mock("../lib/api", () => ({
  replaySession,
}));

describe("sessionStore restoreAndConnect", () => {
  beforeEach(() => {
    joinSessionChannel.mockReset();
    replaySession.mockReset();
    useSessionStore.getState().reset();
  });

  it("replays raw history from the API before reconnecting", async () => {
    replaySession.mockResolvedValue({
      history: [
        { kind: "user_message", text: "hello" },
        { kind: "assistant_message", text: "echo:hello" },
      ],
      session: { status: "idle" },
    });

    joinSessionChannel.mockResolvedValue({
      leave: vi.fn(),
      submit: vi.fn(),
    });

    await useSessionStore.getState().restoreAndConnect("gw_1");

    const state = useSessionStore.getState();

    expect(state.status).toBe("connected");
    expect(state.messages).toEqual([
      expect.objectContaining({
        role: "user",
        content: "hello",
        isStreaming: false,
      }),
      expect.objectContaining({
        role: "assistant",
        content: "echo:hello",
        isStreaming: false,
      }),
    ]);
  });

  it("keeps the restored assistant message streaming when the session is still running", async () => {
    replaySession.mockResolvedValue({
      history: [
        { kind: "user_message", text: "hello" },
        { kind: "assistant_message", text: "echo:" },
      ],
      session: { status: "running" },
    });

    joinSessionChannel.mockResolvedValue({
      leave: vi.fn(),
      submit: vi.fn(),
    });

    await useSessionStore.getState().restoreAndConnect("gw_1");

    expect(useSessionStore.getState().messages).toEqual([
      expect.objectContaining({
        role: "user",
        content: "hello",
        isStreaming: false,
      }),
      expect.objectContaining({
        role: "assistant",
        content: "echo:",
        isStreaming: true,
      }),
    ]);

    useSessionStore.getState().handleEvent({ type: "ai.llm.delta", delta: "hello" });

    expect(useSessionStore.getState().messages).toEqual([
      expect.objectContaining({
        role: "user",
        content: "hello",
        isStreaming: false,
      }),
      expect.objectContaining({
        role: "assistant",
        content: "echo:hello",
        isStreaming: true,
      }),
    ]);
  });

  it("replays history first and then applies supplemental replay events", async () => {
    replaySession.mockResolvedValue({
      history: [
        { kind: "user_message", text: "hello" },
        { kind: "assistant_message", text: "event text" },
      ],
      session: { status: "idle" },
      events: [
        {
          type: "ai.tool.call",
          call_id: "call_1",
          tool_name: "read_file",
          arguments: { path: "notes.txt" },
        },
        {
          type: "ai.tool.result",
          call_id: "call_1",
          result: { ok: true, bytes: 42 },
        },
        {
          type: "ai.react.step",
          phase: "thought",
          content: "Inspecting notes.txt",
        },
        {
          type: "ai.request.failed",
          error: { code: "timeout", message: "Timed out" },
        },
      ],
    });

    joinSessionChannel.mockResolvedValue({
      leave: vi.fn(),
      submit: vi.fn(),
    });

    await useSessionStore.getState().restoreAndConnect("gw_1");

    expect(useSessionStore.getState().messages).toEqual([
      expect.objectContaining({
        role: "user",
        content: "hello",
        isStreaming: false,
      }),
      expect.objectContaining({
        role: "assistant",
        content: "event text",
        thinking: "Inspecting notes.txt",
        isStreaming: false,
        error: { code: "timeout", message: "Timed out" },
        toolCalls: [
          {
            callId: "call_1",
            name: "read_file",
            arguments: { path: "notes.txt" },
            status: "completed",
            result: { ok: true, bytes: 42 },
          },
        ],
      }),
    ]);
  });

  it("ignores incomplete gateway replay events and keeps the history transcript intact", async () => {
    replaySession.mockResolvedValue({
      history: [
        { kind: "user_message", text: "hello" },
        { kind: "assistant_message", text: "echo:hello" },
      ],
      session: { status: "idle" },
      events: [
        {
          type: "session.output.delta",
          payload: { text: "real gateway text" },
        },
        { type: "session.output.completed", payload: {} },
        { type: "agent.started" },
      ],
    });

    joinSessionChannel.mockResolvedValue({
      leave: vi.fn(),
      submit: vi.fn(),
    });

    await useSessionStore.getState().restoreAndConnect("gw_1");

    expect(useSessionStore.getState().messages).toEqual([
      expect.objectContaining({
        role: "user",
        content: "hello",
        isStreaming: false,
      }),
      expect.objectContaining({
        role: "assistant",
        content: "echo:hello",
        isStreaming: false,
      }),
    ]);
  });

  it("drops stale connect joins so only the latest channel stays active", async () => {
    const staleLeave = vi.fn();
    const freshLeave = vi.fn();

    let resolveFirst: ((value: { leave: ReturnType<typeof vi.fn>; submit: ReturnType<typeof vi.fn> }) => void) | null = null;

    joinSessionChannel
      .mockImplementationOnce(
        () =>
          new Promise((resolve) => {
            resolveFirst = resolve;
          })
      )
      .mockResolvedValueOnce({
        leave: freshLeave,
        submit: vi.fn(),
      });

    const first = useSessionStore.getState().connect("gw_1");
    const second = useSessionStore.getState().connect("gw_1");

    await second;

    resolveFirst?.({
      leave: staleLeave,
      submit: vi.fn(),
    });

    await first;

    expect(staleLeave).toHaveBeenCalledTimes(1);
    expect(useSessionStore.getState().channelHandle).toEqual(
      expect.objectContaining({ leave: freshLeave })
    );
  });
});

describe("sessionStore event dedupe", () => {
  beforeEach(() => {
    joinSessionChannel.mockReset();
    replaySession.mockReset();
    useSessionStore.getState().reset();
  });

  it("ignores duplicate gateway events with the same seq", () => {
    useSessionStore.getState().handleEvent({
      type: "session.output.delta",
      seq: 7,
      payload: { text: "hello" },
    });

    useSessionStore.getState().handleEvent({
      type: "session.output.delta",
      seq: 7,
      payload: { text: "hello" },
    });

    expect(useSessionStore.getState().messages).toEqual([
      expect.objectContaining({
        role: "assistant",
        content: "hello",
      }),
    ]);
    expect(useSessionStore.getState().lastSeq).toBe(7);
  });
});
