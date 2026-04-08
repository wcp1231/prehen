import { beforeEach, describe, expect, it, vi } from "vitest";
import { render, screen } from "@testing-library/react";
import App from "./App";

const resetMock = vi.fn();

vi.mock("./components/SessionList", () => ({
  default: () => <div>Session List Mock</div>,
}));

vi.mock("./components/SessionPage", () => ({
  default: ({ sessionId }: { sessionId: string }) => (
    <div>Session Page Mock: {sessionId}</div>
  ),
}));

vi.mock("./stores/sessionStore", () => ({
  useSessionStore: <T,>(selector: (state: { reset: typeof resetMock }) => T) =>
    selector({ reset: resetMock }),
}));

describe("App routing", () => {
  beforeEach(() => {
    resetMock.mockReset();
  });

  it("renders the session list when mounted under /app", () => {
    window.history.replaceState({}, "", "/app");

    render(<App />);

    expect(screen.getByText("Session List Mock")).toBeInTheDocument();
  });

  it("renders the session detail page under /app/session/:id", () => {
    window.history.replaceState({}, "", "/app/session/gw_123");

    render(<App />);

    expect(screen.getByText("Session Page Mock: gw_123")).toBeInTheDocument();
  });
});
