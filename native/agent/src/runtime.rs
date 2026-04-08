use rustler::{Env, NifResult, Term};

#[rustler::nif]
pub fn open_session<'a>(env: Env<'a>, _session_context: Term<'a>) -> NifResult<Term<'a>> {
    Ok(crate::events::transport_unavailable_term(env))
}

#[rustler::nif]
pub fn submit_turn<'a>(env: Env<'a>, _turn_envelope: Term<'a>) -> NifResult<Term<'a>> {
    Ok(crate::events::transport_unavailable_term(env))
}

#[rustler::nif]
pub fn send_control<'a>(env: Env<'a>, _control_message: Term<'a>) -> NifResult<Term<'a>> {
    Ok(crate::events::transport_unavailable_term(env))
}

#[rustler::nif]
pub fn recv_event<'a>(env: Env<'a>, _timeout: Term<'a>) -> NifResult<Term<'a>> {
    Ok(crate::events::transport_unavailable_term(env))
}

#[allow(dead_code)]
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RuntimeState {
    pub started: bool,
}
