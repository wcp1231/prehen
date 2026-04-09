import { create } from "zustand";
import {
  joinSessionChannel,
  type SessionChannelHandle,
} from "../lib/channel";
import { replaySession } from "../lib/api";

export interface ToolCall {
  callId: string;
  name: string;
  arguments: Record<string, unknown>;
  status: "running" | "completed" | "error";
  result?: unknown;
}

export interface MessageError {
  code: string;
  message: string;
  details?: unknown;
}

export interface Message {
  id: string;
  role: "user" | "assistant";
  content: string;
  toolCalls: ToolCall[];
  thinking: string;
  isStreaming: boolean;
  error?: MessageError;
}

export interface SessionState {
  sessionId: string | null;
  messages: Message[];
  lastSeq: number;
  status: "idle" | "connecting" | "connected" | "reconnecting" | "error";
  error: string | null;
  channelHandle: SessionChannelHandle | null;

  connect: (sessionId: string) => Promise<void>;
  restoreAndConnect: (sessionId: string) => Promise<void>;
  disconnect: () => void;
  submitMessage: (text: string) => Promise<void>;
  addUserMessage: (text: string) => void;
  handleEvent: (payload: Record<string, unknown>) => void;
  reset: () => void;
}

let messageCounter = 0;
function nextMessageId(): string {
  return `msg_${++messageCounter}`;
}

/**
 * Track whether the user explicitly requested disconnect.
 * Stored outside Zustand to avoid triggering re-renders.
 */
let intentionalDisconnect = false;
let connectionAttemptId = 0;

function buildChannelCallbacks(
  get: () => SessionState,
  set: (partial: Partial<SessionState> | ((state: SessionState) => Partial<SessionState>)) => void,
) {
  return {
    getLastSeq: () => get().lastSeq,
    onEvent: (payload: Record<string, unknown>) => get().handleEvent(payload),
    onError: () => {
      // onError fires on temporary disconnects — Phoenix auto-reconnects.
      // Don't destroy state; just show "reconnecting" status.
      if (!intentionalDisconnect) {
        set({ status: "reconnecting" });
      }
    },
    onClose: () => {
      // onClose fires when channel is permanently closed
      // (server-side {:stop, ...} or explicit leave).
      if (!intentionalDisconnect) {
        set({ status: "idle", channelHandle: null });
      }
    },
  };
}

