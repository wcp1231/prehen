import type { Channel } from "phoenix";
import { getSocket } from "./socket";

const activeChannels = new Map<string, Channel>();

export interface SessionChannelOptions {
  sessionId: string;
  getLastSeq?: () => number;
  onEvent: (payload: Record<string, unknown>) => void;
  onError?: (reason: unknown) => void;
  onClose?: () => void;
}

export interface SessionChannelHandle {
  submit: (text: string, kind?: string) => Promise<{ request_id: string }>;
  leave: () => void;
  channel: Channel;
}

export function joinSessionChannel(
  options: SessionChannelOptions
): Promise<SessionChannelHandle> {
  const socket = getSocket();
  const topic = `session:${options.sessionId}`;
  const existingChannel = activeChannels.get(topic);

  if (existingChannel) {
    existingChannel.leave();
    activeChannels.delete(topic);
  }

  // Use a function for params so last_seq is fresh on each rejoin
  const channel = socket.channel(topic, () => {
    const params: Record<string, unknown> = {};
    const lastSeq = options.getLastSeq?.();
    if (lastSeq && lastSeq > 0) {
      params.last_seq = lastSeq;
    }
    return params;
  });

  channel.on("event", (payload) => {
    options.onEvent(payload as Record<string, unknown>);
  });

  if (options.onError) {
    channel.onError(options.onError);
  }

  channel.onClose(() => {
    if (activeChannels.get(topic) === channel) {
      activeChannels.delete(topic);
    }

    options.onClose?.();
  });

  activeChannels.set(topic, channel);

  return new Promise((resolve, reject) => {
    channel
      .join()
      .receive("ok", () => {
        const handle: SessionChannelHandle = {
          channel,

          submit(text: string, kind: string = "prompt") {
            return new Promise((res, rej) => {
              channel
                .push("submit", { text, kind })
                .receive("ok", (response) =>
                  res(response as { request_id: string })
                )
                .receive("error", (err: unknown) => rej(err));
            });
          },

          leave() {
            if (activeChannels.get(topic) === channel) {
              activeChannels.delete(topic);
            }
            channel.leave();
          },
        };

        resolve(handle);
      })
      .receive("error", (reason: unknown) => {
        if (activeChannels.get(topic) === channel) {
          activeChannels.delete(topic);
        }
        reject(reason);
      });
  });
}
