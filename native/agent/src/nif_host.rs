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

#[rustler::nif(schedule = "DirtyCpu")]
pub fn drain_events<'a>(env: Env<'a>, host_session: HostSessionId) -> Term<'a> {
    match host().and_then(|h| h.drain_events(host_session).map_err(|err| err.to_string())) {
        Ok(events_json) => encode_ok(env, events_json),
        Err(err) => encode_error(env, err),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn send_message<'a>(env: Env<'a>, host_session: HostSessionId, request_json: String) -> Term<'a> {
    match host().and_then(|h| h.send_message(host_session, &request_json).map_err(|err| err.to_string())) {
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
        let _ =
            oenv.send_and_clear(&owner, |env| (prehen_nif(), session_token, session_id).encode(env));
    });

    match host().and_then(|h| h.register_notifier(host_session, notifier).map_err(|err| err.to_string())) {
        Ok(()) => encode_ok0(env),
        Err(err) => encode_error(env, err),
    }
}

#[cfg(test)]
mod tests {
    use rustler::codegen_runtime::inventory;

    #[test]
    fn nif_host_exports_registered_in_inventory() {
        // Rustler 0.37 registers NIFs via inventory collection. This test ensures the
        // intended surface is present and has the expected Elixir-visible arities.
        let nifs: Vec<_> = inventory::iter::<rustler::Nif>().collect();
        assert!(
            nifs.len() >= 6,
            "expected at least 6 NIF exports, got {}",
            nifs.len()
        );

        let mut arities: Vec<u32> = nifs.iter().map(|nif| nif.arity as u32).collect();
        arities.sort_unstable();
        // At minimum, the host-backed surface should exist with these arities:
        // 1: open_session, abort, drain_events, close_session
        // 2: send_message
        // 3: register_notifier
        assert!(arities.windows(4).any(|w| w == [1, 1, 1, 1]));
        assert!(arities.contains(&2));
        assert!(arities.contains(&3));
    }
}
