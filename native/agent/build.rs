use vergen_gix::{BuildBuilder, CargoBuilder, Emitter, GixBuilder, RustcBuilder};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let build = BuildBuilder::default().build_timestamp(true).build()?;
    let cargo = CargoBuilder::default().target_triple(true).build()?;
    let gix = GixBuilder::default().sha(true).dirty(true).build()?;
    let rustc = RustcBuilder::default().semver(true).build()?;

    let mut emitter = Emitter::default();
    // Offloaded builds can temporarily miss git objects and trigger fallback warnings.
    // Keep default env fallbacks, but suppress warning noise in build output.
    emitter
        .quiet()
        .add_instructions(&build)?
        .add_instructions(&cargo)?
        .add_instructions(&gix)?
        .add_instructions(&rustc)?
        .emit()?;

    stage_nif_artifact_link()?;

    Ok(())
}

fn stage_nif_artifact_link() -> Result<(), Box<dyn std::error::Error>> {
    let manifest_dir = std::path::PathBuf::from(std::env::var("CARGO_MANIFEST_DIR")?);
    let repo_root = manifest_dir
        .parent()
        .and_then(std::path::Path::parent)
        .ok_or("failed to resolve repository root from native/agent manifest path")?;
    let profile = std::env::var("PROFILE")?;
    let target_filename = format!("libprehen_agent{}", source_library_suffix());
    let source_path = manifest_dir
        .join("target")
        .join(profile)
        .join(target_filename);
    let native_dir = repo_root.join("priv/native");
    let staged_path = native_dir.join(staged_library_name());

    std::fs::create_dir_all(&native_dir)?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::symlink;

        let relative_source = pathdiff::diff_paths(&source_path, &native_dir)
            .ok_or("failed to compute relative path for staged NIF")?;

        match std::fs::read_link(&staged_path) {
            Ok(existing) if existing == relative_source => return Ok(()),
            Ok(_) => {
                let _ = std::fs::remove_file(&staged_path);
            }
            Err(_) => {
                if staged_path.exists() {
                    let _ = std::fs::remove_file(&staged_path);
                }
            }
        }

        symlink(relative_source, &staged_path)?;
    }

    #[cfg(not(unix))]
    {
        let _ = staged_path;
    }

    Ok(())
}

fn source_library_suffix() -> &'static str {
    if cfg!(target_os = "macos") {
        ".dylib"
    } else if cfg!(target_os = "windows") {
        ".dll"
    } else {
        ".so"
    }
}

fn staged_library_name() -> &'static str {
    if cfg!(target_os = "windows") {
        "prehen-agent.dll"
    } else {
        "prehen-agent.so"
    }
}
