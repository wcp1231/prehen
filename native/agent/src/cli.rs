//! CLI argument parsing using Clap.

use clap::{CommandFactory, Parser, Subcommand};
use std::ffi::OsString;
use std::path::PathBuf;

pub const ROOT_SUBCOMMANDS: &[&str] = &["run"];
pub const MISSING_COMMAND_MESSAGE: &str = "Missing command. Use `prehen-agent run --stdio-json --model <provider/model> --session-dir <path> --session-id <id> --workspace <path> --system-prompt <prompt>` or `prehen-agent --export <session-file>`.";

#[derive(Debug, Clone)]
pub struct Cli {
    pub version: bool,
    pub thinking: Option<String>,
    pub verbose: bool,
    pub skill: Vec<String>,
    pub no_skills: bool,
    pub prompt_template: Vec<String>,
    pub no_prompt_templates: bool,
    pub hide_cwd_in_prompt: bool,
    pub export: Option<String>,
    pub command: Option<Commands>,
}

impl Cli {
    pub fn parse_from<I, T>(itr: I) -> Self
    where
        I: IntoIterator<Item = T>,
        T: Into<OsString> + Clone,
    {
        Self::try_parse_from(itr).unwrap_or_else(|err| err.exit())
    }

    pub fn try_parse_from<I, T>(itr: I) -> std::result::Result<Self, clap::Error>
    where
        I: IntoIterator<Item = T>,
        T: Into<OsString> + Clone,
    {
        RawCli::try_parse_from(itr).map(Into::into)
    }
}

impl CommandFactory for Cli {
    fn command() -> clap::Command {
        RawCli::command()
    }

    fn command_for_update() -> clap::Command {
        RawCli::command_for_update()
    }
}

#[derive(Parser, Debug, Clone)]
#[command(name = "prehen-agent")]
#[command(version, about, long_about = None, disable_version_flag = true)]
#[command(after_help = "Examples:
  prehen-agent run --stdio-json --model <provider>/<model> --session-dir <path> --session-id <id> --workspace <path> --system-prompt <prompt>  Start headless session
  prehen-agent --export <session-file>                                                                                                   Export session HTML
")]
struct RawCli {
    /// Print version information
    #[arg(short = 'v', long)]
    version: bool,

    /// Extended thinking level
    #[arg(long, value_parser = ["off", "minimal", "low", "medium", "high", "xhigh"])]
    thinking: Option<String>,

    /// Force verbose startup
    #[arg(long)]
    verbose: bool,

    /// Load skill file/directory (can use multiple times)
    #[arg(long, action = clap::ArgAction::Append)]
    skill: Vec<String>,

    /// Disable skill discovery
    #[arg(long)]
    no_skills: bool,

    /// Load prompt template file/directory (can use multiple times)
    #[arg(long, action = clap::ArgAction::Append)]
    prompt_template: Vec<String>,

    /// Disable prompt template discovery
    #[arg(long)]
    no_prompt_templates: bool,

    /// Hide the current working directory from the system prompt.
    #[arg(long, env = "PREHEN_AGENT_HIDE_CWD_IN_PROMPT")]
    hide_cwd_in_prompt: bool,

    /// Input session file path to export as HTML
    #[arg(long)]
    export: Option<String>,

    #[command(subcommand)]
    command: Option<Commands>,
}

impl From<RawCli> for Cli {
    fn from(raw: RawCli) -> Self {
        Self {
            version: raw.version,
            thinking: raw.thinking,
            verbose: raw.verbose,
            skill: raw.skill,
            no_skills: raw.no_skills,
            prompt_template: raw.prompt_template,
            no_prompt_templates: raw.no_prompt_templates,
            hide_cwd_in_prompt: raw.hide_cwd_in_prompt,
            export: raw.export,
            command: raw.command,
        }
    }
}

#[derive(clap::Args, Debug, Clone)]
pub struct RunCommand {
    #[arg(long)]
    pub stdio_json: bool,

    #[arg(long)]
    pub model: String,

    #[arg(long = "session-dir")]
    pub session_dir: PathBuf,

    #[arg(long = "session-id")]
    pub session_id: String,

    #[arg(long)]
    pub workspace: PathBuf,

    #[arg(long = "system-prompt")]
    pub system_prompt: String,

    #[arg(long = "mcp-url", action = clap::ArgAction::Append)]
    pub mcp_url: Vec<String>,

