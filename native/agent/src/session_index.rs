//! JSON-backed session index derived from JSONL sessions.

use crate::config::Config;
use crate::error::{Error, Result};
use crate::session::{Session, SessionEntry, SessionHeader};
use fs4::fs_std::FileExt;
use serde::{Deserialize, Serialize};
use std::borrow::Borrow;
use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const DEFAULT_PERSISTED_SESSION_RETENTION_MS: i64 = 7 * 24 * 60 * 60 * 1000;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionMeta {
    pub path: String,
    pub id: String,
    pub cwd: String,
    pub timestamp: String,
    pub message_count: u64,
    pub last_modified_ms: i64,
    pub size_bytes: u64,
    pub name: Option<String>,
}

impl SessionMeta {
    pub fn workspace(&self) -> &str {
        &self.cwd
    }
}

#[derive(Debug, Clone)]
pub struct SessionIndex {
    index_path: PathBuf,
    lock_path: PathBuf,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct SessionIndexFile {
    version: u32,
    last_sync_epoch_ms: Option<i64>,
    sessions: Vec<SessionMeta>,
}

impl SessionIndexFile {
    fn new() -> Self {
        Self {
            version: 1,
            last_sync_epoch_ms: None,
            sessions: Vec::new(),
        }
    }

    fn upsert(&mut self, meta: SessionMeta) {
        if let Some(existing) = self
            .sessions
            .iter_mut()
            .find(|entry| entry.path == meta.path)
        {
            *existing = meta;
        } else {
            self.sessions.push(meta);
        }
        self.last_sync_epoch_ms = Some(current_epoch_ms_i64());
    }

    fn delete_path(&mut self, path: &str) {
        self.sessions.retain(|entry| entry.path != path);
        self.last_sync_epoch_ms = Some(current_epoch_ms_i64());
    }
}

impl SessionIndex {
    pub fn new() -> Self {
        let root = Config::sessions_dir();
        Self::for_sessions_root(&root)
    }

    pub fn for_sessions_root(root: &Path) -> Self {
        Self {
            index_path: root.join("index.json"),
            lock_path: root.join("session-index.lock"),
        }
    }

    pub fn index_session(&self, session: &Session) -> Result<()> {
        let Some(path) = session.path.as_ref() else {
            return Ok(());
        };

        let meta = build_meta(path, &session.header, &session.entries)?;
        self.upsert_meta(meta)
    }

    pub fn index_session_snapshot(
        &self,
        path: &Path,
        header: &SessionHeader,
        message_count: u64,
        name: Option<String>,
    ) -> Result<()> {
        let (last_modified_ms, size_bytes) = session_file_stats(path)?;
        let meta = SessionMeta {
            path: path.display().to_string(),
            id: header.id.clone(),
            cwd: header.cwd.clone(),
            timestamp: header.timestamp.clone(),
            message_count,
            last_modified_ms,
            size_bytes,
            name,
        };
        self.upsert_meta(meta)
    }

    pub(crate) fn upsert_session_meta(&self, meta: SessionMeta) -> Result<()> {
        self.upsert_meta(meta)
    }

    fn upsert_meta(&self, meta: SessionMeta) -> Result<()> {
        self.with_lock_mut(|index| {
            index.upsert(meta);
            Ok(())
        })
    }

    pub fn list_sessions_for_workspace(&self, workspace: Option<&str>) -> Result<Vec<SessionMeta>> {
        let (sessions, expired_paths) = self.with_lock_mut(|index| {
            let previous_len = index.sessions.len();
            let mut expired_paths = Vec::new();
            index.sessions.retain(|meta| {
                if session_last_modified_is_expired(meta.last_modified_ms) {
                    expired_paths.push(PathBuf::from(&meta.path));
                    false
                } else {
                    true
                }
            });

            if index.sessions.len() != previous_len {
                index.last_sync_epoch_ms = Some(current_epoch_ms_i64());
            }

            let mut sessions = index
                .sessions
                .iter()
                .filter(|meta| workspace.is_none_or(|value| meta.workspace() == value))
                .cloned()
                .collect::<Vec<_>>();
            sessions.sort_by_key(|entry| std::cmp::Reverse(entry.last_modified_ms));
            Ok((sessions, expired_paths))
        })?;

        prune_expired_session_paths(
            &expired_paths,
            "Failed to delete expired session file while pruning session index",
        );

        Ok(sessions)
    }

