mod common;

use common::{MockHttpResponse, MockHttpServer, TestHarness};
use prehen_agent::host::PrehenAgentHost;
use serde_json::json;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};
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

fn responses_sse_body_repeated(delta: &str, repeats: usize) -> String {
    let mut parts = Vec::with_capacity((repeats * 3) + 3);
    for idx in 0..repeats {
        parts.push("event: response.output_text.delta".to_string());
        parts.push(format!(
            r#"data: {{"type":"response.output_text.delta","item_id":"msg_1","content_index":0,"delta":"{delta}-{idx}"}}"#
        ));
        parts.push(String::new());
    }
    parts.push("event: response.completed".to_string());
    parts.push(
        r#"data: {"type":"response.completed","response":{"incomplete_details":null,"usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}}"#
            .to_string(),
    );
    parts.push(String::new());
    parts.join("\n")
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

fn start_mock_server_with_response_queue(
    test_name: &str,
    responses: Vec<MockHttpResponse>,
) -> MockHttpServer {
    let harness = TestHarness::new(test_name);
    let server = MockHttpServer::start(harness.logger_arc());
    server.add_route_queue("POST", "/v1/responses", responses);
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

fn drain_events(host: &PrehenAgentHost, handle: u64) -> Vec<serde_json::Value> {
    serde_json::from_str(&host.drain_events(handle).expect("drain events")).expect("events json")
}

fn wait_for_events<F>(
    host: &PrehenAgentHost,
    handle: u64,
    timeout: Duration,
    mut predicate: F,
) -> Vec<serde_json::Value>
where
    F: FnMut(&[serde_json::Value]) -> bool,
{
    let started = Instant::now();
    let mut all = Vec::new();
    loop {
        let batch = drain_events(host, handle);
        if !batch.is_empty() {
            all.extend(batch);
            if predicate(&all) {
                return all;
            }
        }
        assert!(
            started.elapsed() < timeout,
            "timed out waiting for events; observed={all:?}"
        );
        thread::sleep(Duration::from_millis(15));
    }
}

fn host_state(host: &PrehenAgentHost, handle: u64) -> serde_json::Value {
    serde_json::from_str(&host.get_state(handle).expect("get state")).expect("state json")
}

fn wait_for_host_state<F>(
    host: &PrehenAgentHost,
    handle: u64,
    timeout: Duration,
    mut predicate: F,
) -> serde_json::Value
where
    F: FnMut(&serde_json::Value) -> bool,
{
    let started = Instant::now();
    loop {
        let state = host_state(host, handle);
        if predicate(&state) {
            return state;
        }
        assert!(
            started.elapsed() < timeout,
            "timed out waiting for state; last_state={state:?}"
        );
        thread::sleep(Duration::from_millis(15));
    }
}

fn wait_for_session_removal(host: &PrehenAgentHost, handle: u64, timeout: Duration) {
    let started = Instant::now();
    loop {
        match host.get_state(handle) {
            Ok(_) => {}
            Err(err) => {
                assert!(
                    err.to_string().contains("invalid session"),
                    "expected invalid-session error, got: {err}"
                );
                return;
            }
        }
        assert!(
            started.elapsed() < timeout,
            "timed out waiting for closed session cleanup"
        );
        thread::sleep(Duration::from_millis(15));
    }
}

fn wait_for_counter(counter: &AtomicUsize, target: usize, timeout: Duration) {
    let started = Instant::now();
    loop {
        if counter.load(Ordering::SeqCst) >= target {
            return;
        }
        assert!(
            started.elapsed() < timeout,
            "timed out waiting for counter >= {target}; current={}",
            counter.load(Ordering::SeqCst)
        );
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn host_open_session_returns_opaque_handle_and_initial_session_event() {
    let server =
        start_mock_server("host_open_session_returns_opaque_handle_and_initial_session_event");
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

    let events = wait_for_events(&host, id, Duration::from_secs(8), |events| {
        events
            .iter()
            .any(|event| event["type"].as_str() == Some("agent_end"))
    });
    let kinds = events
        .iter()
        .map(|event| event["type"].as_str().unwrap_or_default().to_string())
        .collect::<Vec<_>>();
    assert!(kinds.iter().any(|kind| kind == "message_update"));
    assert!(kinds.iter().any(|kind| kind == "agent_end"));
}

#[test]
fn host_send_message_returns_after_enqueue_not_after_full_run() {
    let server = start_mock_server_with_response_queue(
        "host_send_message_returns_after_enqueue_not_after_full_run",
        vec![MockHttpResponse {
            status: 200,
            headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
            body: responses_sse_body_repeated("slow", 20_000).into_bytes(),
        }],
    );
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
        "message": "long running request",
        "images": [],
        "delivery_mode": "immediate"
    });

    let started = Instant::now();
    host.send_message(handle, &request.to_string())
        .expect("send message");
    let elapsed = started.elapsed();
    assert!(
        elapsed < Duration::from_millis(500),
        "send_message must return after enqueue/accept, elapsed={elapsed:?}"
    );

    let events = wait_for_events(&host, handle, Duration::from_secs(8), |events| {
        events
            .iter()
            .any(|event| event["type"].as_str() == Some("run_started"))
    });
    assert!(
        events
            .iter()
            .any(|event| event["type"].as_str() == Some("run_started")),
        "missing explicit run_started event"
    );
}

#[test]
fn host_run_started_is_emitted_once_and_before_terminal_events() {
    let server = start_mock_server("host_run_started_is_emitted_once_and_before_terminal_events");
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
        "message": "ordering check",
        "images": [],
        "delivery_mode": "immediate"
    });
    host.send_message(handle, &request.to_string())
        .expect("send message");

    let events = wait_for_events(&host, handle, Duration::from_secs(8), |events| {
        events
            .iter()
            .any(|event| event["type"].as_str() == Some("agent_end"))
            && events
                .iter()
                .any(|event| event["type"].as_str() == Some("run_started"))
    });

    let run_started_indexes = events
        .iter()
        .enumerate()
        .filter_map(|(idx, event)| (event["type"].as_str() == Some("run_started")).then_some(idx))
        .collect::<Vec<_>>();
    assert_eq!(
        run_started_indexes.len(),
        1,
        "expected exactly one run_started, events={events:?}"
    );

    let terminal_index = events
        .iter()
        .enumerate()
        .find_map(|(idx, event)| {
            matches!(
                event["type"].as_str(),
                Some("run_completed" | "run_failed" | "run_aborted" | "agent_end")
            )
            .then_some(idx)
        })
        .expect("terminal event");
    assert!(
        run_started_indexes[0] < terminal_index,
        "run_started must be emitted before run terminal events; events={events:?}"
    );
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
    let _ = host.drain_events(handle).expect("drain initial header");

    host.close_session(handle).expect("close session");

    let close_events = drain_events(&host, handle);
    assert!(
        close_events
            .iter()
            .any(|event| event["type"].as_str() == Some("session_closing"))
    );
    assert!(
        close_events
            .iter()
            .any(|event| event["type"].as_str() == Some("session_closed"))
    );

    let err = host
        .drain_events(handle)
        .expect_err("closed session should fail");
    assert!(err.to_string().contains("invalid session"), "{err}");
}

