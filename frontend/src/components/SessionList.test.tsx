import { render, screen, waitFor } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import SessionList from "./SessionList";

vi.mock("../lib/api", () => ({
  listSessions: vi.fn().mockResolvedValue({
    sessions: [
      {
        session_id: "gw_12345678",
        status: "idle",
        inserted_at_ms: 1,
      },
    ],
  }),
  listAgents: vi.fn().mockResolvedValue({
    agents: [
      {
        agent: "coder",
        name: "Coder",
        description: "Default agent",
      },
    ],
  }),
  createSession: vi.fn(),
  deleteSession: vi.fn(),
}));

describe("SessionList", () => {
  it("loads available agents and existing sessions", async () => {
    render(<SessionList onSelectSession={() => undefined} />);

    expect(screen.getByText("Loading...")).toBeInTheDocument();

    await waitFor(() => {
      expect(screen.getByText("Coder")).toBeInTheDocument();
      expect(screen.getByText("Existing Sessions")).toBeInTheDocument();
      expect(screen.getByText("gw_12345...")).toBeInTheDocument();
      expect(screen.getByText("idle")).toBeInTheDocument();
    });
  });
});