export const useSessionStore = create<SessionState>((set, get) => ({
  sessionId: null,
  messages: [],
  lastSeq: 0,
  status: "idle",
  error: null,
  channelHandle: null,

  async connect(sessionId: string) {
    intentionalDisconnect = false;
    const attemptId = ++connectionAttemptId;
    const previousHandle = get().channelHandle;
    if (previousHandle) {
      previousHandle.leave();
    }
    set({ status: "connecting", sessionId, error: null, channelHandle: null });

    try {
      const callbacks = buildChannelCallbacks(get, set);
      const handle = await joinSessionChannel({
        sessionId,
        ...callbacks,
      });

      if (attemptId != connectionAttemptId || intentionalDisconnect || get().sessionId !== sessionId) {
        handle.leave();
        return;
      }

      set({ status: "connected", channelHandle: handle });
    } catch (err) {
      if (attemptId != connectionAttemptId || intentionalDisconnect || get().sessionId !== sessionId) {
        return;
      }

      set({
        status: "error",
        error: err instanceof Error ? err.message : String(err),
      });
    }
  },

  async restoreAndConnect(sessionId: string) {
    intentionalDisconnect = false;
    const attemptId = ++connectionAttemptId;
    const previousHandle = get().channelHandle;
    if (previousHandle) {
      previousHandle.leave();
    }
    set({ status: "connecting", sessionId, messages: [], lastSeq: 0, error: null, channelHandle: null });

    try {
      const replay = await replaySession(sessionId);
      if (attemptId != connectionAttemptId || intentionalDisconnect || get().sessionId !== sessionId) {
        return;
      }

      const supplementalEvents = supplementalReplayEvents(replay.events);

      for (const event of historyToReplayEvents(replay.history, replay.session)) {
        get().handleEvent(event);
      }

      if (supplementalEvents.length > 0) {
        prepareAssistantMessageForReplaySupplementals();
      }

      for (const event of supplementalEvents) {
        get().handleEvent(event);
      }

      if (supplementalEvents.length > 0) {
        finishReplaySupplementals(replay.session);
      }

      const callbacks = buildChannelCallbacks(get, set);
      const handle = await joinSessionChannel({
        sessionId,
        ...callbacks,
      });

      if (attemptId != connectionAttemptId || intentionalDisconnect || get().sessionId !== sessionId) {
        handle.leave();
        return;
      }

      set({ status: "connected", channelHandle: handle });
    } catch (err) {
      if (attemptId != connectionAttemptId || intentionalDisconnect || get().sessionId !== sessionId) {
        return;
      }

      set({
        status: "error",
        error: err instanceof Error ? err.message : String(err),
      });
    }
  },

  disconnect() {
    intentionalDisconnect = true;
    connectionAttemptId += 1;
    const { channelHandle } = get();
    if (channelHandle) {
      channelHandle.leave();
    }
    set({ channelHandle: null, status: "idle" });
  },

  async submitMessage(text: string) {
    const { channelHandle } = get();
    if (!channelHandle) return;

    get().addUserMessage(text);
    await channelHandle.submit(text);
  },

  addUserMessage(text: string) {
    const msg: Message = {
      id: nextMessageId(),
      role: "user",
      content: text,
      toolCalls: [],
      thinking: "",
      isStreaming: false,
    };
    set((state) => ({ messages: [...state.messages, msg] }));
  },

  handleEvent(payload: Record<string, unknown>) {
    const type = payload.type as string;
    const seq = (payload.seq as number) || 0;
    const previousSeq = get().lastSeq;

    if (seq > 0 && seq <= previousSeq) {
      return;
    }

    set((state) => ({
      lastSeq: Math.max(state.lastSeq, seq),
      // Receiving an event while reconnecting means we're back
      ...(state.status === "reconnecting" ? { status: "connected" as const } : {}),
    }));

    switch (type) {
      case "ai.user.message":
        handleUserMessage(payload);
        break;
      case "ai.llm.delta":
        handleDelta(payload);
        break;
      case "session.output.delta":
        handleGatewayOutputDelta(payload);
        break;
      case "ai.tool.call":
        handleToolCall(payload);
        break;
      case "ai.tool.result":
        handleToolResult(payload);
        break;
      case "ai.react.step":
        handleReactStep(payload);
        break;
      case "ai.session.turn.completed":
      case "session.output.completed":
        handleTurnCompleted();
        break;
      case "ai.request.failed":
        handleRequestFailed(payload);
        break;
      case "session.crashed":
        set({ status: "error", error: payload.reason as string });
        break;
      case "session.ended":
        set({ status: "idle" });
        break;
    }
  },

  reset() {
    intentionalDisconnect = true;
    connectionAttemptId += 1;
    const { channelHandle } = get();
    if (channelHandle) channelHandle.leave();
    intentionalDisconnect = false;
    set({
      sessionId: null,
      messages: [],
      lastSeq: 0,
      status: "idle",
      error: null,
      channelHandle: null,
    });
  },
}));

function getOrCreateAssistantMessage(): void {
  const state = useSessionStore.getState();
  const lastMsg = state.messages[state.messages.length - 1];

  if (!lastMsg || lastMsg.role !== "assistant" || !lastMsg.isStreaming) {
    const msg: Message = {
      id: nextMessageId(),
      role: "assistant",
      content: "",
      toolCalls: [],
      thinking: "",
      isStreaming: true,
    };
    useSessionStore.setState({ messages: [...state.messages, msg] });
  }
}

function updateLastAssistantMessage(
  updater: (msg: Message) => Message
): void {
  useSessionStore.setState((state) => {
    const msgs = [...state.messages];
    for (let i = msgs.length - 1; i >= 0; i--) {
      if (msgs[i].role === "assistant") {
        msgs[i] = updater(msgs[i]);
        break;
      }
    }
    return { messages: msgs };
  });
}

function handleUserMessage(payload: Record<string, unknown>) {
  const content = (payload.content as string) || (payload.text as string) || "";
  const msg: Message = {
    id: nextMessageId(),
    role: "user",
    content,
    toolCalls: [],
    thinking: "",
    isStreaming: false,
  };
  useSessionStore.setState((state) => ({
    messages: [...state.messages, msg],
  }));
}

function handleDelta(payload: Record<string, unknown>) {
  getOrCreateAssistantMessage();
  const delta = payload.delta as string;
  updateLastAssistantMessage((msg) => ({
    ...msg,
    content: msg.content + delta,
  }));
}