#[test]
fn host_close_session_retains_close_events_until_next_drain() {
    let server = start_mock_server("host_close_session_retains_close_events_until_next_drain");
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

    host.close_session(handle).expect("close session");

    let close_events = drain_events(&host, handle);
    assert!(
        close_events
            .iter()
            .any(|event| event["type"].as_str() == Some("session_closing")),
        "missing session_closing event: {close_events:?}"
    );
    assert!(
        close_events
            .iter()
            .any(|event| event["type"].as_str() == Some("session_closed")),
        "missing session_closed event: {close_events:?}"
    );

    let err = host
        .drain_events(handle)
        .expect_err("session should be removed after close events are drained");
    assert!(err.to_string().contains("invalid session"), "{err}");
}

#[test]
fn host_close_session_is_cleaned_up_without_final_drain() {
    let server = start_mock_server("host_close_session_is_cleaned_up_without_final_drain");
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

    host.close_session(handle).expect("close session");

    let closed_state: serde_json::Value =
        serde_json::from_str(&host.get_state(handle).expect("closed state")).expect("state json");
    assert_eq!(closed_state["lifecycle"], "closed");

    wait_for_session_removal(&host, handle, Duration::from_secs(4));
}

#[test]
fn host_close_session_removes_session_only_after_embedded_close_finishes() {
    let server = start_mock_server_with_response_queue(
        "host_close_session_removes_session_only_after_embedded_close_finishes",
        vec![MockHttpResponse {
            status: 200,
            headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
            body: responses_sse_body_repeated("slow", 20_000).into_bytes(),
        }],
    );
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
        "message": "long close request",
        "images": [],
        "delivery_mode": "immediate"
    });
    host.send_message(handle, &request.to_string())
        .expect("send long request");
    let _ = wait_for_host_state(&host, handle, Duration::from_secs(8), |state| {
        state["lifecycle"] == "running"
    });

    let close_host = host.clone();
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        let _ = tx.send(close_host.close_session(handle));
    });

    let started = Instant::now();
    let mut observed = Vec::<serde_json::Value>::new();
    let close_result = loop {
        if let Ok(result) = rx.try_recv() {
            break result;
        }

        if let Ok(events_json) = host.drain_events(handle) {
            let batch: Vec<serde_json::Value> =
                serde_json::from_str(&events_json).expect("events json");
            observed.extend(batch);
        }

        assert!(
            started.elapsed() < Duration::from_secs(10),
            "timed out waiting for close completion"
        );
        thread::sleep(Duration::from_millis(15));
    };
    close_result.expect("close session");

    if let Ok(events_json) = host.drain_events(handle) {
        let batch: Vec<serde_json::Value> =
            serde_json::from_str(&events_json).expect("events json");
        observed.extend(batch);
    }

    assert!(
        observed
            .iter()
            .any(|event| event["type"].as_str() == Some("session_closing")),
        "missing session_closing event: {observed:?}"
    );
    assert!(
        observed
            .iter()
            .any(|event| event["type"].as_str() == Some("session_closed")),
        "missing session_closed event: {observed:?}"
    );

    let err = host
        .drain_events(handle)
        .expect_err("closed session should be removed");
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

    let _ = wait_for_events(&host, handle, Duration::from_secs(8), |events| {
        events
            .iter()
            .filter(|event| event["type"].as_str() == Some("agent_end"))
            .count()
            >= 1
    });

    let state = wait_for_host_state(&host, handle, Duration::from_secs(4), |state| {
        state["lifecycle"] == "idle" && state["messageCount"].as_u64().unwrap_or_default() >= 2
    });
    assert_eq!(state["sessionId"], "host-session");
    assert_eq!(state["workspace"], workspace.display().to_string());
    assert_eq!(state["lastDeliveryMode"], "follow_up");
    assert_eq!(state["lifecycle"], "idle");
    assert_eq!(state["running"], false);
    assert_eq!(state["afterTurnPendingCount"], 0);
    assert_eq!(state["afterRunPendingCount"], 0);
    assert_eq!(state["messageCount"], 2);

    let messages: serde_json::Value =
        serde_json::from_str(&host.get_messages(handle).expect("get messages"))
            .expect("messages json");
    let messages = messages.as_array().expect("messages array");
    assert_eq!(messages.len(), 2);
    assert_eq!(messages[0]["role"], "user");
    assert_eq!(messages[1]["role"], "assistant");

    host.abort(handle).expect("abort");
    let aborted_state = wait_for_host_state(&host, handle, Duration::from_secs(4), |state| {
        state["lifecycle"] == "idle"
    });
    assert_eq!(aborted_state["afterTurnPendingCount"], 0);
    assert_eq!(aborted_state["running"], false);
}

