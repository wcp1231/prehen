//! Helpers for `src/main.rs`.
//!
//! This module exists to make core CLI logic testable without invoking the full
//! agent execution path.

use std::collections::HashSet;
use std::path::Path;

use anyhow::Result;
use base64::Engine as _;
use chrono::{Datelike, Local};

use crate::config::Config;
use crate::model::{self, AssistantMessage, ContentBlock, ImageContent, TextContent};
use crate::models::ModelEntry;
use crate::provider::{StreamOptions, ThinkingBudgets};
use crate::session::Session;

#[derive(Debug, Clone)]
pub struct InitialMessage {
    pub text: String,
    pub images: Vec<ImageContent>,
}

#[derive(Debug, Clone)]
pub struct ModelSelection {
    pub model_entry: ModelEntry,
    pub thinking_level: model::ThinkingLevel,
}

#[derive(Debug, Clone)]
struct ContextFile {
    path: String,
    content: String,
}

#[derive(Debug, Default, Clone)]
struct ProcessedFileArguments {
    text: String,
    images: Vec<ImageContent>,
}

pub fn prepare_initial_message(
    cwd: &Path,
    file_args: &[String],
    messages: &mut Vec<String>,
) -> Result<Option<InitialMessage>> {
    if file_args.is_empty() {
        return Ok(None);
    }

    let processed = process_file_arguments(file_args, cwd)?;
    let mut initial_message = processed.text;
    let has_message = !messages.is_empty();
    if has_message {
        initial_message.push_str(&messages.remove(0));
    }

    if initial_message.is_empty() && processed.images.is_empty() && !has_message {
        return Ok(None);
    }

    Ok(Some(InitialMessage {
        text: initial_message,
        images: processed.images,
    }))
}

fn process_file_arguments(file_args: &[String], cwd: &Path) -> Result<ProcessedFileArguments> {
    let mut processed = ProcessedFileArguments::default();

    for raw_path in file_args {
        let path = if Path::new(raw_path).is_absolute() {
            Path::new(raw_path).to_path_buf()
        } else {
            cwd.join(raw_path)
        };
        let bytes = std::fs::read(&path)?;
        let display_name = path.display().to_string();

        if let Some(mime_type) = image_mime_type(&path) {
            processed.images.push(ImageContent {
                data: base64::engine::general_purpose::STANDARD.encode(bytes),
                mime_type: mime_type.to_string(),
            });
            continue;
        }

        let content = String::from_utf8(bytes)
            .map_err(|_| anyhow::anyhow!("Unsupported non-text @file argument: {display_name}"))?;

        if !processed.text.is_empty() {
            processed.text.push('\n');
        }
        processed.text.push_str(&format!(
            "<file name=\"{display_name}\">\n{content}\n</file>\n"
        ));
    }

    Ok(processed)
}

fn image_mime_type(path: &Path) -> Option<&'static str> {
    let extension = path.extension()?.to_str()?.to_ascii_lowercase();
    match extension.as_str() {
        "png" => Some("image/png"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "webp" => Some("image/webp"),
        "gif" => Some("image/gif"),
        _ => None,
    }
}

pub fn build_initial_content(initial: &InitialMessage) -> Vec<ContentBlock> {
    let mut content = Vec::new();
    content.push(ContentBlock::Text(TextContent::new(initial.text.clone())));
    for image in &initial.images {
        content.push(ContentBlock::Image(image.clone()));
    }
    content
}

#[allow(clippy::too_many_arguments)]
pub fn build_system_prompt(
    system_prompt_input: Option<&str>,
    append_system_prompt_input: Option<&str>,
    cwd: &Path,
    skills_prompt: Option<&str>,
    global_dir: &Path,
    package_dir: &Path,
    test_mode: bool,
    include_cwd: bool,
) -> String {
    use std::fmt::Write as _;

    let custom_prompt = resolve_prompt_input(system_prompt_input, "system prompt");
    let append_prompt = resolve_prompt_input(append_system_prompt_input, "append system prompt");
    let context_files = load_project_context_files(cwd, global_dir);

    let mut prompt = custom_prompt.unwrap_or_else(|| default_system_prompt(package_dir));

    if let Some(append_prompt) = append_prompt {
        prompt.push_str("\n\n");
        prompt.push_str(&append_prompt);
    }

    if !context_files.is_empty() {
        prompt.push_str("\n\n# Project Context\n\n");
        prompt.push_str("Project-specific instructions and guidelines:\n\n");
        for file in &context_files {
            let _ = write!(prompt, "## {}\n\n{}\n\n", file.path, file.content);
        }
    }

    if let Some(skills_prompt) = skills_prompt {
        prompt.push_str(skills_prompt);
    }

    let date_time = if test_mode {
        "<TIMESTAMP>".to_string()
    } else {
        format_current_datetime()
    };
    let _ = write!(prompt, "\nCurrent date and time: {date_time}");
    if include_cwd {
        let cwd_display = if test_mode {
            "<CWD>".to_string()
        } else {
            cwd.display().to_string()
        };
        let _ = write!(prompt, "\nCurrent working directory: {cwd_display}");
    }

    prompt
}

