//! Resource path resolution for skills and prompt templates.
//!
//! The headless MVP no longer supports the historical package installation
//! surface. This module is intentionally narrow: it resolves local resource
//! roots from settings and standard directories so [`crate::resources`] can
//! load markdown skills and prompt templates.

use crate::config::Config;
use crate::error::Result;
use serde_json::Value;
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PackageScope {
    User,
    Project,
    Temporary,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResourceOrigin {
    TopLevel,
    Package,
}

#[derive(Debug, Clone)]
pub struct PathMetadata {
    pub source: String,
    pub scope: PackageScope,
    pub origin: ResourceOrigin,
    pub base_dir: Option<PathBuf>,
}

#[derive(Debug, Clone)]
pub struct ResolvedResource {
    pub path: PathBuf,
    pub enabled: bool,
    pub metadata: PathMetadata,
}

#[derive(Debug, Clone, Default)]
pub struct ResolvedPaths {
    pub skills: Vec<ResolvedResource>,
    pub prompts: Vec<ResolvedResource>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct SettingsSnapshot {
    skills: Vec<String>,
    prompts: Vec<String>,
}

#[derive(Debug, Clone)]
struct ResolveRoots {
    global_settings_path: PathBuf,
    project_settings_path: PathBuf,
    global_base_dir: PathBuf,
    project_base_dir: PathBuf,
    project_settings_enabled: bool,
}

impl ResolveRoots {
    fn from_env(cwd: &Path) -> Self {
        let override_path = Config::config_path_override_from_env(cwd);
        Self {
            global_settings_path: override_path
                .clone()
                .unwrap_or_else(|| Config::global_dir().join("settings.json")),
            project_settings_path: cwd.join(Config::project_dir()).join("settings.json"),
            global_base_dir: Config::global_dir(),
            project_base_dir: cwd.join(Config::project_dir()),
            project_settings_enabled: override_path.is_none(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct PackageManager {
    cwd: PathBuf,
}

impl PackageManager {
    pub const fn new(cwd: PathBuf) -> Self {
        Self { cwd }
    }

    pub async fn resolve_active_resources(&self) -> Result<ResolvedPaths> {
        self.resolve_with_roots(&ResolveRoots::from_env(&self.cwd))
    }

    fn resolve_with_roots(&self, roots: &ResolveRoots) -> Result<ResolvedPaths> {
        let global = read_settings_snapshot(&roots.global_settings_path)?;
        let project = if roots.project_settings_enabled {
            read_settings_snapshot(&roots.project_settings_path)?
        } else {
            SettingsSnapshot::default()
        };

        let mut resolved = ResolvedPaths::default();
        let mut seen_skills = HashSet::new();
        let mut seen_prompts = HashSet::new();

        let global_metadata = PathMetadata {
            source: "settings".to_string(),
            scope: PackageScope::User,
            origin: ResourceOrigin::TopLevel,
            base_dir: Some(roots.global_base_dir.clone()),
        };
        let project_metadata = PathMetadata {
            source: "settings".to_string(),
            scope: PackageScope::Project,
            origin: ResourceOrigin::TopLevel,
            base_dir: Some(roots.project_base_dir.clone()),
        };

        append_setting_entries(
            &global.skills,
            &roots.global_base_dir,
            &global_metadata,
            &mut seen_skills,
            &mut resolved.skills,
        );
        append_setting_entries(
            &global.prompts,
            &roots.global_base_dir,
            &global_metadata,
            &mut seen_prompts,
            &mut resolved.prompts,
        );

        if roots.project_settings_enabled {
            append_setting_entries(
                &project.skills,
                &roots.project_base_dir,
                &project_metadata,
                &mut seen_skills,
                &mut resolved.skills,
            );
            append_setting_entries(
                &project.prompts,
                &roots.project_base_dir,
                &project_metadata,
                &mut seen_prompts,
                &mut resolved.prompts,
            );
        }

        append_auto_dir(
            &roots.global_base_dir.join("skills"),
            &PathMetadata {
                source: "auto".to_string(),
                ..global_metadata.clone()
            },
            &mut seen_skills,
            &mut resolved.skills,
        );
        append_auto_dir(
            &roots.global_base_dir.join("prompts"),
            &PathMetadata {
                source: "auto".to_string(),
                ..global_metadata
            },
            &mut seen_prompts,
            &mut resolved.prompts,
        );

        if roots.project_settings_enabled {
            append_auto_dir(
                &roots.project_base_dir.join("skills"),
                &PathMetadata {
                    source: "auto".to_string(),
                    ..project_metadata.clone()
                },
                &mut seen_skills,
                &mut resolved.skills,
            );
            append_auto_dir(
                &roots.project_base_dir.join("prompts"),
                &PathMetadata {
                    source: "auto".to_string(),
                    ..project_metadata
                },
                &mut seen_prompts,
                &mut resolved.prompts,
            );
        }

        Ok(resolved)
    }
}

fn append_setting_entries(
    entries: &[String],
    base_dir: &Path,
    metadata: &PathMetadata,
    seen: &mut HashSet<String>,
    output: &mut Vec<ResolvedResource>,
) {
    for entry in entries {
        let trimmed = entry.trim();
        if trimmed.is_empty() {
            continue;
        }
        let path = resolve_setting_path(base_dir, trimmed);
        if !path.exists() {
            continue;
        }
        push_unique(path, metadata, seen, output);
    }
}

fn append_auto_dir(
    path: &Path,
    metadata: &PathMetadata,
    seen: &mut HashSet<String>,
    output: &mut Vec<ResolvedResource>,
) {
    if path.exists() {
        push_unique(path.to_path_buf(), metadata, seen, output);
    }
}

fn push_unique(
    path: PathBuf,
    metadata: &PathMetadata,
    seen: &mut HashSet<String>,
    output: &mut Vec<ResolvedResource>,
) {
    let key = canonical_identity_path(&path).to_string_lossy().to_string();
    if seen.insert(key) {
        output.push(ResolvedResource {
            path,
            enabled: true,
            metadata: metadata.clone(),
        });
    }
}

fn resolve_setting_path(base_dir: &Path, raw: &str) -> PathBuf {
    let candidate = Path::new(raw);
    if candidate.is_absolute() {
        candidate.to_path_buf()
    } else {
        base_dir.join(candidate)
    }
}

fn canonical_identity_path(path: &Path) -> PathBuf {
    fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

fn read_settings_snapshot(path: &Path) -> Result<SettingsSnapshot> {
    let value = read_settings_json(path)?;
    Ok(SettingsSnapshot {
        skills: extract_string_array(value.get("skills")),
        prompts: extract_string_array(value.get("prompts")),
    })
}

fn read_settings_json(path: &Path) -> Result<Value> {
    if !path.exists() {
        return Ok(Value::Object(Default::default()));
    }

    let content = fs::read_to_string(path)?;
    if content.trim().is_empty() {
        return Ok(Value::Object(Default::default()));
    }

    Ok(serde_json::from_str(&content)?)
}

fn extract_string_array(value: Option<&Value>) -> Vec<String> {
    match value {
        Some(Value::String(s)) => vec![s.clone()],
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect(),
        _ => Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write_json(path: &Path, contents: &str) {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).expect("create parent");
        }
        fs::write(path, contents).expect("write file");
    }

    #[test]
    fn resolve_active_resources_collects_global_and_project_entries() {
        let temp = tempfile::tempdir().expect("tempdir");
        let cwd = temp.path().join("workspace");
        let global_dir = temp.path().join("global");
        fs::create_dir_all(&cwd).expect("create cwd");
        fs::create_dir_all(&global_dir).expect("create global");

        let project_skill = cwd.join(".prehen-agent/skills/review/SKILL.md");
        let global_prompt = global_dir.join("prompts/review.md");
        write_json(
            &project_skill,
            "---\nname: review\ndescription: review\n---\n",
        );
        write_json(&global_prompt, "---\ndescription: review\n---\n");
        write_json(
            &global_dir.join("settings.json"),
            r#"{"skills":["skills/review"],"prompts":["prompts/review.md"]}"#,
        );
        write_json(
            &cwd.join(".prehen-agent/settings.json"),
            r#"{"skills":["skills/review"]}"#,
        );

        let roots = ResolveRoots {
            global_settings_path: global_dir.join("settings.json"),
            project_settings_path: cwd.join(".prehen-agent/settings.json"),
            global_base_dir: global_dir.clone(),
            project_base_dir: cwd.join(".prehen-agent"),
            project_settings_enabled: true,
        };

        let resolved = PackageManager::new(cwd)
            .resolve_with_roots(&roots)
            .expect("resolve");

        assert!(
            resolved
                .skills
                .iter()
                .any(|entry| entry.metadata.scope == PackageScope::Project),
            "expected at least one project-scoped skill root"
        );
        assert!(
            resolved
                .prompts
                .iter()
                .any(|entry| entry.metadata.scope == PackageScope::User),
            "expected at least one user-scoped prompt root"
        );
    }

    #[test]
    fn resolve_active_resources_ignores_missing_entries() {
        let temp = tempfile::tempdir().expect("tempdir");
        let cwd = temp.path().join("workspace");
        let global_dir = temp.path().join("global");
        fs::create_dir_all(&cwd).expect("create cwd");
        fs::create_dir_all(&global_dir).expect("create global");
        write_json(
            &global_dir.join("settings.json"),
            r#"{"skills":["missing"],"prompts":["also-missing.md"]}"#,
        );

        let roots = ResolveRoots {
            global_settings_path: global_dir.join("settings.json"),
            project_settings_path: cwd.join(".prehen-agent/settings.json"),
            global_base_dir: global_dir,
            project_base_dir: cwd,
            project_settings_enabled: true,
        };

        let resolved = PackageManager::new(PathBuf::from("."))
            .resolve_with_roots(&roots)
            .expect("resolve");

        assert!(resolved.skills.is_empty());
        assert!(resolved.prompts.is_empty());
    }

    #[test]
    fn resolve_active_resources_honors_config_override_mode() {
        let temp = tempfile::tempdir().expect("tempdir");
        let cwd = temp.path().join("workspace");
        let global_dir = temp.path().join("global");
        fs::create_dir_all(&cwd).expect("create cwd");
        fs::create_dir_all(&global_dir).expect("create global");

        write_json(
            &global_dir.join("settings.json"),
            r#"{"skills":["skills/from-global"]}"#,
        );
        write_json(
            &cwd.join(".prehen-agent/settings.json"),
            r#"{"skills":["skills/from-project"]}"#,
        );
        write_json(
            &global_dir.join("skills/from-global/SKILL.md"),
            "---\nname: global\ndescription: global\n---\n",
        );
        write_json(
            &cwd.join(".prehen-agent/skills/from-project/SKILL.md"),
            "---\nname: project\ndescription: project\n---\n",
        );

        let roots = ResolveRoots {
            global_settings_path: global_dir.join("settings.json"),
            project_settings_path: cwd.join(".prehen-agent/settings.json"),
            global_base_dir: global_dir,
            project_base_dir: cwd,
            project_settings_enabled: false,
        };

        let resolved = PackageManager::new(PathBuf::from("."))
            .resolve_with_roots(&roots)
            .expect("resolve");

        assert!(
            resolved
                .skills
                .iter()
                .all(|entry| entry.metadata.scope == PackageScope::User),
            "override mode should suppress project-scoped resource roots"
        );
    }
}
