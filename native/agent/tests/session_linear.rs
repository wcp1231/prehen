use asupersync::runtime::RuntimeBuilder;
use prehen_agent::model::{Message, UserContent};
use prehen_agent::session::{Session, SessionMessage};
use std::future::Future;

fn make_user_message(text: &str) -> SessionMessage {
    SessionMessage::User {
        content: UserContent::Text(text.to_string()),
        timestamp: Some(0),
    }
}

fn run_async<T>(future: impl Future<Output = T>) -> T {
    let runtime = RuntimeBuilder::current_thread()
        .build()
        .expect("build runtime");
    runtime.block_on(future)
}

fn user_texts(messages: &[Message]) -> Vec<&str> {
    messages
        .iter()
        .filter_map(|message| match message {
            Message::User(user) => match &user.content {
                UserContent::Text(text) => Some(text.as_str()),
                _ => None,
            },
            _ => None,
        })
        .collect()
}

#[test]
fn in_memory_linear_append_order_uses_full_history_aliases() {
    let mut session = Session::in_memory_linear("/workspace/in-memory", "linear-in-memory");

    let first_id = session.append_message(make_user_message("first"));
    let second_id = session.append_message(make_user_message("second"));
    let third_id = session.append_message(make_user_message("third"));

    let entries = session.linear_entries();
    assert_eq!(entries.len(), 3);
    assert_eq!(entries[0].base().parent_id, None);
    assert_eq!(
        entries[1].base().parent_id.as_deref(),
        Some(first_id.as_str())
    );
    assert_eq!(
        entries[2].base().parent_id.as_deref(),
        Some(second_id.as_str())
    );
    assert_eq!(session.leaf_id(), Some(third_id.as_str()));

    let messages = session.linear_messages();
    assert_eq!(user_texts(&messages), vec!["first", "second", "third"]);
    assert_eq!(
        user_texts(&session.linear_messages()),
        user_texts(&messages)
    );
}

#[test]
fn create_save_open_linear_session_preserves_workspace_and_session_id() {
    let temp = tempfile::tempdir().expect("tempdir");
    let path = temp.path().join("linear-session.jsonl");
    let workspace = "/workspace/project-alpha";
    let session_id = "linear-session-id";

    let mut session =
        Session::create_linear_at(path.clone(), workspace, session_id).expect("create session");
    let last_id = session.append_message(make_user_message("hello linear session"));

    run_async(async { session.save().await }).expect("save session");

    let reopened = run_async(async { Session::open(path.to_string_lossy().as_ref()).await })
        .expect("open linear session");

    assert_eq!(reopened.header.cwd, workspace);
    assert_eq!(reopened.header.id, session_id);
    assert_eq!(reopened.path.as_deref(), Some(path.as_path()));
    assert_eq!(reopened.leaf_id(), Some(last_id.as_str()));
    assert_eq!(
        user_texts(&reopened.linear_messages()),
        vec!["hello linear session"]
    );
    assert_eq!(reopened.linear_entries().len(), reopened.entries.len());
}

#[test]
fn create_linear_at_rejects_sqlite_paths() {
    let temp = tempfile::tempdir().expect("tempdir");
    let path = temp.path().join("linear-session.sqlite");

    let err = Session::create_linear_at(path, "/workspace/sqlite", "sqlite-session")
        .expect_err("sqlite constructor should fail");
    assert!(
        err.to_string().contains("no longer supported"),
        "unexpected error: {err}"
    );
}