#[test]
fn host_abort_keeps_host_session_registered() {
    let server = start_mock_server_with_response_queue(
        "host_abort_keeps_host_session_registered",
        vec![
            MockHttpResponse {
                status: 200,
                headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
                body: responses_sse_body_repeated("slow", 20_000).into_bytes(),
            },
            MockHttpResponse {
                status: 200,
                headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
                body: responses_sse_body("after-abort").into_bytes(),
            },
        ],
    );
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

    let immediate = json!({
        "message": "long run",
        "images": [],
        "delivery_mode": "immediate"
    });
    host.send_message(handle, &immediate.to_string())
        .expect("send immediate");
    let _ = wait_for_host_state(&host, handle, Duration::from_secs(8), |state| {
        state["lifecycle"] == "running"
    });

    host.abort(handle).expect("abort");

    let state_after_abort = wait_for_host_state(&host, handle, Duration::from_secs(8), |state| {
        state["lifecycle"] == "idle"
    });
    assert_eq!(state_after_abort["sessionId"], "host-session");

    let next = json!({
        "message": "still alive",
        "images": [],
        "delivery_mode": "immediate"
    });
    host.send_message(handle, &next.to_string())
        .expect("send after abort");

    let events = wait_for_events(&host, handle, Duration::from_secs(12), |events| {
        events
            .iter()
            .any(|event| matches!(event["type"].as_str(), Some("run_aborted" | "run_failed")))
            && events
                .iter()
                .filter(|event| event["type"].as_str() == Some("agent_end"))
                .count()
                >= 1
    });
    assert!(
        events
            .iter()
            .any(|event| { matches!(event["type"].as_str(), Some("run_aborted" | "run_failed")) }),
        "missing run terminal lifecycle event"
    );
}