    pub fn list_sessions(&self, cwd: Option<&str>) -> Result<Vec<SessionMeta>> {
        self.list_sessions_for_workspace(cwd)
    }

    pub fn delete_session_path(&self, path: &Path) -> Result<()> {
        let path = path.display().to_string();
        self.with_lock_mut(|index| {
            index.delete_path(&path);
            Ok(())
        })
    }

    pub fn reindex_all(&self) -> Result<()> {
        let sessions_root = self.sessions_root();
        if !sessions_root.exists() {
            return Ok(());
        }

        let mut metas = Vec::new();
        let mut expired_paths = Vec::new();
        for entry in walk_sessions(sessions_root) {
            let Ok(path) = entry else { continue };
            match session_file_stats(&path) {
                Ok((last_modified_ms, _)) if session_last_modified_is_expired(last_modified_ms) => {
                    expired_paths.push(path);
                    continue;
                }
                Ok(_) | Err(_) => {}
            }
            if let Ok(meta) = build_meta_from_file(&path) {
                metas.push(meta);
            }
        }
        metas.sort_by_key(|entry| std::cmp::Reverse(entry.last_modified_ms));

        self.with_lock_mut(|index| {
            index.version = 1;
            index.last_sync_epoch_ms = Some(current_epoch_ms_i64());
            index.sessions = metas;
            Ok(())
        })?;

        prune_expired_session_paths(
            &expired_paths,
            "Failed to delete expired session file during reindex",
        );

        Ok(())
    }

    pub fn should_reindex(&self, max_age: Duration) -> bool {
        let Ok(index) = self.read_index_file() else {
            return true;
        };
        match index.last_sync_epoch_ms {
            Some(epoch_ms) => epoch_ms_is_stale(epoch_ms, max_age),
            None => true,
        }
    }

    pub fn reindex_if_stale(&self, max_age: Duration) -> Result<bool> {
        if !self.should_reindex(max_age) {
            return Ok(false);
        }
        self.reindex_all()?;
        Ok(true)
    }

    fn with_lock<T>(&self, f: impl FnOnce(&SessionIndexFile) -> Result<T>) -> Result<T> {
        let lock_file = self.open_lock_file()?;
        let _lock = lock_file_guard(&lock_file, Duration::from_secs(5))?;
        let index = self.read_index_file()?;
        f(&index)
    }

    fn with_lock_mut<T>(&self, f: impl FnOnce(&mut SessionIndexFile) -> Result<T>) -> Result<T> {
        let lock_file = self.open_lock_file()?;
        let _lock = lock_file_guard(&lock_file, Duration::from_secs(5))?;
        let mut index = self.read_index_file()?;
        let result = f(&mut index)?;
        self.write_index_file(&index)?;
        Ok(result)
    }

    fn open_lock_file(&self) -> Result<File> {
        if let Some(parent) = self.index_path.parent() {
            fs::create_dir_all(parent)?;
        }
        File::options()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&self.lock_path)
            .map_err(Into::into)
    }

    fn read_index_file(&self) -> Result<SessionIndexFile> {
        if !self.index_path.exists() {
            return Ok(SessionIndexFile::new());
        }

        let file = File::open(&self.index_path)?;
        let index: SessionIndexFile = serde_json::from_reader(file)?;
        Ok(index)
    }

    fn write_index_file(&self, index: &SessionIndexFile) -> Result<()> {
        if let Some(parent) = self.index_path.parent() {
            fs::create_dir_all(parent)?;
        }
        let parent = self.index_path.parent().unwrap_or_else(|| Path::new("."));
        let mut temp_file = tempfile::NamedTempFile::new_in(parent)?;
        serde_json::to_writer_pretty(temp_file.as_file_mut(), index)?;
        temp_file.as_file_mut().sync_all()?;
        temp_file
            .persist(&self.index_path)
            .map_err(|err| Error::Io(Box::new(err.error)))?;
        Ok(())
    }

