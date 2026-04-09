mod common;

use common::{MockHttpResponse, MockHttpServer, TestHarness};
use prehen_agent::host::PrehenAgentHost;
use serde_json::json;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use tempfile::tempdir;

fn responses_sse_body(delta: &str) -> String {
    [
        "event: response.output_text.delta".to_string(),
        format!(
            r#"data: {{"type":"response.output_text.delta","item_id":"msg_1","content_index":0,"delta":"{delta}"}}"#
        ),
        String::new(),
        "event: response.completed".to_string(),
        r#"data: {"type":"response.completed","response":{"incomplete_details":null,"usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}"#.to_string(),
        String::new(),
    ]
    .join("\n")
}

fn start_mock_server(test_name: &str) -> MockHttpServer {
    let harness = TestHarness::new(test_name);
    let server = MockHttpServer::start(harness.logger_arc());
    server.add_route(
        "POST",
        "/v1/responses",
        MockHttpResponse {
            status: 200,
            headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
            body: responses_sse_body("pong").into_bytes(),
        },
    );
    server
}

fn host_config_json(
    session_dir: &std::path::Path,
    workspace: &std::path::Path,
    base_url: &str,
) -> String {
    json!({
        "model": "openai/gpt-5-mini",
        "session_dir": session_dir,
        "session_id": "host-session",
        "workspace": workspace,
        "system_prompt": "You are Prehen Agent.",
        "base_url": base_url,
        "api_key": "secret"
    })
    .to_string()
}

#[test]
fn host_open_session_returns_opaque_handle_and_initial_session_event() {
    let server = start_mock_server("host_open_session_returns_opaque_handle_and_initial_session_event");
    let temp = tempdir().expect("tempdir");
    let session_dir = temp.path().join("sessions");
    let workspace = temp.path().join("workspace");
    std::fs::create_dir_all(&session_dir).expect("sessions dir");
    std::fs::create_dir_all(&workspace).expect("workspace dir");

    let host = PrehenAgentHost::new().expect("host");
    let handle = host
        .open_session(&host_config_json(
            &session_dir,
            &workspace,
            &format!("{}/v1", server.base_url()),
        ))
        .expect("open session");

    assert_ne!(handle, 0);

    let events: serde_json::Value =
        serde_json::from_str(&host.drain_events(handle).expect("drain")).expect("events json");
    let first = events
        .as_array()
        .expect("events array")
        .first()
        .expect("first event");
    assert_eq!(first["type"], "session");
    assert_eq!(first["id"], "host-session");
}

#[test]
fn host_send_message_enqueues_message_update_and_agent_end() {
    let server = start_mock_server("host_send_message_enqueues_message_update_and_agent_end");
    let temp = tempdir().expect("tempdir");
    let host = PrehenAgentHost::new().expect("host");
    std::fs::create_dir_all(temp.path().join("sessions")).expect("sessions");
    std::fs::create_dir_all(temp.path().join("workspace")).expect("workspace");

    let config = serde_json::json!({
        "model": "openai/gpt-5-mini",
        "session_dir": temp.path().join("sessions"),
        "session_id": "host-session",
        "workspace": temp.path().join("workspace"),
        "system_prompt": "You are Prehen Agent.",
        "base_url": format!("{}/v1", server.base_url()),
        "api_key": "secret"
    });

    let id = host
        .open_session(&config.to_string())
        .expect("open session");
    let _ = host.drain_events(id).expect("drain session header");

    let request = serde_json::json!({
        "message": "hello",
        "images": [],
        "delivery_mode": "immediate"
    });

    host.send_message(id, &request.to_string())
        .expect("send message");

    let raw = host.drain_events(id).expect("drain events");
    let events: serde_json::Value = serde_json::from_str(&raw).expect("parse events");
    let kinds = events
        .as_array()
        .expect("events array")
        .iter()
        .map(|event| event["type"].as_str().unwrap_or_default().to_string())
        .collect::<Vec<_>>();
    assert!(kinds.iter().any(|kind| kind == "message_update"));
    assert!(kinds.iter().any(|kind| kind == "agent_end"));
}

#[test]
fn host_close_session_invalidates_handle() {
    let server = start_mock_server("host_close_session_invalidates_handle");
    let temp = tempdir().expect("tempdir");
    let session_dir = temp.path().join("sessions");
    let workspace = temp.path().join("workspace");
    std::fs::create_dir_all(&session_dir).expect("sessions dir");
    std::fs::create_dir_all(&workspace).expect("workspace dir");

    let host = PrehenAgentHost::new().expect("host");
    let handle = host
        .open_session(&host_config_json(
            &session_dir,
            &workspace,
            &format!("{}/v1", server.base_url()),
        ))
        .expect("open session");

    host.close_session(handle).expect("close session");

    let err = host
        .drain_events(handle)
        .expect_err("closed session should fail");
    assert!(err.to_string().contains("invalid session"), "{err}");
}