fn resolve_prompt_input(input: Option<&str>, description: &str) -> Option<String> {
    let value = input?;

    let path = Path::new(value);
    if path.exists() {
        match std::fs::read_to_string(path) {
            Ok(content) => Some(content),
            Err(err) => {
                eprintln!("Warning: Could not read {description} file {value}: {err}");
                Some(value.to_string())
            }
        }
    } else {
        Some(value.to_string())
    }
}

fn default_system_prompt(package_dir: &Path) -> String {
    let readme_path = package_dir.join("README.md").display().to_string();
    let docs_path = package_dir.join("docs").display().to_string();
    format!(
        "You are an expert coding assistant operating inside prehen-agent, a headless coding agent harness.\n\nTooling model:\n- All runtime tools are provided by session-scoped MCP servers.\n- There are no built-in local file, shell, or editing tools.\n- Use only the tools exposed in the current session.\n\nGuidelines:\n- If a required capability is missing from the current MCP tool set, say so plainly.\n- Do not assume direct shell or filesystem tool access unless a tool explicitly provides it.\n- Be concise in your responses.\n- Show file paths clearly when working with files.\n\nPrehen Agent documentation (read only when the user asks about prehen-agent itself, providers, models, settings, sessions, or the headless RPC surface):\n- Main documentation: {readme_path}\n- Additional docs: {docs_path}\n- Start with: docs/providers.md, docs/models.md, docs/settings.md, docs/session.md, docs/rpc.md\n- When working on prehen-agent topics, read the docs and follow .md cross-references before implementing"
    )
}

fn load_project_context_files(cwd: &Path, global_dir: &Path) -> Vec<ContextFile> {
    let mut context_files = Vec::new();
    let mut seen = HashSet::new();

    if let Some(global) = load_context_file_from_dir(global_dir) {
        seen.insert(global.path.clone());
        context_files.push(global);
    }

    let mut ancestor_files = Vec::new();
    let mut current = cwd.to_path_buf();

    loop {
        if let Some(context) = load_context_file_from_dir(&current) {
            if seen.insert(context.path.clone()) {
                ancestor_files.push(context);
            }
        }

        if !current.pop() {
            break;
        }
    }

    ancestor_files.reverse();
    context_files.extend(ancestor_files);
    context_files
}

fn load_context_file_from_dir(dir: &Path) -> Option<ContextFile> {
    let candidates = ["AGENTS.md", "CLAUDE.md"];
    for filename in candidates {
        let path = dir.join(filename);
        if path.exists() {
            match std::fs::read_to_string(&path) {
                Ok(content) => {
                    return Some(ContextFile {
                        path: path.display().to_string(),
                        content,
                    });
                }
                Err(err) => {
                    eprintln!("Warning: Could not read {}: {err}", path.display());
                }
            }
        }
    }
    None
}

fn format_current_datetime() -> String {
    let now = Local::now();
    let date = format!(
        "{}, {} {}, {}",
        now.format("%A"),
        now.format("%B"),
        now.day(),
        now.year()
    );
    let time = format!("{} {}", now.format("%I:%M:%S %p"), now.format("%Z"));
    format!("{date}, {time}")
}

fn parse_thinking_level_opt(value: &str) -> Option<model::ThinkingLevel> {
    value.parse().ok()
}

fn last_model_from_session(session: &Session) -> Option<(String, String)> {
    for entry in session.entries.iter().rev() {
        if let crate::session::SessionEntry::ModelChange(change) = entry {
            return Some((change.provider.clone(), change.model_id.clone()));
        }
    }
    None
}

fn last_thinking_level(session: &Session) -> Option<model::ThinkingLevel> {
    for entry in session.entries.iter().rev() {
        if let crate::session::SessionEntry::ThinkingLevelChange(change) = entry {
            if let Some(level) = parse_thinking_level_opt(&change.thinking_level) {
                return Some(level);
            }
        }
    }
    None
}

pub fn update_session_for_selection(session: &mut Session, selection: &ModelSelection) {
    session.set_model_header(
        Some(selection.model_entry.model.provider.clone()),
        Some(selection.model_entry.model.id.clone()),
        Some(selection.thinking_level.to_string()),
    );

    let model_changed = match last_model_from_session(session) {
        Some((provider, model_id)) => {
            provider != selection.model_entry.model.provider
                || model_id != selection.model_entry.model.id
        }
        None => true,
    };

    if model_changed {
        session.append_model_change(
            selection.model_entry.model.provider.clone(),
            selection.model_entry.model.id.clone(),
        );
    }

    let thinking_changed = last_thinking_level(session) != Some(selection.thinking_level);

    if thinking_changed {
        session.append_thinking_level_change(selection.thinking_level.to_string());
    }
}