#[test]
fn host_abort_returns_session_to_idle_without_closing() {
    let server = start_mock_server_with_response_queue(
        "host_abort_returns_session_to_idle_without_closing",
        vec![
            MockHttpResponse {
                status: 200,
                headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
                body: responses_sse_body_repeated("slow", 20_000).into_bytes(),
            },
            MockHttpResponse {
                status: 200,
                headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
                body: responses_sse_body("pong").into_bytes(),
            },
        ],
    );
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

    let immediate = json!({
        "message": "long run",
        "images": [],
        "delivery_mode": "immediate"
    });
    host.send_message(handle, &immediate.to_string())
        .expect("send immediate");

    let _ = wait_for_host_state(&host, handle, Duration::from_secs(8), |state| {
        state["lifecycle"] == "running"
    });

    host.abort(handle).expect("abort running session");

    let idle_state = wait_for_host_state(&host, handle, Duration::from_secs(8), |state| {
        state["lifecycle"] == "idle" && state["running"] == false
    });
    assert_eq!(idle_state["afterTurnPendingCount"], 0);

    let next_immediate = json!({
        "message": "after abort",
        "images": [],
        "delivery_mode": "immediate"
    });
    host.send_message(handle, &next_immediate.to_string())
        .expect("send after abort");

    let _ = wait_for_events(&host, handle, Duration::from_secs(10), |events| {
        events
            .iter()
            .filter(|event| event["type"].as_str() == Some("agent_end"))
            .count()
            >= 1
    });
}

#[test]
fn host_follow_up_runs_after_current_run_finishes() {
    let server = start_mock_server_with_response_queue(
        "host_follow_up_runs_after_current_run_finishes",
        vec![
            MockHttpResponse {
                status: 200,
                headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
                body: responses_sse_body_repeated("slow", 20_000).into_bytes(),
            },
            MockHttpResponse {
                status: 200,
                headers: vec![("Content-Type".to_string(), "text/event-stream".to_string())],
                body: responses_sse_body("after").into_bytes(),
            },
        ],
    );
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

    let immediate = json!({
        "message": "start",
        "images": [],
        "delivery_mode": "immediate"
    });
    host.send_message(handle, &immediate.to_string())
        .expect("send immediate");
    let _ = wait_for_host_state(&host, handle, Duration::from_secs(8), |state| {
        state["lifecycle"] == "running"
    });

    let follow_up = json!({
        "message": "follow up",
        "images": [],
        "delivery_mode": "follow_up"
    });
    host.send_message(handle, &follow_up.to_string())
        .expect("enqueue follow_up");

    let _ = wait_for_events(&host, handle, Duration::from_secs(14), |events| {
        events
            .iter()
            .filter(|event| event["type"].as_str() == Some("agent_end"))
            .count()
            >= 2
    });

    let messages: serde_json::Value =
        serde_json::from_str(&host.get_messages(handle).expect("get messages"))
            .expect("messages json");
    let messages = messages.as_array().expect("messages array");
    assert_eq!(messages.len(), 4);
    assert_eq!(messages[0]["role"], "user");
    assert_eq!(messages[1]["role"], "assistant");
    assert_eq!(messages[2]["role"], "user");
    assert_eq!(messages[3]["role"], "assistant");
}

#[test]
fn host_notifier_fires_when_queue_transitions_from_empty_to_non_empty() {
    let server =
        start_mock_server("host_notifier_fires_when_queue_transitions_from_empty_to_non_empty");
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
    wait_for_counter(&notify_count, 1, Duration::from_secs(3));

    let second_request = json!({
        "message": "second",
        "images": [],
        "delivery_mode": "follow_up"
    });
    host.send_message(handle, &second_request.to_string())
        .expect("second send");
    assert_eq!(notify_count.load(Ordering::SeqCst), 1);

    let _ = host.drain_events(handle).expect("drain queued events");
    let _ = wait_for_host_state(&host, handle, Duration::from_secs(8), |state| {
        state["lifecycle"] == "idle"
    });

    host.send_message(handle, &second_request.to_string())
        .expect("third send after drain");
    wait_for_counter(&notify_count, 2, Duration::from_secs(3));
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
    wait_for_counter(&a_notify_count, 1, Duration::from_secs(4));
    assert_eq!(b_notify_count.load(Ordering::SeqCst), 0);

    let a_events = wait_for_events(&host, a, Duration::from_secs(8), |events| {
        events
            .iter()
            .any(|event| event["type"].as_str() == Some("agent_end"))
    });
    let b_events = drain_events(&host, b);

    let a_types = a_events
        .iter()
        .map(|event| event["type"].as_str().unwrap_or_default())
        .collect::<Vec<_>>();
    let b_types = b_events
        .iter()
        .map(|event| event["type"].as_str().unwrap_or_default())
        .collect::<Vec<_>>();

    assert!(a_types.iter().any(|kind| *kind == "message_update"));
    assert!(a_types.iter().any(|kind| *kind == "agent_end"));
    assert_eq!(b_types, Vec::<&str>::new());
}
