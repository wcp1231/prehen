//! Minimal provider metadata for the headless gateway MVP.

const GATEWAY_AUTH_ENV_KEYS: &[&str] = &[
    "PREHEN_AGENT_RUNTIME_API_KEY",
    "PREHEN_AGENT_GATEWAY_API_KEY",
    "OPENAI_API_KEY",
];

pub fn provider_auth_env_keys(provider_id: &str) -> &'static [&'static str] {
    if provider_id.trim().is_empty() {
        return &[];
    }

    GATEWAY_AUTH_ENV_KEYS
}

/// Split a `"provider/model"` spec into `(provider, model_id)`.
pub fn split_provider_model_spec(model_spec: &str) -> Option<(&str, &str)> {
    let (provider, model_id) = model_spec.split_once('/')?;
    let provider = provider.trim();
    let model_id = model_id.trim();
    if provider.is_empty() || model_id.is_empty() {
        return None;
    }
    Some((provider, model_id))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gateway_env_defaults_apply_to_any_runtime_provider_label() {
        assert_eq!(
            provider_auth_env_keys("openai"),
            &[
                "PREHEN_AGENT_RUNTIME_API_KEY",
                "PREHEN_AGENT_GATEWAY_API_KEY",
                "OPENAI_API_KEY"
            ]
        );
        assert_eq!(
            provider_auth_env_keys("acme-gateway"),
            &[
                "PREHEN_AGENT_RUNTIME_API_KEY",
                "PREHEN_AGENT_GATEWAY_API_KEY",
                "OPENAI_API_KEY"
            ]
        );
        assert_eq!(provider_auth_env_keys(""), &[] as &[&str]);
    }

    #[test]
    fn split_provider_model_spec_preserves_nested_model_paths() {
        let parsed = split_provider_model_spec("gateway/openai/gpt-5.4").expect("provider/model");
        assert_eq!(parsed, ("gateway", "openai/gpt-5.4"));
        assert!(split_provider_model_spec("provider-only").is_none());
        assert!(split_provider_model_spec("provider/").is_none());
        assert!(split_provider_model_spec("/model").is_none());
    }
}
