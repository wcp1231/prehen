//! Minimal runtime model support for the headless gateway MVP.

use crate::error::Error;
use crate::provider::{InputType, Model, ModelCost};
use crate::provider_metadata::split_provider_model_spec;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::PathBuf;

const INPUT_TEXT_AND_IMAGE: [InputType; 2] = [InputType::Text, InputType::Image];

#[derive(Debug, Clone)]
pub struct ModelEntry {
    pub model: Model,
    pub api_key: Option<String>,
    pub headers: HashMap<String, String>,
    pub auth_header: bool,
    pub compat: Option<CompatConfig>,
}

impl ModelEntry {
    pub fn supports_xhigh(&self) -> bool {
        matches!(
            self.model.id.as_str(),
            "gpt-5.1-codex-max"
                | "gpt-5.2"
                | "gpt-5.4"
                | "gpt-5.2-codex"
                | "gpt-5.3-codex"
                | "gpt-5.3-codex-spark"
        )
    }

    pub fn clamp_thinking_level(
        &self,
        thinking: crate::model::ThinkingLevel,
    ) -> crate::model::ThinkingLevel {
        if !self.model.reasoning {
            return crate::model::ThinkingLevel::Off;
        }
        if thinking == crate::model::ThinkingLevel::XHigh && !self.supports_xhigh() {
            return crate::model::ThinkingLevel::High;
        }
        thinking
    }
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CompatConfig {
    pub supports_store: Option<bool>,
    pub supports_developer_role: Option<bool>,
    pub supports_reasoning_effort: Option<bool>,
    pub supports_usage_in_streaming: Option<bool>,
    pub supports_tools: Option<bool>,
    pub supports_streaming: Option<bool>,
    pub supports_parallel_tool_calls: Option<bool>,
    pub max_tokens_field: Option<String>,
    pub system_role_name: Option<String>,
    pub stop_reason_field: Option<String>,
    pub custom_headers: Option<HashMap<String, String>>,
}

#[derive(Debug, Clone)]
pub struct ModelRegistry {
    models: Vec<ModelEntry>,
}

pub(crate) fn normalize_api_key_opt(api_key: Option<String>) -> Option<String> {
    api_key.and_then(|key| {
        let trimmed = key.trim();
        (!trimmed.is_empty()).then(|| trimmed.to_string())
    })
}

pub fn parse_gateway_model_entry(model_spec: &str, base_url: &str) -> Result<ModelEntry, Error> {
    parse_gateway_model_entry_with_api_key(model_spec, base_url, None)
}

pub fn parse_gateway_model_entry_with_api_key(
    model_spec: &str,
    base_url: &str,
    api_key: Option<String>,
) -> Result<ModelEntry, Error> {
    let Some((provider, model_id)) = split_provider_model_spec(model_spec) else {
        return Err(Error::validation(
            "--model must use <provider>/<model> format",
        ));
    };

    let trimmed_base_url = base_url.trim();
    if trimmed_base_url.is_empty() {
        return Err(Error::validation("--base-url must not be empty"));
    }

    Ok(ModelEntry {
        model: Model {
            id: model_id.to_string(),
            name: model_id.to_string(),
            api: "openai-responses".to_string(),
            provider: provider.to_string(),
            base_url: trimmed_base_url.to_string(),
            reasoning: effective_reasoning(model_id, true),
            input: INPUT_TEXT_AND_IMAGE.to_vec(),
            cost: zero_cost(),
            context_window: 128_000,
            max_tokens: 16_384,
            headers: HashMap::new(),
        },
        api_key: normalize_api_key_opt(api_key),
        headers: HashMap::new(),
        auth_header: true,
        compat: None,
    })
}

pub(crate) fn model_requires_configured_credential(entry: &ModelEntry) -> bool {
    entry.auth_header
}

pub(crate) fn model_entry_is_ready(entry: &ModelEntry) -> bool {
    !model_requires_configured_credential(entry)
        || entry
            .api_key
            .as_ref()
            .is_some_and(|value| !value.trim().is_empty())
}

impl ModelRegistry {
    pub fn from_entries(models: Vec<ModelEntry>) -> Self {
        Self { models }
    }