    #[arg(long = "mcp-token", action = clap::ArgAction::Append)]
    pub mcp_token: Vec<String>,
}

#[derive(Subcommand, Debug, Clone)]
pub enum Commands {
    /// Start the headless stdio JSON agent loop
    Run(RunCommand),
}

#[cfg(test)]
mod tests {
    use super::{Cli, Commands, ROOT_SUBCOMMANDS};
    use clap::CommandFactory;
    use std::path::PathBuf;

    #[test]
    fn parse_run_command() {
        let cli = Cli::parse_from([
            "prehen-agent",
            "run",
            "--stdio-json",
            "--model",
            "openai/gpt-5.4",
            "--session-dir",
            "/tmp/sessions",
            "--session-id",
            "s",
            "--workspace",
            "/tmp/w",
            "--system-prompt",
            "You are Prehen Agent.",
        ]);

        match cli.command {
            Some(Commands::Run(run)) => {
                assert!(run.stdio_json);
                assert_eq!(run.model, "openai/gpt-5.4");
                assert_eq!(run.session_dir, PathBuf::from("/tmp/sessions"));
                assert_eq!(run.session_id, "s");
                assert_eq!(run.workspace, PathBuf::from("/tmp/w"));
                assert_eq!(run.system_prompt, "You are Prehen Agent.");
            }
            other => panic!("expected Commands::Run, got {other:?}"),
        }
    }

    #[test]
    fn parse_export_without_subcommand() {
        let cli = Cli::parse_from(["prehen-agent", "--export", "/tmp/session.jsonl"]);
        assert_eq!(cli.export.as_deref(), Some("/tmp/session.jsonl"));
        assert!(cli.command.is_none());
    }

    #[test]
    fn multiple_skills_and_prompt_templates() {
        let cli = Cli::parse_from([
            "prehen-agent",
            "--skill",
            "a.md",
            "--skill",
            "b.md",
            "--prompt-template",
            "c.md",
            "--prompt-template",
            "d.md",
        ]);

        assert_eq!(cli.skill, vec!["a.md", "b.md"]);
        assert_eq!(cli.prompt_template, vec!["c.md", "d.md"]);
    }

    #[test]
    fn root_positional_input_is_rejected() {
        let err = Cli::try_parse_from(["prehen-agent", "hello"])
            .expect_err("root positional should fail");
        let rendered = err.to_string();
        assert!(
            rendered.contains("unrecognized")
                || rendered.contains("unexpected")
                || rendered.contains("subcommand"),
            "unexpected clap error: {rendered}"
        );
    }

    #[test]
    fn legacy_root_flags_are_rejected_by_clap() {
        for args in [
            &["prehen-agent", "--model", "openai/gpt-5.4"][..],
            &["prehen-agent", "--base-url", "https://gateway.example/v1"][..],
            &["prehen-agent", "--protocol", "openai-responses"][..],
            &["prehen-agent", "--api-key", "secret"][..],
            &["prehen-agent", "--system-prompt", "legacy-root"][..],
            &["prehen-agent", "--append-system-prompt", "legacy-append"][..],
        ] {
            assert!(
                Cli::try_parse_from(args).is_err(),
                "expected clap rejection for {args:?}"
            );
        }
    }

    #[test]
    fn removed_provider_catalog_and_tool_flags_are_rejected_by_clap() {
        for args in [
            &["prehen-agent", "--provider", "openai"][..],
            &["prehen-agent", "--models", "gpt-*"][..],
            &["prehen-agent", "--list-models"][..],
            &["prehen-agent", "--list-providers"][..],
            &["prehen-agent", "--tools", "read"][..],
            &["prehen-agent", "--no-tools"][..],
        ] {
            assert!(
                Cli::try_parse_from(args).is_err(),
                "expected clap rejection for {args:?}"
            );
        }
    }

    #[test]
    fn root_subcommands_constant_matches_clap_parser() {
        let mut actual = Cli::command()
            .get_subcommands()
            .map(|command| command.get_name().to_string())
            .collect::<Vec<_>>();
        actual.sort();

        let mut expected = ROOT_SUBCOMMANDS
            .iter()
            .map(|name| (*name).to_string())
            .collect::<Vec<_>>();
        expected.sort();

        assert_eq!(expected, actual);
    }
}