    fn sessions_root(&self) -> &Path {
        self.index_path.parent().unwrap_or_else(|| Path::new("."))
    }
}

impl Default for SessionIndex {
    fn default() -> Self {
        Self::new()
    }
}

pub(crate) fn enqueue_session_index_snapshot_update(
    sessions_root: &Path,
    path: &Path,
    header: &SessionHeader,
    message_count: u64,
    name: Option<String>,
) {
    let sessions_root = sessions_root.to_path_buf();
    let path = path.to_path_buf();
    let header = header.clone();

    if let Err(err) = SessionIndex::for_sessions_root(&sessions_root).index_session_snapshot(
        &path,
        &header,
        message_count,
        name,
    ) {
        tracing::warn!(
            sessions_root = %sessions_root.display(),
            path = %path.display(),
            error = %err,
            "Failed to update session index snapshot"
        );
    }
}

fn build_meta(
    path: &Path,
    header: &SessionHeader,
    entries: &[SessionEntry],
) -> Result<SessionMeta> {
    header
        .validate()
        .map_err(|reason| Error::session(format!("Invalid session header: {reason}")))?;
    let (message_count, name) = session_stats(entries);
    let (last_modified_ms, size_bytes) = session_file_stats(path)?;
    Ok(SessionMeta {
        path: path.display().to_string(),
        id: header.id.clone(),
        cwd: header.cwd.clone(),
        timestamp: header.timestamp.clone(),
        message_count,
        last_modified_ms,
        size_bytes,
        name,
    })
}

pub(crate) fn build_meta_from_file(path: &Path) -> Result<SessionMeta> {
    build_meta_from_jsonl(path)
}

#[derive(Deserialize)]
struct PartialEntry {
    #[serde(default)]
    r#type: String,
    #[serde(default)]
    name: Option<String>,
}

fn build_meta_from_jsonl(path: &Path) -> Result<SessionMeta> {
    let file = File::open(path)
        .map_err(|err| Error::session(format!("Read session file {}: {err}", path.display())))?;
    let reader = BufReader::new(file);
    let mut lines = reader.lines();

    let header_line = lines
        .next()
        .ok_or_else(|| Error::session(format!("Empty session file {}", path.display())))?
        .map_err(|err| Error::session(format!("Read session header {}: {err}", path.display())))?;

    let header: SessionHeader = serde_json::from_str(&header_line)
        .map_err(|err| Error::session(format!("Parse session header {}: {err}", path.display())))?;
    header.validate().map_err(|reason| {
        Error::session(format!(
            "Invalid session header {}: {reason}",
            path.display()
        ))
    })?;

    let mut message_count = 0u64;
    let mut name = None;

    for line in lines {
        let line = line.map_err(|err| {
            Error::session(format!("Read session entry line {}: {err}", path.display()))
        })?;
        if let Ok(entry) = serde_json::from_str::<PartialEntry>(&line) {
            match entry.r#type.as_str() {
                "message" => message_count += 1,
                "session_info" if entry.name.is_some() => {
                    name = entry.name;
                }
                _ => {}
            }
        }
    }

    let (last_modified_ms, size_bytes) = session_file_stats(path)?;

    Ok(SessionMeta {
        path: path.display().to_string(),
        id: header.id,
        cwd: header.cwd,
        timestamp: header.timestamp,
        message_count,
        last_modified_ms,
        size_bytes,
        name,
    })
}

fn session_stats<T>(entries: &[T]) -> (u64, Option<String>)
where
    T: Borrow<SessionEntry>,
{
    let mut message_count = 0u64;
    let mut name = None;
    for entry in entries {
        match entry.borrow() {
            SessionEntry::Message(_) => message_count += 1,
            SessionEntry::SessionInfo(info) if info.name.is_some() => {
                name.clone_from(&info.name);
            }
            _ => {}
        }
    }
    (message_count, name)
}

