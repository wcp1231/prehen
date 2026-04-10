//! Rustler NIF surface for the Elixir transport.
//!
//! Keep this boundary thin: Elixir binds to `prehen_agent::host` only.

use crate::host::{HostNotifier, HostSessionId, PrehenAgentHost};
use rustler::{Encoder, Env, LocalPid, OwnedEnv, Term};
use std::sync::{Arc, OnceLock};

rustler::atoms! {
    ok,
    error,
    prehen_nif
}

static HOST: OnceLock<PrehenAgentHost> = OnceLock::new();

fn host() -> Result<&'static PrehenAgentHost, String> {
    if let Some(host) = HOST.get() {
        return Ok(host);
    }

    let created = PrehenAgentHost::new().map_err(|err| err.to_string())?;

    // If two threads race during initialization, allow the loser to drop its
    // host and return the already-initialized one.
    let _ = HOST.set(created);
    HOST.get().ok_or_else(|| "host init failed".to_string())
}

fn encode_ok<'a, T: Encoder>(env: Env<'a>, value: T) -> Term<'a> {
    (ok(), value).encode(env)
}

fn encode_ok0<'a>(env: Env<'a>) -> Term<'a> {
    ok().encode(env)
}

fn encode_error<'a>(env: Env<'a>, reason: String) -> Term<'a> {
    (error(), reason).encode(env)
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn open_session<'a>(env: Env<'a>, config_json: String) -> Term<'a> {
    match host().and_then(|h| h.open_session(&config_json).map_err(|err| err.to_string())) {
        Ok(id) => encode_ok(env, id),
        Err(err) => encode_error(env, err),
    }
}

#[rustler::nif]
pub fn availability<'a>(env: Env<'a>) -> Term<'a> {
    match host() {
        Ok(_) => encode_ok0(env),
        Err(err) => encode_error(env, err),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn drain_events<'a>(env: Env<'a>, host_session: HostSessionId) -> Term<'a> {
    match host().and_then(|h| h.drain_events(host_session).map_err(|err| err.to_string())) {
        Ok(events_json) => encode_ok(env, events_json),
        Err(err) => encode_error(env, err),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn send_message<'a>(
    env: Env<'a>,
    host_session: HostSessionId,
    request_json: String,
) -> Term<'a> {
    // Accept/enqueue only: this does not wait for a full run to finish.
    match host().and_then(|h| {
        h.send_message(host_session, &request_json)
            .map_err(|err| err.to_string())
    }) {
        Ok(()) => encode_ok0(env),
        Err(err) => encode_error(env, err),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn abort<'a>(env: Env<'a>, host_session: HostSessionId) -> Term<'a> {
    match host().and_then(|h| h.abort(host_session).map_err(|err| err.to_string())) {
        Ok(()) => encode_ok0(env),
        Err(err) => encode_error(env, err),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn close_session<'a>(env: Env<'a>, host_session: HostSessionId) -> Term<'a> {
    // Settled close: blocks until embedded close has completed.
    match host().and_then(|h| h.close_session(host_session).map_err(|err| err.to_string())) {
        Ok(()) => encode_ok0(env),
        Err(err) => encode_error(env, err),
    }
}

#[rustler::nif]
pub fn register_notifier<'a>(
    env: Env<'a>,
    host_session: HostSessionId,
    owner: LocalPid,
    session_token: u64,
) -> Term<'a> {
    // Notifier is a wake-up signal only; Elixir must call `drain_events/1` for data.
    let notifier: HostNotifier = Arc::new(move |session_id| {
        let mut oenv = OwnedEnv::new();
        let _ = oenv.send_and_clear(&owner, |env| {
            (prehen_nif(), session_token, session_id).encode(env)
        });
    });

    match host().and_then(|h| {
        h.register_notifier(host_session, notifier)
            .map_err(|err| err.to_string())
    }) {
        Ok(()) => encode_ok0(env),
        Err(err) => encode_error(env, err),
    }
}

#[cfg(test)]
mod tests {
    use rustler::codegen_runtime::inventory;

    #[test]
    #[allow(unsafe_code)]
    fn nif_host_exports_registered_in_inventory() {
        // Rustler registers `#[rustler::nif]` functions via inventory collection.
        // This test asserts the *exact* Elixir-visible surface and fails if any
        // extra NIF exports are added to this crate.
        use std::collections::BTreeMap;
        use std::ffi::CStr;

        let expected: BTreeMap<String, u32> = [
            ("availability".to_string(), 0_u32),
            ("open_session".to_string(), 1_u32),
            ("register_notifier".to_string(), 3_u32),
            ("send_message".to_string(), 2_u32),
            ("abort".to_string(), 1_u32),
            ("drain_events".to_string(), 1_u32),
            ("close_session".to_string(), 1_u32),
        ]
        .into_iter()
        .collect();

        let items: Vec<(String, u32)> = inventory::iter::<rustler::Nif>()
            .map(|nif| {
                let name = unsafe { CStr::from_ptr(nif.name) }
                    .to_str()
                    .expect("NIF name must be valid UTF-8")
                    .to_string();
                (name, nif.arity as u32)
            })
            .collect();

        let exported: BTreeMap<String, u32> = items.into_iter().collect();

        assert_eq!(
            exported, expected,
            "unexpected Rustler NIF surface; this must match the Elixir-visible API exactly"
        );
    }
}
