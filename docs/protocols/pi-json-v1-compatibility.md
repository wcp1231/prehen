# pi-json-v1 Compatibility

This document describes the compatibility target for the current `pi --mode json` integration slice.

## Real-`pi` Validation

The real-`pi` smoke tests are drift detectors, not exhaustive protocol proofs.

- They validate that the installed `pi` still works with the local Prehen gateway on the current single-shot `pi-json-v1` path.
- They run behind an env gate so they can stay opt-in in local development and CI.
- They are intentionally narrower than the fixture contract suite and do not replace it.

## Rust-Agent Phase-1 Target

The phase-1 Rust agent compatibility target is the same stable output slice that Prehen already tests today:

- single-shot `pi run --stdio-json`
- newline-delimited stdout events
- canonical assistant text projection
- `agent_end` as the terminal rule

This keeps the future Rust implementation aligned with the existing wrapper and fixture contract behavior.

## Not Covered By This Published Slice

The current published single-shot output-only slice does not validate the following semantics:

- `steer`
- `followUp`
- runtime input streaming
- protocol negotiation beyond the current `pi-json-v1` contract

These semantics may be discussed or added later, but they are not part of the compatibility evidence provided by this slice today.

## Breaking-Change Rules

Changes are breaking if they alter any of the following without a coordinated protocol update:

- the session header shape
- the set of accepted event types
- the terminal rule
- the canonical output events emitted by Prehen
- the treatment of post-terminal noise

When a breaking change is necessary, update the docs, refresh the fixture suite, and re-validate the real-`pi` smoke path before treating the protocol as stable again.
