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
        // Rustler registers `#[rustler::nif]` functions via inventory collection.
        // This test asserts the *exact* Elixir-visible surface and fails if any
        // extra NIF exports are added to this crate.
        use rustler::codegen_runtime::c_char;
        use std::collections::BTreeMap;

        // NOTE: This crate forbids `unsafe` at build time (`-F unsafe-code`), and Rustler's
        // inventory stores raw C string pointers (`*const c_char`) for function names. We can't
        // safely dereference these pointers to read the string contents. Instead, we compare
        // against the exact pointers Rustler_codegen generates (`concat!(name, "\\0").as_ptr()`),
        // and assert the export set is exactly our expected surface.
        let expected: BTreeMap<usize, (String, u32)> = [
            (
                concat!("open_session", "\0").as_ptr() as *const c_char as usize,
                ("open_session".to_string(), 1_u32),
            ),
            (
                concat!("register_notifier", "\0").as_ptr() as *const c_char as usize,
                ("register_notifier".to_string(), 3_u32),
            ),
            (
                concat!("send_message", "\0").as_ptr() as *const c_char as usize,
                ("send_message".to_string(), 2_u32),
            ),
            (
                concat!("abort", "\0").as_ptr() as *const c_char as usize,
                ("abort".to_string(), 1_u32),
            ),
            (
                concat!("drain_events", "\0").as_ptr() as *const c_char as usize,
                ("drain_events".to_string(), 1_u32),
            ),
            (
                concat!("close_session", "\0").as_ptr() as *const c_char as usize,
                ("close_session".to_string(), 1_u32),
            ),
        ]
        .into_iter()
        .collect();

        let exported: BTreeMap<usize, u32> = inventory::iter::<rustler::Nif>()
            .map(|nif| (nif.name as usize, nif.arity as u32))
            .collect();

        assert_eq!(
            exported.len(),
            expected.len(),
            "expected exactly {} NIF exports, got {}",
            expected.len(),
            exported.len()
        );

        for (ptr, (name, arity)) in &expected {
            let Some(actual_arity) = exported.get(ptr) else {
                panic!("missing NIF export for {name}/{arity}");
            };
            assert_eq!(actual_arity, arity, "wrong arity for {name}");
        }

        // Fail if there are any unexpected exports (this catches accidental extra `#[rustler::nif]`).
        for (ptr, arity) in &exported {
            if !expected.contains_key(ptr) {
                panic!("unexpected NIF export with arity {arity} (name pointer {ptr})");
            }
        }
    }
}