    pub fn load(_models_path: Option<PathBuf>) -> Self {
        Self {
            models: built_in_models(),
        }
    }

    pub fn models(&self) -> &[ModelEntry] {
        &self.models
    }

    pub fn error(&self) -> Option<&str> {
        None
    }

    pub fn available_models(&self) -> Vec<&ModelEntry> {
        self.models
            .iter()
            .filter(|entry| model_entry_is_ready(entry))
            .collect()
    }

    pub fn get_available(&self) -> Vec<ModelEntry> {
        self.available_models().into_iter().cloned().collect()
    }

    pub fn find(&self, provider: &str, id: &str) -> Option<ModelEntry> {
        let provider = provider.trim();
        let id = id.trim();
        self.models
            .iter()
            .find(|entry| {
                entry.model.id.eq_ignore_ascii_case(id)
                    && entry.model.provider.eq_ignore_ascii_case(provider)
            })
            .cloned()
    }

    pub fn merge_entries(&mut self, entries: Vec<ModelEntry>) {
        for entry in entries {
            let entry_key = normalized_registry_key(&entry.model.provider, &entry.model.id);
            let exists = self.models.iter().any(|existing| {
                normalized_registry_key(&existing.model.provider, &existing.model.id) == entry_key
            });
            if !exists {
                self.models.push(entry);
            }
        }
    }
}

fn built_in_models() -> Vec<ModelEntry> {
    vec![ModelEntry {
        model: Model {
            id: "gpt-5.4".to_string(),
            name: "GPT-5.4".to_string(),
            api: "openai-responses".to_string(),
            provider: "openai".to_string(),
            base_url: "https://api.openai.com/v1".to_string(),
            reasoning: true,
            input: INPUT_TEXT_AND_IMAGE.to_vec(),
            cost: zero_cost(),
            context_window: 400_000,
            max_tokens: 128_000,
            headers: HashMap::new(),
        },
        api_key: None,
        headers: HashMap::new(),
        auth_header: true,
        compat: None,
    }]
}

fn normalized_registry_key(provider: &str, model_id: &str) -> (String, String) {
    let provider = provider.trim().to_ascii_lowercase();
    let model_id = model_id.trim().to_ascii_lowercase();
    (provider, model_id)
}

fn zero_cost() -> ModelCost {
    ModelCost {
        input: 0.0,
        output: 0.0,
        cache_read: 0.0,
        cache_write: 0.0,
    }
}

fn effective_reasoning(model_id: &str, default_reasoning: bool) -> bool {
    if !default_reasoning {
        return false;
    }

    let normalized = model_id.trim().to_ascii_lowercase();
    normalized.contains("gpt-5")
        || normalized.contains("o1")
        || normalized.contains("o3")
        || normalized.contains("reason")
        || normalized.contains("think")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::ThinkingLevel;

    fn test_model_entry(id: &str, provider: &str, reasoning: bool) -> ModelEntry {
        ModelEntry {
            model: Model {
                id: id.to_string(),
                name: id.to_string(),
                api: "openai-responses".to_string(),
                provider: provider.to_string(),
                base_url: "https://gateway.example.test/v1".to_string(),
                reasoning,
                input: vec![InputType::Text],
                cost: zero_cost(),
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
    fn built_in_models_are_minimal_for_gateway_mvp() {
        let registry = ModelRegistry::load(None);
        let models = registry.models();

        assert_eq!(models.len(), 1);
        assert_eq!(models[0].model.provider, "openai");
        assert_eq!(models[0].model.id, "gpt-5.4");
        assert_eq!(models[0].model.api, "openai-responses");
        assert_eq!(models[0].api_key, None);
    }

    #[test]
    fn parse_gateway_model_entry_defaults_to_responses() {
        let entry = parse_gateway_model_entry_with_api_key(
            "openai/gpt-5.4",
            "https://gateway.example/v1",
            Some(" gateway-key ".to_string()),
        )
        .expect("gateway entry");
        assert_eq!(entry.model.provider, "openai");
        assert_eq!(entry.model.id, "gpt-5.4");
        assert_eq!(entry.model.api, "openai-responses");
        assert_eq!(entry.model.base_url, "https://gateway.example/v1");
        assert_eq!(entry.api_key.as_deref(), Some("gateway-key"));
    }

    #[test]
    fn parse_gateway_model_entry_rejects_invalid_values() {
        assert!(parse_gateway_model_entry("openai", "https://gateway.example/v1").is_err());
        assert!(parse_gateway_model_entry("openai/gpt-5.4", "").is_err());
    }

    #[test]
    fn normalize_api_key_opt_trims_and_filters_empty_values() {
        assert_eq!(
            normalize_api_key_opt(Some(" secret ".to_string())).as_deref(),
            Some("secret")
        );
        assert!(normalize_api_key_opt(Some("   ".to_string())).is_none());
    }

    #[test]
    fn model_registry_find_matches_provider_case_insensitively() {
        let registry =
            ModelRegistry::from_entries(vec![test_model_entry("router-model", "gateway", true)]);
        assert!(registry.find("GATEWAY", "ROUTER-MODEL").is_some());
    }

    #[test]
    fn model_registry_merge_entries_deduplicates_case_insensitively() {
        let mut registry =
            ModelRegistry::from_entries(vec![test_model_entry("gpt-5.4", "openai", true)]);
        registry.merge_entries(vec![
            test_model_entry("GPT-5.4", "OPENAI", true),
            test_model_entry("other-model", "acme", true),
        ]);
        assert_eq!(registry.models().len(), 2);
        assert!(registry.find("acme", "other-model").is_some());
    }

    #[test]
    fn model_entry_requires_configured_credential_when_auth_header_enabled() {
        let entry = test_model_entry("gpt-5.4", "openai", true);
        assert!(model_requires_configured_credential(&entry));
        assert!(!model_entry_is_ready(&entry));
    }

    #[test]
    fn model_entry_is_ready_for_keyless_targets() {
        let mut entry = test_model_entry("local-model", "local", true);
        entry.auth_header = false;
        assert!(model_entry_is_ready(&entry));
    }

    #[test]
    fn compat_config_deserializes_camel_case_fields() {
        let json = r#"{
            "supportsStore": true,
            "supportsDeveloperRole": false,
            "supportsReasoningEffort": true,
            "supportsUsageInStreaming": false,
            "supportsTools": true,
            "supportsStreaming": true,
            "supportsParallelToolCalls": false,
            "maxTokensField": "max_completion_tokens",
            "systemRoleName": "developer",
            "stopReasonField": "finish_reason",
            "customHeaders": {"X-Test": "1"}
        }"#;
        let compat: CompatConfig = serde_json::from_str(json).expect("parse compat");
        assert_eq!(compat.supports_store, Some(true));
        assert_eq!(compat.system_role_name.as_deref(), Some("developer"));
        assert_eq!(
            compat
                .custom_headers
                .as_ref()
                .and_then(|headers| headers.get("X-Test"))
                .map(String::as_str),
            Some("1")
        );
    }

    #[test]
    fn supports_xhigh_for_known_models() {
        assert!(test_model_entry("gpt-5.4", "openai", true).supports_xhigh());
        assert!(!test_model_entry("gpt-4o", "openai", true).supports_xhigh());
    }

    #[test]
    fn clamp_thinking_level_respects_reasoning_capabilities() {
        let non_reasoning = test_model_entry("plain-model", "openai", false);
        assert_eq!(
            non_reasoning.clamp_thinking_level(ThinkingLevel::High),
            ThinkingLevel::Off
        );

        let limited = test_model_entry("gpt-4o", "openai", true);
        assert_eq!(
            limited.clamp_thinking_level(ThinkingLevel::XHigh),
            ThinkingLevel::High
        );

        let full = test_model_entry("gpt-5.4", "openai", true);
        assert_eq!(
            full.clamp_thinking_level(ThinkingLevel::XHigh),
            ThinkingLevel::XHigh
        );
    }
}
