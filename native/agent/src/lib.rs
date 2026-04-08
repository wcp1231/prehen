//! Prehen Agent - embeddable headless coding agent
//!
//! This library provides the core functionality for the Pi CLI tool with
//! emphasis on:
//! - Performance: Sub-100ms startup
//! - Reliability: No panics in normal operation
//! - Efficiency: Single binary, minimal dependencies
//!
//! ## Public API policy
//!
//! The intended embedding entrypoint is [`prehen_agent::embed`]. CLI adapters such as
//! [`prehen_agent::headless`] and [`prehen_agent::rpc`] are process-facing layers over that facade,
//! not the preferred SDK surface.

// Keep production code unsafe-free. For tests, allow narrowly-scoped `unsafe`
// where needed (e.g. Rustler inventory name introspection).
#![cfg_attr(not(test), forbid(unsafe_code))]
#![cfg_attr(test, allow(unsafe_code))]
#![allow(dead_code, clippy::unused_async, unused_attributes)]
#![cfg_attr(
    test,
    allow(
        unused_variables,
        clippy::assertions_on_constants,
        clippy::match_same_arms,
        clippy::uninlined_format_args,
        clippy::missing_const_for_fn,
        clippy::collapsible_if
    )
)]
// Allow pedantic lints during early development - can tighten later
#![allow(
    clippy::must_use_candidate,
    clippy::doc_markdown,
    clippy::missing_errors_doc,
    clippy::missing_panics_doc,
    clippy::module_name_repetitions,
    clippy::similar_names,
    clippy::wildcard_imports
)]

// Allow in-crate tests that include integration test helpers to resolve `prehen_agent::...`
// paths the same way integration tests do.
extern crate self as prehen_agent;

// Gap H: jemalloc allocator for allocation-heavy paths.
// Declared in the library so all project binaries/tests share allocator behavior.
#[cfg(all(feature = "jemalloc", not(target_env = "msvc")))]
#[global_allocator]
static GLOBAL_ALLOCATOR: tikv_jemallocator::Jemalloc = tikv_jemallocator::Jemalloc;

pub mod agent;
pub mod agent_cx;
pub mod app;
pub mod cli;
pub mod compaction;
pub mod compaction_worker;
pub mod config;
pub mod doctor;
pub mod embed;
pub mod error;
pub mod error_hints;
pub mod headless;
pub mod host;
pub mod http;
pub mod mcp;
pub mod model;
pub mod models;
pub mod package_manager;
pub mod platform;
pub mod provider;
pub mod provider_metadata;
pub mod providers;
pub mod resources;
pub mod rpc;
pub mod session;
pub mod session_index;
pub mod session_metrics;
pub mod sse;
pub mod tools;
pub mod vcr;

pub mod nif_host;

pub use error::{Error, Result};
pub type PiResult<T> = Result<T>;

// Rustler registers `#[rustler::nif]` functions via inventory collection.
rustler::init!("Elixir.Prehen.Agents.Transports.Nif.Native");
// Conditional re-exports for fuzz harnesses.
// These expose internal parsing functions that are normally private,
// gated behind the `fuzzing` feature so they do not appear in the
// public API during normal builds.
#[cfg(feature = "fuzzing")]
pub mod fuzz_exports {
    //! Re-exports of internal parsing/deserialization functions for
    //! `cargo-fuzz` / `libFuzzer` harnesses.
    //!
    //! Enabled only when the `fuzzing` Cargo feature is active.
    //! The `fuzz/Cargo.toml` depends on this crate with
    //! `features = ["fuzzing"]`.

    pub use crate::config::Config;
    pub use crate::model::{
        AssistantMessage, ContentBlock, Message, StreamEvent, TextContent, ThinkingContent,
        ToolCall, ToolResultMessage, Usage, UserContent, UserMessage,
    };
    pub use crate::session::{Session, SessionEntry, SessionHeader, SessionMessage};
    pub use crate::sse::{SseEvent, SseParser};

    // Gateway-only OpenAI completion stream processor for coverage-guided fuzzing.
    pub use crate::providers::openai::fuzz::Processor as OpenAIProcessor;
}