#[test]
fn host_state_messages_and_abort_are_exposed_as_json_contracts() {
    let server = start_mock_server("host_state_messages_and_abort_are_exposed_as_json_contracts");
    let temp = tempdir().expect("tempdir");
    let session_dir = temp.path().join("sessions");
    let workspace = temp.path().join("workspace");
    std::fs::create_dir_all(&session_dir).expect("sessions dir");
    std::fs::create_dir_all(&workspace).expect("workspace dir");

    let host = PrehenAgentHost::new().expect("host");
    let handle = host
        .open_session(&host_config_json(
            &session_dir,
            &workspace,
            &format!("{}/v1", server.base_url()),
        ))
        .expect("open session");
    let _ = host.drain_events(handle).expect("drain session header");

    let request = json!({
        "message": "hello",
        "images": [],
        "delivery_mode": "follow_up"
    });
    host.send_message(handle, &request.to_string())
        .expect("send message");

    let state: serde_json::Value =
        serde_json::from_str(&host.get_state(handle).expect("get state")).expect("state json");
    assert_eq!(state["sessionId"], "host-session");
    assert_eq!(state["workspace"], workspace.display().to_string());
    assert_eq!(state["lastDeliveryMode"], "follow_up");
    assert_eq!(state["aborted"], false);
    assert_eq!(state["messageCount"], 2);

    let messages: serde_json::Value =
        serde_json::from_str(&host.get_messages(handle).expect("get messages"))
            .expect("messages json");
    let messages = messages.as_array().expect("messages array");
    assert_eq!(messages.len(), 2);
    assert_eq!(messages[0]["role"], "user");
    assert_eq!(messages[1]["role"], "assistant");

    host.abort(handle).expect("abort");
    let abort_events: serde_json::Value =
        serde_json::from_str(&host.drain_events(handle).expect("drain abort events"))
            .expect("abort events json");
    let abort_types = abort_events
        .as_array()
        .expect("abort events array")
        .iter()
        .map(|event| event["type"].as_str().unwrap_or_default())
        .collect::<Vec<_>>();
    assert!(abort_types.iter().any(|kind| *kind == "message_update"));
    assert!(abort_types.iter().any(|kind| *kind == "agent_end"));

    let aborted_state: serde_json::Value =
        serde_json::from_str(&host.get_state(handle).expect("get aborted state"))
            .expect("aborted state json");
    assert_eq!(aborted_state["aborted"], true);
}

#[test]
fn host_notifier_fires_when_queue_transitions_from_empty_to_non_empty() {
    let server = start_mock_server("host_notifier_fires_when_queue_transitions_from_empty_to_non_empty");
    let temp = tempdir().expect("tempdir");
    let session_dir = temp.path().join("sessions");
    let workspace = temp.path().join("workspace");
    std::fs::create_dir_all(&session_dir).expect("sessions dir");
    std::fs::create_dir_all(&workspace).expect("workspace dir");

    let host = PrehenAgentHost::new().expect("host");
    let handle = host
        .open_session(&host_config_json(
            &session_dir,
            &workspace,
            &format!("{}/v1", server.base_url()),
        ))
        .expect("open session");
    let _ = host.drain_events(handle).expect("drain initial header");

    let notify_count = Arc::new(AtomicUsize::new(0));
    let notify_count_for_closure = notify_count.clone();
    host.register_notifier(
        handle,
        Arc::new(move |session_id| {
            assert_eq!(session_id, handle);
            notify_count_for_closure.fetch_add(1, Ordering::SeqCst);
        }),
    )
    .expect("register notifier");

    let request = json!({
        "message": "first",
        "images": [],
        "delivery_mode": "immediate"
    });
    host.send_message(handle, &request.to_string())
        .expect("first send");
    assert_eq!(notify_count.load(Ordering::SeqCst), 1);

    let second_request = json!({
        "message": "second",
        "images": [],
        "delivery_mode": "immediate"
    });
    host.send_message(handle, &second_request.to_string())
        .expect("second send");
    assert_eq!(notify_count.load(Ordering::SeqCst), 1);

    let _ = host.drain_events(handle).expect("drain queued events");
    host.send_message(handle, &second_request.to_string())
        .expect("third send after drain");
    assert_eq!(notify_count.load(Ordering::SeqCst), 2);
}

