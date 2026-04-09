//! Coverage-guided libfuzzer harness for provider stream event processing.
//!
//! Exercises the retained OpenAI-compatible stream event processor with
//! arbitrary JSON strings and event sequences.
//!
//! The harness covers both single-event and multi-event sequences to
//! catch state-dependent bugs (e.g., content_block_delta before
//! content_block_start).

#![no_main]

use arbitrary::Arbitrary;
use libfuzzer_sys::fuzz_target;
use pi::fuzz_exports::OpenAIProcessor;

/// Fuzz input: a provider selection and a sequence of event payloads.
///
/// Using a `Vec<String>` instead of a single string exercises
/// state-dependent code paths (e.g., content block lifecycle).
#[derive(Arbitrary, Debug)]
struct FuzzInput {
    events: Vec<String>,
}

fuzz_target!(|input: FuzzInput| {
    // Skip excessively long sequences to bound execution time.
    if input.events.len() > 32 {
        return;
    }
    // Skip excessively large payloads to avoid OOM.
    let total_bytes: usize = input.events.iter().map(String::len).sum();
    if total_bytes > 64 * 1024 {
        return;
    }

    let mut proc = OpenAIProcessor::new();
    for event in &input.events {
        let _ = proc.process_event(event);
    }
});