pub fn build_stream_options(
    config: &Config,
    api_key: Option<String>,
    selection: &ModelSelection,
    session: &Session,
) -> StreamOptions {
    let mut options = StreamOptions {
        api_key,
        headers: selection.model_entry.headers.clone(),
        session_id: Some(session.header.id.clone()),
        ..Default::default()
    };

    options.thinking_level = Some(selection.thinking_level);

    if let Some(budgets) = &config.thinking_budgets {
        let defaults = ThinkingBudgets::default();
        options.thinking_budgets = Some(ThinkingBudgets {
            minimal: budgets.minimal.unwrap_or(defaults.minimal),
            low: budgets.low.unwrap_or(defaults.low),
            medium: budgets.medium.unwrap_or(defaults.medium),
            high: budgets.high.unwrap_or(defaults.high),
            xhigh: budgets.xhigh.unwrap_or(defaults.xhigh),
        });
    }

    options
}

pub fn output_final_text(message: &AssistantMessage) {
    for block in &message.content {
        if let ContentBlock::Text(text) = block {
            println!("{}", text.text);
        }
    }
}

pub fn render_session_html(session: &Session) -> String {
    session.to_html()
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::fs;

    use tempfile::tempdir;

    use super::*;
    use crate::config::ThinkingBudgets as ConfigThinkingBudgets;
    use crate::provider::{InputType, Model, ModelCost};

    fn test_model_entry(id: &str, provider: &str, reasoning: bool) -> ModelEntry {
        ModelEntry {
            model: Model {
                id: id.to_string(),
                name: id.to_string(),
                api: "openai-responses".to_string(),
                provider: provider.to_string(),
                base_url: "https://example.test/v1".to_string(),
                reasoning,
                input: vec![InputType::Text],
                cost: ModelCost {
                    input: 0.0,
                    output: 0.0,
                    cache_read: 0.0,
                    cache_write: 0.0,
                },
                context_window: 128_000,
                max_tokens: 8_192,
                headers: HashMap::new(),
            },
            api_key: Some("test-key".to_string()),
            headers: HashMap::new(),
            auth_header: true,
            compat: None,
        }
    }

    #[test]
    fn prepare_initial_message_reads_context_files_and_appends_first_message() {
        let dir = tempdir().expect("tempdir");
        let file_path = dir.path().join("note.txt");
        fs::write(&file_path, "alpha\nbeta\n").expect("write file");
        let mut messages = vec!["question".to_string()];

        let initial = prepare_initial_message(
            dir.path(),
            &[file_path.display().to_string()],
            &mut messages,
        )
        .expect("prepare initial message")
        .expect("initial message");

        assert!(initial.text.contains("<file name="));
        assert!(initial.text.contains("alpha"));
        assert!(initial.text.ends_with("question"));
        assert!(initial.images.is_empty());
        assert!(messages.is_empty());
    }

    #[test]
    fn build_initial_content_keeps_text_before_images() {
        let initial = InitialMessage {
            text: "hello".to_string(),
            images: vec![ImageContent {
                data: "Zm9v".to_string(),
                mime_type: "image/png".to_string(),
            }],
        };

        let content = build_initial_content(&initial);
        assert_eq!(content.len(), 2);
        assert!(matches!(&content[0], ContentBlock::Text(text) if text.text == "hello"));
        assert!(
            matches!(&content[1], ContentBlock::Image(image) if image.mime_type == "image/png")
        );
    }

    #[test]
    fn prepare_initial_message_extracts_image_file_arguments() {
        let dir = tempdir().expect("tempdir");
        let file_path = dir.path().join("pixel.png");
        fs::write(&file_path, [0_u8, 1, 2, 3]).expect("write png");
        let mut messages = Vec::new();

        let initial = prepare_initial_message(
            dir.path(),
            &[file_path.display().to_string()],
            &mut messages,
        )
        .expect("prepare initial message")
        .expect("initial message");

        assert!(initial.text.is_empty());
        assert_eq!(initial.images.len(), 1);
        assert_eq!(initial.images[0].mime_type, "image/png");
        assert_eq!(initial.images[0].data, "AAECAw==");
    }

    #[test]
    fn build_system_prompt_includes_custom_prompt_context_skills_and_markers() {
        let dir = tempdir().expect("tempdir");
        let global_dir = dir.path().join("global");
        let workspace = dir.path().join("workspace");
        let nested = workspace.join("nested");
        fs::create_dir_all(&global_dir).expect("create global dir");
        fs::create_dir_all(&nested).expect("create workspace");

        fs::write(global_dir.join("AGENTS.md"), "GLOBAL RULES").expect("write global agents");
        fs::write(workspace.join("AGENTS.md"), "WORKSPACE RULES").expect("write workspace agents");

        let system_prompt_path = dir.path().join("system.txt");
        let append_prompt_path = dir.path().join("append.txt");
        fs::write(&system_prompt_path, "BASE PROMPT").expect("write system prompt");
        fs::write(&append_prompt_path, "APPEND PROMPT").expect("write append prompt");

        let prompt = build_system_prompt(
            Some(system_prompt_path.to_str().expect("system prompt path")),
            Some(append_prompt_path.to_str().expect("append prompt path")),
            &nested,
            Some("\nSKILLS PROMPT"),
            &global_dir,
            Path::new("/package"),
            true,
            true,
        );

        assert!(prompt.starts_with("BASE PROMPT"));
        assert!(prompt.contains("APPEND PROMPT"));
        assert!(prompt.contains("GLOBAL RULES"));
        assert!(prompt.contains("WORKSPACE RULES"));
        assert!(prompt.contains("SKILLS PROMPT"));
        assert!(prompt.contains("Current date and time: <TIMESTAMP>"));
        assert!(prompt.contains("Current working directory: <CWD>"));
    }

    #[test]
    fn update_session_for_selection_records_model_and_thinking_once() {
        let mut session = Session::in_memory();
        let selection = ModelSelection {
            model_entry: test_model_entry("gpt-5.4", "openai", true),
            thinking_level: model::ThinkingLevel::High,
        };

        update_session_for_selection(&mut session, &selection);
        update_session_for_selection(&mut session, &selection);

        assert_eq!(session.header.provider.as_deref(), Some("openai"));
        assert_eq!(session.header.model_id.as_deref(), Some("gpt-5.4"));
        assert_eq!(session.header.thinking_level.as_deref(), Some("high"));
        assert_eq!(session.entries.len(), 2);
    }

    #[test]
    fn build_stream_options_uses_selection_headers_session_and_budgets() {
        let mut entry = test_model_entry("gpt-5.4", "openai", true);
        entry
            .headers
            .insert("x-test-header".to_string(), "value".to_string());
        let selection = ModelSelection {
            model_entry: entry,
            thinking_level: model::ThinkingLevel::Medium,
        };
        let session = Session::in_memory();
        let config = Config {
            thinking_budgets: Some(ConfigThinkingBudgets {
                minimal: Some(10),
                low: Some(20),
                medium: Some(30),
                high: Some(40),
                xhigh: Some(50),
            }),
            ..Config::default()
        };

        let options =
            build_stream_options(&config, Some("secret".to_string()), &selection, &session);

        assert_eq!(options.api_key.as_deref(), Some("secret"));
        assert_eq!(
            options.headers.get("x-test-header").map(String::as_str),
            Some("value")
        );
        assert_eq!(
            options.session_id.as_deref(),
            Some(session.header.id.as_str())
        );
        assert_eq!(options.thinking_level, Some(model::ThinkingLevel::Medium));

        let budgets = options.thinking_budgets.expect("thinking budgets");
        assert_eq!(budgets.minimal, 10);
        assert_eq!(budgets.low, 20);
        assert_eq!(budgets.medium, 30);
        assert_eq!(budgets.high, 40);
        assert_eq!(budgets.xhigh, 50);
    }

    #[test]
    fn render_session_html_matches_session_export() {
        let session = Session::in_memory();
        assert_eq!(render_session_html(&session), session.to_html());
    }

    #[test]
    fn clamp_thinking_level_returns_off_for_non_reasoning_models() {
        let model_entry = test_model_entry("gateway-lite", "gateway", false);
        let clamped = model_entry.clamp_thinking_level(model::ThinkingLevel::High);
        assert_eq!(clamped, model::ThinkingLevel::Off);
    }

    #[test]
    fn clamp_thinking_level_clamps_xhigh_for_unsupported_models() {
        let model_entry = test_model_entry("gpt-4.1", "openai", true);
        let clamped = model_entry.clamp_thinking_level(model::ThinkingLevel::XHigh);
        assert_eq!(clamped, model::ThinkingLevel::High);
    }

    #[test]
    fn clamp_thinking_level_keeps_xhigh_for_supported_models() {
        let model_entry = test_model_entry("gpt-5.4", "openai", true);
        let clamped = model_entry.clamp_thinking_level(model::ThinkingLevel::XHigh);
        assert_eq!(clamped, model::ThinkingLevel::XHigh);
    }
}