pub(crate) fn session_file_stats(path: &Path) -> Result<(i64, u64)> {
    let meta = fs::metadata(path)?;
    let size = meta.len();
    let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
    let millis = modified
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let ms = i64::try_from(millis).unwrap_or(i64::MAX);
    Ok((ms, size))
}

pub(crate) fn is_session_file_path(path: &Path) -> bool {
    if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
        if matches!(name, "index.json" | "session-index.lock") {
            return false;
        }
    }
    path.extension().and_then(|ext| ext.to_str()) == Some("jsonl")
}

pub(crate) fn walk_sessions(root: &Path) -> Vec<std::io::Result<PathBuf>> {
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];

    while let Some(dir) = stack.pop() {
        if let Ok(entries) = fs::read_dir(&dir) {
            for entry in entries.flatten() {
                let path = entry.path();
                let Ok(file_type) = entry.file_type() else {
                    continue;
                };

                if file_type.is_dir() {
                    stack.push(path);
                } else if file_type.is_symlink() {
                    if let Ok(meta) = fs::metadata(&path) {
                        if meta.is_file() && is_session_file_path(&path) {
                            out.push(Ok(path));
                        }
                    }
                } else if is_session_file_path(&path) {
                    out.push(Ok(path));
                }
            }
        }
    }
    out
}

fn current_epoch_ms_i64() -> i64 {
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    i64::try_from(millis).unwrap_or(i64::MAX)
}

fn persisted_session_retention_ms() -> i64 {
    std::env::var("PREHEN_AGENT_SESSION_RETENTION_MS")
        .ok()
        .and_then(|raw| raw.parse::<i64>().ok())
        .filter(|value| *value > 0)
        .unwrap_or(DEFAULT_PERSISTED_SESSION_RETENTION_MS)
}

pub(crate) fn session_last_modified_is_expired(last_modified_ms: i64) -> bool {
    current_epoch_ms_i64().saturating_sub(last_modified_ms) > persisted_session_retention_ms()
}

fn prune_expired_session_paths(paths: &[PathBuf], reason: &'static str) {
    for path in paths {
        if let Err(err) = delete_expired_session_path(path) {
            tracing::warn!(
                path = %path.display(),
                error = %err,
                reason,
                "Failed to delete expired session path"
            );
        }
    }
}

pub(crate) fn delete_expired_session_path(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(Error::Io(Box::new(err))),
    }

    let mut lock_path = path.as_os_str().to_os_string();
    lock_path.push(".lock");
    let lock_path = PathBuf::from(lock_path);

    match fs::remove_file(lock_path) {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(Error::Io(Box::new(err))),
    }

    Ok(())
}

fn epoch_ms_is_stale(epoch_ms: i64, max_age: Duration) -> bool {
    let age_ms = current_epoch_ms_i64().saturating_sub(epoch_ms);
    u128::try_from(age_ms).unwrap_or(u128::MAX) > max_age.as_millis()
}

fn lock_file_guard(file: &File, timeout: Duration) -> Result<LockGuard<'_>> {
    let start = Instant::now();
    loop {
        if matches!(FileExt::try_lock_exclusive(file), Ok(true)) {
            return Ok(LockGuard { file });
        }

        if start.elapsed() >= timeout {
            return Err(Error::session(
                "Timed out waiting for session index lock".to_string(),
            ));
        }

        std::thread::sleep(Duration::from_millis(50));
    }
}

#[derive(Debug)]
struct LockGuard<'a> {
    file: &'a File,
}