#[test]
fn host_multiple_sessions_are_isolated() {
    let server = start_mock_server("host_multiple_sessions_are_isolated");
    let temp = tempdir().expect("tempdir");
    let session_dir = temp.path().join("sessions");
    let workspace = temp.path().join("workspace");
    std::fs::create_dir_all(&session_dir).expect("sessions dir");
    std::fs::create_dir_all(&workspace).expect("workspace dir");

    let host = PrehenAgentHost::new().expect("host");

    let config_a = json!({
        "model": "openai/gpt-5-mini",
        "session_dir": session_dir,
        "session_id": "session-a",
        "workspace": workspace,
        "system_prompt": "You are Prehen Agent.",
        "base_url": format!("{}/v1", server.base_url()),
        "api_key": "secret"
    });
    let config_b = json!({
        "model": "openai/gpt-5-mini",
        "session_dir": temp.path().join("sessions"),
        "session_id": "session-b",
        "workspace": temp.path().join("workspace"),
        "system_prompt": "You are Prehen Agent.",
        "base_url": format!("{}/v1", server.base_url()),
        "api_key": "secret"
    });

    let a = host.open_session(&config_a.to_string()).expect("open a");
    let b = host.open_session(&config_b.to_string()).expect("open b");
    let _ = host.drain_events(a).expect("drain a header");
    let _ = host.drain_events(b).expect("drain b header");

    let a_notify_count = Arc::new(AtomicUsize::new(0));
    let b_notify_count = Arc::new(AtomicUsize::new(0));

    let a_notify_count_for_closure = a_notify_count.clone();
    host.register_notifier(
        a,
        Arc::new(move |session_id| {
            assert_eq!(session_id, a);
            a_notify_count_for_closure.fetch_add(1, Ordering::SeqCst);
        }),
    )
    .expect("register notifier a");

    let b_notify_count_for_closure = b_notify_count.clone();
    host.register_notifier(
        b,
        Arc::new(move |session_id| {
            assert_eq!(session_id, b);
            b_notify_count_for_closure.fetch_add(1, Ordering::SeqCst);
        }),
    )
    .expect("register notifier b");

    let message_a = json!({
        "message": "alpha",
        "images": [],
        "delivery_mode": "immediate"
    });
    host.send_message(a, &message_a.to_string())
        .expect("send a");
    assert_eq!(a_notify_count.load(Ordering::SeqCst), 1);
    assert_eq!(b_notify_count.load(Ordering::SeqCst), 0);

    let a_events: serde_json::Value =
        serde_json::from_str(&host.drain_events(a).expect("drain a")).expect("parse a events");
    let b_events: serde_json::Value =
        serde_json::from_str(&host.drain_events(b).expect("drain b")).expect("parse b events");

    let a_types = a_events
        .as_array()
        .expect("a events array")
        .iter()
        .map(|event| event["type"].as_str().unwrap_or_default())
        .collect::<Vec<_>>();
    let b_types = b_events
        .as_array()
        .expect("b events array")
        .iter()
        .map(|event| event["type"].as_str().unwrap_or_default())
        .collect::<Vec<_>>();

    assert!(a_types.iter().any(|kind| *kind == "message_update"));
    assert!(a_types.iter().any(|kind| *kind == "agent_end"));
    assert_eq!(b_types, Vec::<&str>::new());
}

#[test]
fn host_exposes_state_messages_and_abort_over_json() {
    let server = start_mock_server("host_exposes_state_messages_and_abort_over_json");
    let temp = tempdir().expect("tempdir");
    let session_dir = temp.path().join("sessions");
    let workspace = temp.path().join("workspace");
    std::fs::create_dir_all(&session_dir).expect("sessions dir");
    std::fs::create_dir_all(&workspace).expect("workspace dir");

    let host = PrehenAgentHost::new().expect("host");
    let handle = host
        .open_session(&host_config_json(
            &session_dir,
            &workspace,
            &format!("{}/v1", server.base_url()),
        ))
        .expect("open session");
    let _ = host.drain_events(handle).expect("drain initial header");

    let request = json!({
        "message": "hello host",
        "images": [],
        "delivery_mode": "immediate"
    });
    host.send_message(handle, &request.to_string())
        .expect("send message");
    let _ = host.drain_events(handle).expect("drain message events");

    let state: serde_json::Value =
        serde_json::from_str(&host.get_state(handle).expect("state")).expect("state json");
    assert_eq!(state["sessionId"], "host-session");
    assert_eq!(state["aborted"], false);
    assert_eq!(state["lastDeliveryMode"], "immediate");
    assert_eq!(state["messageCount"], 2);

    let messages: serde_json::Value =
        serde_json::from_str(&host.get_messages(handle).expect("messages")).expect("messages json");
    let messages = messages.as_array().expect("messages array");
    assert_eq!(messages.len(), 2);
    assert_eq!(messages[0]["role"], "user");
    assert_eq!(messages[1]["role"], "assistant");

    host.abort(handle).expect("abort session");
    let abort_events: serde_json::Value =
        serde_json::from_str(&host.drain_events(handle).expect("drain abort events"))
            .expect("abort events json");
    let abort_types = abort_events
        .as_array()
        .expect("abort array")
        .iter()
        .map(|event| event["type"].as_str().unwrap_or_default())
        .collect::<Vec<_>>();
    assert!(abort_types.is_empty());

    let aborted_state: serde_json::Value =
        serde_json::from_str(&host.get_state(handle).expect("aborted state"))
            .expect("aborted state json");
    assert_eq!(aborted_state["aborted"], true);
}
