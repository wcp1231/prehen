.PHONY: test-gateway test-frontend test-vfs test-integration check build-gateway build-frontend build-vfs package

test-gateway:
	mix test

test-frontend:
	cd frontend && bun run test

test-vfs:
	cargo test --manifest-path native/vfs/Cargo.toml

test-integration:
	PORT=4033 mix test test/prehen_web/controllers/inbox_page_controller_test.exs test/prehen/agents/wrappers/pi_json_v1_contract_test.exs

check: test-gateway test-frontend test-vfs test-integration

build-gateway:
	mix compile

build-frontend:
	mix prehen.build_frontend

build-vfs:
	mix prehen.build_vfs

package:
	MIX_ENV=prod mix prehen.package
	SECRET_KEY_BASE=$${SECRET_KEY_BASE:-prehen-local-package-secret-key-base} PORT=$${PORT:-4000} MIX_ENV=prod mix release
