# Fuzzing in pi_agent_rust

This directory keeps the minimal fuzzing surface retained for stability work in the MVP.

## Scope

Retained fuzz targets focus on parser, serialization, session persistence, configuration loading, and provider event decoding:

- `fuzz_sse_parser`
- `fuzz_sse_stream`
- `fuzz_session_jsonl`
- `fuzz_session_entry`
- `fuzz_message_deser`
- `fuzz_message_roundtrip`
- `fuzz_provider_event`
- `fuzz_config`
- `fuzz_config_load`

The heavier orchestration and reporting scripts were removed. Run targets directly with `cargo fuzz`.

## Running

```bash
export CARGO_TARGET_DIR="/data/tmp/pi_agent_rust/${USER:-agent}"
export TMPDIR="/data/tmp/pi_agent_rust/${USER:-agent}/tmp"
mkdir -p "$TMPDIR"
cd fuzz
rch exec -- cargo fuzz run fuzz_sse_parser -- -max_total_time=60
```

Example quick sweep:

```bash
for t in fuzz_sse_parser fuzz_sse_stream fuzz_session_jsonl fuzz_message_deser fuzz_provider_event; do
  rch exec -- cargo fuzz run "$t" -- -max_total_time=30
done
```

## Seed Sources

Useful source material for new seeds:

- `tests/fixtures/provider_responses/*.json`
- `tests/fixtures/vcr/*.json`
- representative `tests/**/*.jsonl` logs

## Crash Corpus Management

Crash reproducers are kept directly under `fuzz/crashes/` and `fuzz/regression/`.

```
artifacts/<target>/crash-*  ──triage──>  crashes/<target>/<cat>-NNN.bin  ──regress──>  regression/<target>/<cat>-NNN.bin
  (transient, gitignored)                 (committed, tracked)                          (committed, regression)
```

### Directory Layout

- `fuzz/artifacts/<target>/`: Raw crash inputs from libFuzzer (gitignored, transient)
- `fuzz/crashes/<target>/`: Minimized, categorized crashes with JSON metadata (committed)
- `fuzz/regression/<target>/`: Fixed crashes preserved as regression inputs (committed)

### Crash Categories

| Category | Description |
|----------|-------------|
| `oom` | Memory exhaustion from unbounded allocation |
| `stack-overflow` | Deep recursion without limit |
| `panic-unwrap` | `.unwrap()` on `None`/`Err` |
| `panic-index` | Array/slice index out of bounds |
| `panic-assertion` | `assert!` or `debug_assert!` failure |
| `timeout` | Infinite loop or catastrophic backtracking |
| `logic-error` | Incorrect behavior found by harness assertions |
| `unknown` | Uncategorized or pending investigation |

### Crash Triage Workflow

1. **Discover**: identify new files under `fuzz/artifacts/<target>/`.

2. **Reproduce**: confirm the crash is deterministic:

```bash
rch exec -- cargo fuzz run <target> fuzz/artifacts/<target>/crash-<hash>
```

3. **Minimize**: reduce the crashing input with `cargo fuzz tmin` or equivalent tooling.

4. **Store**: commit the minimized input under `fuzz/crashes/<target>/` with a small JSON sidecar.

5. **Fix**: address the root cause in source code.

6. **Regression**: move fixed crashes into `fuzz/regression/<target>/`.

7. **Verify**: rerun smoke fuzzing and confirm no regression:

```bash
rch exec -- cargo fuzz run <target> -- -max_total_time=60
```

### Metadata Sidecar Format

Each stored crash has a `.json` sidecar with schema `pi.fuzz.crash_metadata.v1`:

```json
{
  "schema": "pi.fuzz.crash_metadata.v1",
  "target": "fuzz_sse_parser",
  "category": "panic-unwrap",
  "original_artifact": "crash-28de6b...",
  "stored_as": "panic-unwrap-001.bin",
  "description": "SSE parser crash on malformed input",
  "stored_at": "2026-02-15T03:45:53Z",
  "size_bytes": 185,
  "status": "open"
}
```

When resolved via regression promotion, the metadata can gain `resolved_at` and related tracking fields.