function handleGatewayOutputDelta(payload: Record<string, unknown>) {
  const rawPayload =
    payload.payload && typeof payload.payload === "object"
      ? (payload.payload as Record<string, unknown>)
      : payload;

  const text = typeof rawPayload.text === "string" ? rawPayload.text : "";
  if (!text) return;

  getOrCreateAssistantMessage();
  updateLastAssistantMessage((msg) => ({
    ...msg,
    content: msg.content + text,
  }));
}

function handleToolCall(payload: Record<string, unknown>) {
  getOrCreateAssistantMessage();
  const toolCall: ToolCall = {
    callId: payload.call_id as string,
    name: payload.tool_name as string,
    arguments: (payload.arguments as Record<string, unknown>) || {},
    status: "running",
  };
  updateLastAssistantMessage((msg) => ({
    ...msg,
    toolCalls: [...msg.toolCalls, toolCall],
  }));
}

function handleToolResult(payload: Record<string, unknown>) {
  const callId = payload.call_id as string;
  updateLastAssistantMessage((msg) => ({
    ...msg,
    toolCalls: msg.toolCalls.map((tc) =>
      tc.callId === callId
        ? { ...tc, status: "completed" as const, result: payload.result }
        : tc
    ),
  }));
}

function handleReactStep(payload: Record<string, unknown>) {
  if (payload.phase === "thought") {
    getOrCreateAssistantMessage();
    const content = payload.content as string;
    updateLastAssistantMessage((msg) => ({
      ...msg,
      thinking: msg.thinking + (msg.thinking ? "\n" : "") + content,
    }));
  }
}

function handleTurnCompleted() {
  updateLastAssistantMessage((msg) => ({
    ...msg,
    isStreaming: false,
  }));
}

function handleRequestFailed(payload: Record<string, unknown>) {
  getOrCreateAssistantMessage();

  const rawError = payload.error as Record<string, unknown> | undefined;
  const error: MessageError = rawError && typeof rawError === "object"
    ? {
        code: (rawError.code as string) || "unknown",
        message: (rawError.message as string) || "Request failed",
        ...(rawError.details != null ? { details: rawError.details } : {}),
      }
    : { code: "unknown", message: String(payload.error || "Request failed") };

  updateLastAssistantMessage((msg) => ({
    ...msg,
    error,
    isStreaming: false,
  }));
}

function historyToReplayEvents(
  history: Array<Record<string, unknown>>,
  session?: Record<string, unknown>
): Array<Record<string, unknown>> {
  const events: Array<Record<string, unknown>> = [];
  const lastAssistantIndex = findLastAssistantIndex(history);
  const status = typeof session?.status === "string" ? session.status : null;

  for (const [index, entry] of history.entries()) {
    const kind = entry.kind;
    const text = typeof entry.text === "string" ? entry.text : "";

    if (kind === "user_message") {
      events.push({ type: "ai.user.message", text });
      continue;
    }

    if (kind === "assistant_message") {
      events.push({ type: "ai.llm.delta", delta: text });

      if (index !== lastAssistantIndex || status !== "running") {
        events.push({ type: "ai.session.turn.completed" });
      }
    }
  }

  return events;
}

function supplementalReplayEvents(
  events?: Array<Record<string, unknown>>
): Array<Record<string, unknown>> {
  if (!Array.isArray(events)) {
    return [];
  }

  return events.filter((event) => {
    const type = event.type;

    return typeof type === "string" && (
    type === "ai.tool.call" ||
    type === "ai.tool.result" ||
    type === "ai.react.step" ||
    type === "ai.request.failed" ||
    type === "session.crashed" ||
    type === "session.ended"
    );
  });
}

function prepareAssistantMessageForReplaySupplementals(): void {
  useSessionStore.setState((state) => {
    const lastMsg = state.messages[state.messages.length - 1];

    if (!lastMsg || lastMsg.role !== "assistant") {
      return state;
    }

    const messages = [...state.messages];
    messages[messages.length - 1] = { ...lastMsg, isStreaming: true };
    return { messages };
  });
}

function finishReplaySupplementals(session?: Record<string, unknown>): void {
  if (session?.status === "running") {
    return;
  }

  handleTurnCompleted();
}

function findLastAssistantIndex(history: Array<Record<string, unknown>>): number {
  for (let index = history.length - 1; index >= 0; index -= 1) {
    if (history[index].kind === "assistant_message") {
      return index;
    }
  }

  return -1;
}
