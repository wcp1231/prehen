//! Prehen Agent - Headless MVP agent CLI

#![forbid(unsafe_code)]

use std::path::{Path, PathBuf};

use anyhow::{Result, bail};
use clap::error::ErrorKind;
use prehen_agent::cli;
use prehen_agent::embed::run_with_runtime;
use prehen_agent::session::Session;

const EXIT_CODE_FAILURE: i32 = 1;
const EXIT_CODE_USAGE: i32 = 2;
const USAGE_ERROR_PATTERNS: &[&str] = &["missing command"];

fn main() {
    if let Err(err) = main_impl() {
        let exit_code = exit_code_for_error(&err);
        print_error_with_hints(&err);
        std::process::exit(exit_code);
    }
}

fn main_impl() -> Result<()> {
    let Some(cli) = parse_cli_from_env()? else {
        return Ok(());
    };

    if cli.version {
        print_version();
        return Ok(());
    }

    if let Some(input_path) = cli.export.clone() {
        let output_path =
            run_with_runtime(move |_| async move { export_session(&input_path, None).await })?;
        println!("Exported to: {}", output_path.display());
        return Ok(());
    }

    match cli.command.clone() {
        Some(cli::Commands::Run(run)) => {
            let cli = cli;
            run_with_runtime(move |runtime_handle| async move {
                prehen_agent::headless::run_from_cli(&run, &cli, runtime_handle)
                    .await
                    .map_err(anyhow::Error::from)
            })?;
        }
        None => bail!(cli::MISSING_COMMAND_MESSAGE),
    }

    Ok(())
}

fn parse_cli_args(raw_args: Vec<String>) -> Result<Option<cli::Cli>> {
    match cli::Cli::try_parse_from(raw_args) {
        Ok(parsed) => Ok(Some(parsed)),
        Err(err) => {
            if matches!(
                err.kind(),
                ErrorKind::DisplayHelp | ErrorKind::DisplayVersion
            ) {
                err.print()?;
                return Ok(None);
            }
            Err(anyhow::Error::new(err))
        }
    }
}

fn parse_cli_from_env() -> Result<Option<cli::Cli>> {
    parse_cli_args(std::env::args().collect())
}

fn print_error_with_hints(err: &anyhow::Error) {
    for cause in err.chain() {
        if let Some(pi_error) = cause.downcast_ref::<prehen_agent::error::Error>() {
            eprint!(
                "{}",
                prehen_agent::error_hints::format_error_with_hints(pi_error)
            );
            return;
        }
    }

    eprintln!("{err:?}");
}

fn exit_code_for_error(err: &anyhow::Error) -> i32 {
    if is_usage_error(err) {
        EXIT_CODE_USAGE
    } else {
        EXIT_CODE_FAILURE
    }
}

fn is_usage_error(err: &anyhow::Error) -> bool {
    if err
        .chain()
        .any(|cause| cause.downcast_ref::<clap::Error>().is_some())
    {
        return true;
    }

    if err.chain().any(|cause| {
        cause
            .downcast_ref::<prehen_agent::error::Error>()
            .is_some_and(|pi_error| matches!(pi_error, prehen_agent::error::Error::Validation(_)))
    }) {
        return true;
    }

    let message = err.to_string().to_ascii_lowercase();
    USAGE_ERROR_PATTERNS
        .iter()
        .any(|pattern| message.contains(pattern))
}

fn print_version() {
    println!(
        "prehen-agent {} ({} {})",
        env!("CARGO_PKG_VERSION"),
        option_env!("VERGEN_GIT_SHA").unwrap_or("unknown"),
        option_env!("VERGEN_BUILD_TIMESTAMP").unwrap_or(""),
    );
}

async fn export_session(input_path: &str, output_path: Option<&str>) -> Result<PathBuf> {
    let input = Path::new(input_path);
    if !input.exists() {
        bail!("File not found: {input_path}");
    }

    let session = Session::open(input_path).await?;
    let html = prehen_agent::app::render_session_html(&session);
    let output_path = output_path.map_or_else(|| default_export_path(input), PathBuf::from);

    if let Some(parent) = output_path.parent()
        && !parent.as_os_str().is_empty()
    {
        asupersync::fs::create_dir_all(parent).await?;
    }
    asupersync::fs::write(&output_path, html).await?;
    Ok(output_path)
}

fn default_export_path(input: &Path) -> PathBuf {
    let basename = input
        .file_stem()
        .and_then(|stem| stem.to_str())
        .unwrap_or("session");
    PathBuf::from(format!("prehen-agent-session-{basename}.html"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use anyhow::anyhow;

    #[test]
    fn exit_code_classifier_marks_usage_errors() {
        let usage_err = anyhow!("Missing command.");
        assert_eq!(exit_code_for_error(&usage_err), EXIT_CODE_USAGE);

        let validation_err =
            anyhow::Error::new(prehen_agent::error::Error::validation("bad input"));
        assert_eq!(exit_code_for_error(&validation_err), EXIT_CODE_USAGE);
    }

    #[test]
    fn exit_code_classifier_defaults_to_general_failure() {
        let runtime_err = anyhow::Error::new(prehen_agent::error::Error::auth("missing key"));
        assert_eq!(exit_code_for_error(&runtime_err), EXIT_CODE_FAILURE);
    }

    #[test]
    fn default_export_path_uses_session_stem() {
        let path = Path::new("/tmp/example-session.jsonl");
        assert_eq!(
            default_export_path(path),
            PathBuf::from("prehen-agent-session-example-session.html")
        );
    }
}
