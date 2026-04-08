use rustler::{Env, Term};

rustler::atoms! {
    transport_unavailable
}

pub fn transport_unavailable_term<'a>(env: Env<'a>) -> Term<'a> {
    env.error_tuple(transport_unavailable())
}

#[allow(dead_code)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    TransportUnavailable,
}
