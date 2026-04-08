//! Provider implementations for the MVP gateway runtime.
//!
//! Prehen Agent uses retained OpenAI-compatible gateway transports for runtime models.

use crate::error::{Error, Result};
use crate::http::client::{Client, RequestBuilder};
use crate::models::ModelEntry;
use crate::provider::Provider;
use crate::vcr::{VCR_ENV_MODE, VcrRecorder};
use std::collections::HashMap;
use std::env;
use std::sync::Arc;
use url::Url;

pub mod openai;
pub mod openai_responses;

pub(super) fn first_non_empty_header_value_case_insensitive(
    headers: &HashMap<String, String>,
    names: &[&str],
) -> Option<String> {
    headers.iter().find_map(|(key, value)| {
        names
            .iter()
            .any(|name| key.eq_ignore_ascii_case(name))
            .then_some(value.trim())
            .filter(|value| !value.is_empty())
            .map(ToString::to_string)
    })
}

pub(super) fn apply_headers_ignoring_blank_auth_overrides<'a>(
    mut request: RequestBuilder<'a>,
    headers: &HashMap<String, String>,
    auth_names: &[&str],
) -> RequestBuilder<'a> {
    for (key, value) in headers {
        let is_blank_auth_override =
            auth_names.iter().any(|name| key.eq_ignore_ascii_case(name)) && value.trim().is_empty();
        if is_blank_auth_override {
            continue;
        }
        request = request.header(key, value);
    }
    request
}

fn vcr_client_if_enabled() -> Result<Option<Client>> {
    if env::var(VCR_ENV_MODE).is_err() {
        return Ok(None);
    }

    let test_name = env::var("PREHEN_AGENT_VCR_TEST_NAME")
        .unwrap_or_else(|_| "prehen_agent_runtime".to_string());
    let recorder = VcrRecorder::new(&test_name)?;
    Ok(Some(Client::new().with_vcr(recorder)))
}

pub fn create_provider(entry: &ModelEntry) -> Result<Arc<dyn Provider>> {
    create_openai_compatible_provider(entry)
}

pub fn create_openai_compatible_provider(entry: &ModelEntry) -> Result<Arc<dyn Provider>> {
    let vcr_client = vcr_client_if_enabled()?;
    let client = vcr_client.unwrap_or_else(Client::new);
    let api = entry.model.api.as_str();
    tracing::debug!(
        event = "prehen_agent.provider.factory.select_gateway",
        provider = %entry.model.provider,
        api = %api,
        base_url = %entry.model.base_url,
        "Selecting OpenAI-compatible provider"
    );

    match api {
        "openai-completions" => Ok(Arc::new(
            openai::OpenAIProvider::new(entry.model.id.clone())
                .with_provider_name(entry.model.provider.clone())
                .with_base_url(normalize_openai_base(&entry.model.base_url))
                .with_compat(entry.compat.clone())
                .with_client(client),
        )),
        "openai-responses" => Ok(Arc::new(
            openai_responses::OpenAIResponsesProvider::new(entry.model.id.clone())
                .with_provider_name(entry.model.provider.clone())
                .with_base_url(normalize_openai_responses_base(&entry.model.base_url))
                .with_compat(entry.compat.clone())
                .with_client(client),
        )),
        other => Err(Error::validation(format!(
            "unsupported gateway protocol: {other}"
        ))),
    }
}

fn trimmed_url_path(url: &Url) -> &str {
    match url.path().trim_end_matches('/') {
        "" => "/",
        trimmed => trimmed,
    }
}

fn canonicalize_url_path(url: &Url) -> String {
    let mut canonical = url.clone();
    canonical.set_path(trimmed_url_path(url));
    canonical.to_string()
}

fn replace_url_path(url: &Url, path: &str) -> String {
    let mut updated = url.clone();
    updated.set_path(path);
    updated.to_string()
}

fn append_url_path(url: &Url, suffix: &str) -> String {
    let base_path = trimmed_url_path(url);
    let path = if base_path == "/" {
        format!("/{suffix}")
    } else {
        format!("{base_path}/{suffix}")
    };
    replace_url_path(url, &path)
}

fn strip_url_path_suffix(url: &Url, suffix: &str) -> Option<Url> {
    let base_path = trimmed_url_path(url);
    let prefix = base_path.strip_suffix(suffix)?;
    let mut stripped = url.clone();
    stripped.set_path(if prefix.is_empty() { "/" } else { prefix });
    Some(stripped)
}

fn is_official_https_origin(url: &Url, host: &str, default_port: u16) -> bool {
    url.scheme().eq_ignore_ascii_case("https")
        && url
            .host_str()
            .is_some_and(|candidate| candidate.eq_ignore_ascii_case(host))
        && url.port_or_known_default() == Some(default_port)
        && trimmed_url_path(url) == "/"
}

pub fn normalize_openai_base(base_url: &str) -> String {
    let trimmed = base_url.trim();
    if trimmed.is_empty() {
        return "https://api.openai.com/v1/chat/completions".to_string();
    }

    let mut base_for_fallback = trimmed.trim_end_matches('/').to_string();

    if let Ok(url) = Url::parse(trimmed) {
        if url.cannot_be_a_base() {
            base_for_fallback = url.as_str().trim_end_matches('/').to_string();
        } else {
            if trimmed_url_path(&url).ends_with("/chat/completions") {
                return canonicalize_url_path(&url);
            }
            let url = strip_url_path_suffix(&url, "/responses").unwrap_or(url);
            if is_official_https_origin(&url, "api.openai.com", 443) {
                return replace_url_path(&url, "/v1/chat/completions");
            }
            return append_url_path(&url, "chat/completions");
        }
    }

    let base_url = base_for_fallback;
    if base_url.ends_with("/chat/completions") {
        return base_url;
    }
    let base_url = base_url
        .strip_suffix("/responses")
        .unwrap_or(base_url.as_str());
    format!("{base_url}/chat/completions")
}