impl Drop for LockGuard<'_> {
    fn drop(&mut self) {
        let _ = FileExt::unlock(self.file);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::UserContent;
    use crate::session::{EntryBase, MessageEntry, SessionInfoEntry, SessionMessage};
    use filetime::{FileTime, set_file_mtime};
    use pretty_assertions::assert_eq;

    fn write_session_jsonl(path: &Path, header: &SessionHeader, entries: &[SessionEntry]) {
        let mut jsonl = String::new();
        jsonl.push_str(&serde_json::to_string(header).expect("serialize session header"));
        jsonl.push('\n');
        for entry in entries {
            jsonl.push_str(&serde_json::to_string(entry).expect("serialize session entry"));
            jsonl.push('\n');
        }
        fs::write(path, jsonl).expect("write session jsonl");
    }

    fn make_header(id: &str, cwd: &str) -> SessionHeader {
        let mut header = SessionHeader::new();
        header.id = id.to_string();
        header.cwd = cwd.to_string();
        header
    }

    fn make_user_entry(parent_id: Option<String>, id: &str, text: &str) -> SessionEntry {
        SessionEntry::Message(MessageEntry {
            base: EntryBase::new(parent_id, id.to_string()),
            message: SessionMessage::User {
                content: UserContent::Text(text.to_string()),
                timestamp: Some(chrono::Utc::now().timestamp_millis()),
            },
        })
    }

    fn make_session_info_entry(
        parent_id: Option<String>,
        id: &str,
        name: Option<&str>,
    ) -> SessionEntry {
        SessionEntry::SessionInfo(SessionInfoEntry {
            base: EntryBase::new(parent_id, id.to_string()),
            name: name.map(ToString::to_string),
        })
    }

    #[test]
    fn index_session_on_in_memory_session_is_noop() {
        let dir = tempfile::tempdir().expect("tempdir");
        let index = SessionIndex::for_sessions_root(dir.path());
        let session = Session::in_memory();
        index
            .index_session(&session)
            .expect("index in-memory session");
        assert!(!index.index_path.exists());
        assert!(!index.lock_path.exists());
    }

    #[test]
    fn index_session_inserts_row_and_updates_index_file() {
        let dir = tempfile::tempdir().expect("tempdir");
        let index = SessionIndex::for_sessions_root(dir.path());
        let session_path = dir.path().join("project/a.jsonl");
        fs::create_dir_all(session_path.parent().expect("parent")).expect("create dirs");
        fs::write(&session_path, "hello").expect("write session file");

        let mut session = Session::in_memory();
        session.header = make_header("id-a", "cwd-a");
        session.path = Some(session_path.clone());
        session.entries.push(make_user_entry(None, "m1", "hi"));

        index.index_session(&session).expect("index session");

        let sessions = index.list_sessions(Some("cwd-a")).expect("list sessions");
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].id, "id-a");
        assert_eq!(sessions[0].path, session_path.display().to_string());
        assert!(index.index_path.exists());
    }

    #[test]
    fn list_sessions_orders_by_last_modified_desc() {
        let dir = tempfile::tempdir().expect("tempdir");
        let index = SessionIndex::for_sessions_root(dir.path());

        let path_a = dir.path().join("project/a.jsonl");
        fs::create_dir_all(path_a.parent().expect("parent")).expect("create dirs");
        fs::write(&path_a, "a").expect("write a");
        let mut session_a = Session::in_memory();
        session_a.header = make_header("id-a", "cwd-a");
        session_a.path = Some(path_a);
        session_a.entries.push(make_user_entry(None, "m1", "a"));
        index.index_session(&session_a).expect("index a");

        std::thread::sleep(Duration::from_millis(10));

        let path_b = dir.path().join("project/b.jsonl");
        fs::write(&path_b, "bbbbb").expect("write b");
        let mut session_b = Session::in_memory();
        session_b.header = make_header("id-b", "cwd-b");
        session_b.path = Some(path_b);
        session_b.entries.push(make_user_entry(None, "m1", "b"));
        index.index_session(&session_b).expect("index b");

        let sessions = index.list_sessions(None).expect("list");
        assert!(sessions.len() >= 2);
        assert_eq!(sessions[0].id, "id-b");
        assert_eq!(sessions[1].id, "id-a");
    }

    #[test]
    fn reindex_all_rebuilds_index_from_disk() {
        let dir = tempfile::tempdir().expect("tempdir");
        let index = SessionIndex::for_sessions_root(dir.path());
        let path = dir.path().join("project/reindex.jsonl");
        fs::create_dir_all(path.parent().expect("parent")).expect("create dirs");

        let header = make_header("id-reindex", "cwd-reindex");
        let entries = vec![
            make_user_entry(None, "m1", "hello"),
            make_session_info_entry(Some("m1".to_string()), "info1", Some("My Session")),
            make_user_entry(Some("info1".to_string()), "m2", "world"),
        ];
        write_session_jsonl(&path, &header, &entries);

        index.reindex_all().expect("reindex");
        let sessions = index.list_sessions(Some("cwd-reindex")).expect("list");
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].id, "id-reindex");
        assert_eq!(sessions[0].message_count, 2);
        assert_eq!(sessions[0].name.as_deref(), Some("My Session"));
    }

    #[test]
    fn list_sessions_prunes_expired_rows_and_deletes_files() {
        let dir = tempfile::tempdir().expect("tempdir");
        let index = SessionIndex::for_sessions_root(dir.path());
        let path = dir.path().join("project/expired.jsonl");
        fs::create_dir_all(path.parent().expect("parent")).expect("create dirs");
        fs::write(&path, "expired").expect("write expired");

        index
            .upsert_session_meta(SessionMeta {
                path: path.display().to_string(),
                id: "expired-id".to_string(),
                cwd: "cwd-expired".to_string(),
                timestamp: "2026-01-01T00:00:00.000Z".to_string(),
                message_count: 1,
                last_modified_ms: current_epoch_ms_i64() - (8 * 24 * 60 * 60 * 1000),
                size_bytes: 7,
                name: Some("Expired".to_string()),
            })
            .expect("index expired meta");

        let sessions = index
            .list_sessions(Some("cwd-expired"))
            .expect("list sessions");
        assert!(sessions.is_empty(), "expired rows should not be listed");
        assert!(!path.exists(), "expired session file should be removed");
    }

    #[test]
    fn reindex_all_skips_and_deletes_expired_session_files() {
        let dir = tempfile::tempdir().expect("tempdir");
        let index = SessionIndex::for_sessions_root(dir.path());
        let path = dir.path().join("project/expired-reindex.jsonl");
        fs::create_dir_all(path.parent().expect("parent")).expect("create dirs");

        let header = make_header("id-expired-reindex", "cwd-expired-reindex");
        let entries = vec![make_user_entry(None, "m1", "hello")];
        write_session_jsonl(&path, &header, &entries);

        let old_mtime =
            FileTime::from_unix_time((current_epoch_ms_i64() / 1000) - (8 * 24 * 60 * 60), 0);
        set_file_mtime(&path, old_mtime).expect("set old mtime");

        index.reindex_all().expect("reindex");

        let sessions = index
            .list_sessions(Some("cwd-expired-reindex"))
            .expect("list sessions");
        assert!(sessions.is_empty(), "expired files should not be reindexed");
        assert!(!path.exists(), "expired session file should be removed");
    }

    #[test]
    fn build_meta_from_file_returns_session_error_on_invalid_header() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("bad_header.jsonl");
        fs::write(&path, "not json\n").expect("write bad header");
        let err = build_meta_from_file(&path).expect_err("expected error");
        assert!(
            matches!(err, Error::Session(ref msg) if msg.contains("Parse session header")),
            "unexpected error: {err:?}"
        );
    }

    #[test]
    fn is_session_file_path_only_accepts_jsonl() {
        assert!(is_session_file_path(Path::new("abc.jsonl")));
        assert!(!is_session_file_path(Path::new("abc.sqlite")));
        assert!(!is_session_file_path(Path::new("index.json")));
    }

    #[test]
    fn walk_sessions_finds_jsonl_files_recursively() {
        let dir = tempfile::tempdir().expect("tempdir");
        let nested = dir.path().join("a/b/c");
        fs::create_dir_all(&nested).expect("create nested");
        let session_path = nested.join("session.jsonl");
        fs::write(&session_path, "x").expect("write session");
        let found = walk_sessions(dir.path())
            .into_iter()
            .collect::<std::io::Result<Vec<_>>>()
            .expect("walk");
        assert_eq!(found, vec![session_path]);
    }
}