pub fn normalize_openai_responses_base(base_url: &str) -> String {
    let trimmed = base_url.trim();
    if trimmed.is_empty() {
        return "https://api.openai.com/v1/responses".to_string();
    }

    let mut base_for_fallback = trimmed.trim_end_matches('/').to_string();

    if let Ok(url) = Url::parse(trimmed) {
        if url.cannot_be_a_base() {
            base_for_fallback = url.as_str().trim_end_matches('/').to_string();
        } else {
            if trimmed_url_path(&url).ends_with("/responses") {
                return canonicalize_url_path(&url);
            }
            let url = strip_url_path_suffix(&url, "/chat/completions").unwrap_or(url);
            if is_official_https_origin(&url, "api.openai.com", 443) {
                return replace_url_path(&url, "/v1/responses");
            }
            return append_url_path(&url, "responses");
        }
    }

    let base_url = base_for_fallback;
    if base_url.ends_with("/responses") {
        return base_url;
    }
    let base_url = base_url
        .strip_suffix("/chat/completions")
        .unwrap_or(base_url.as_str());
    format!("{base_url}/responses")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::{CompatConfig, ModelEntry};
    use crate::provider::{InputType, Model, ModelCost};
    use std::collections::HashMap;

    fn make_entry(provider: &str, model_id: &str, api: &str, base_url: &str) -> ModelEntry {
        ModelEntry {
            model: Model {
                id: model_id.to_string(),
                name: model_id.to_string(),
                api: api.to_string(),
                provider: provider.to_string(),
                base_url: base_url.to_string(),
                reasoning: true,
                input: vec![InputType::Text],
                cost: ModelCost {
                    input: 0.0,
                    output: 0.0,
                    cache_read: 0.0,
                    cache_write: 0.0,
                },
                context_window: 128_000,
                max_tokens: 16_384,
                headers: HashMap::new(),
            },
            api_key: None,
            headers: HashMap::new(),
            auth_header: true,
            compat: None,
        }
    }

    #[test]
    fn create_provider_preserves_runtime_provider_label() {
        let entry = make_entry(
            "acme-gateway",
            "gpt-5.4",
            "openai-completions",
            "https://gateway.example.com/v1",
        );
        let provider = create_provider(&entry).expect("provider");
        assert_eq!(provider.name(), "acme-gateway");
        assert_eq!(provider.model_id(), "gpt-5.4");
        assert_eq!(provider.api(), "openai-completions");
    }

    #[test]
    fn create_provider_passes_compat_through() {
        let mut entry = make_entry(
            "gateway",
            "gpt-5.4",
            "openai-completions",
            "https://gateway.example.com/v1",
        );
        entry.compat = Some(CompatConfig {
            supports_streaming: Some(true),
            ..CompatConfig::default()
        });
        let provider = create_provider(&entry).expect("provider");
        assert_eq!(provider.name(), "gateway");
        assert_eq!(provider.model_id(), "gpt-5.4");
        assert_eq!(provider.api(), "openai-completions");
    }

    #[test]
    fn create_provider_accepts_openai_responses_gateway_protocol() {
        let entry = make_entry(
            "gateway",
            "gpt-5.4",
            "openai-responses",
            "https://gateway.example.com/v1",
        );
        let provider = create_provider(&entry).expect("provider");
        assert_eq!(provider.name(), "gateway");
        assert_eq!(provider.model_id(), "gpt-5.4");
        assert_eq!(provider.api(), "openai-responses");
    }

    #[test]
    fn create_provider_rejects_unknown_gateway_protocol() {
        let entry = make_entry(
            "gateway",
            "gpt-5.4",
            "legacy-protocol",
            "https://gateway.example.com/v1",
        );
        let err = match create_provider(&entry) {
            Ok(_) => panic!("unsupported protocol should fail"),
            Err(err) => err,
        };
        assert!(err.to_string().contains("unsupported gateway protocol"));
    }

    #[test]
    fn normalize_openai_base_appends_chat_completions_to_v1() {
        assert_eq!(
            normalize_openai_base("https://api.openai.com/v1"),
            "https://api.openai.com/v1/chat/completions"
        );
    }

    #[test]
    fn normalize_openai_base_rewrites_responses_suffix() {
        assert_eq!(
            normalize_openai_base("https://api.openai.com/v1/responses"),
            "https://api.openai.com/v1/chat/completions"
        );
    }

    #[test]
    fn normalize_openai_base_appends_chat_completions_for_custom_gateway() {
        assert_eq!(
            normalize_openai_base("https://gateway.example.com/v1"),
            "https://gateway.example.com/v1/chat/completions"
        );
    }

    #[test]
    fn normalize_openai_responses_base_rewrites_chat_completions_suffix() {
        assert_eq!(
            normalize_openai_responses_base("https://api.openai.com/v1/chat/completions"),
            "https://api.openai.com/v1/responses"
        );
    }
}
