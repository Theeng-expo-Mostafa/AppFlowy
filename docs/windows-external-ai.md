# Windows AppFlowy 0.15.3 External AI Integration

This document describes the separate, opt-in External AI panel added to AppFlowy Desktop AI Settings while keeping Local AI (Ollama) intact.

## Overview

- **Preserves Ollama**: `LocalAISetting` and `OllamaSettingPage` remain untouched.
- **Accessible Separate Panel**: `ExternalAISetting` is mounted in both `SettingsAIView` (server workspaces) and `LocalSettingsAIView` (local workspaces), using keyboard focus traversal, explicit `Semantics` labels/live regions, obscured bearer key inputs, and selectable response output.
- **Explicit Opt-In (Zero Auto Traffic)**: Disabled by default. Opening Settings, toggling opt-in, or typing in fields sends zero network traffic and launches zero helper processes. Requests run only on explicit clicks (**Test Connection**, **Refresh Models**, **Send Prompt**).

## Supported Providers

1. **OpenCode Go (HTTPS)**
   - Chat Completions: `https://opencode.ai/inference/go/openai/v1/chat/completions`
   - Models List: `https://opencode.ai/inference/go/v1/models`
2. **Custom OpenAI-Compatible (HTTPS)**
   - Accepts an HTTPS base URL (for example `https://api.example.com/v1` or `https://api.example.com/openai`).
   - Normalizes to `<base>/chat/completions` and `<base>/models` (appending `/v1` when absent).
   - Rejects non-HTTPS schemes (`http://`, `file://`, `javascript:`), embedded URL credentials, query strings, fragments, and full endpoint paths.
3. **OpenCode Agent SDK (Isolated On-Demand Stdio Helper)**
   - Invokes `tools/external_ai_opencode_helper/opencode_agent_helper.mjs` on demand via Node.js in an isolated empty temporary directory with a minimal sanitized environment.
   - Integrates with `@opencode-ai/sdk` using an explicit model ID, deny-all tool permissions (`tools: {}`), zero workspace access, and `noFallback: true`.
   - **Fails closed** (`HELPER_UNAVAILABLE` / `SDK_UNAVAILABLE`) if Node.js, the helper script, or `@opencode-ai/sdk` is unavailable — never falls back to HTTP or another model.

## Security Guarantees

- **Session-Only Masked Bearer Key**: Stored only in memory (`obscureText: true`, never persisted to disk/preferences/database, never logged, excluded from `toString()`/`toJSON()`).
- **Automatic Key Reset**: Switching providers, changing the custom endpoint URL, disabling opt-in, or disposing the view immediately clears the in-memory bearer key and input field.
- **Redirect Blocking**: `followRedirects = false` and `maxRedirects = 0` prevent 3xx redirects from leaking `Authorization: Bearer ...` headers.
- **Safe Error Redaction**: Upstream errors are sanitized to scrub bearer tokens and API key patterns before display.
- **Timeouts & Cancellation**: Request and streaming idle timeouts are enforced, and an explicit **Cancel** control aborts active HTTP requests or terminates the stdio helper process.
- **No Tools & No Paid Fallback**: Chat payloads never send `tools`, `functions`, or `tool_choice`, and HTTP 404/429/5xx errors fail cleanly on the first attempt without retrying another model or provider.
- **Streaming**: Supports incremental SSE (`text/event-stream`) deltas with graceful non-streaming JSON handling for the same explicit model.

## Key Files

- `frontend/appflowy_flutter/lib/workspace/presentation/settings/pages/setting_ai_view/settings_ai_view.dart`
- `frontend/appflowy_flutter/lib/workspace/presentation/settings/pages/setting_ai_view/local_settings_ai_view.dart`
- `frontend/appflowy_flutter/lib/workspace/presentation/settings/pages/setting_ai_view/external_ai/external_ai_models.dart`
- `frontend/appflowy_flutter/lib/workspace/presentation/settings/pages/setting_ai_view/external_ai/external_ai_client.dart`
- `frontend/appflowy_flutter/lib/workspace/presentation/settings/pages/setting_ai_view/external_ai/opencode_agent_sdk_bridge.dart`
- `frontend/appflowy_flutter/lib/workspace/presentation/settings/pages/setting_ai_view/external_ai/external_ai_controller.dart`
- `frontend/appflowy_flutter/lib/workspace/presentation/settings/pages/setting_ai_view/external_ai/external_ai_setting.dart`
- `tools/external_ai_opencode_helper/external_ai_core.mjs`
- `tools/external_ai_opencode_helper/opencode_agent_helper.mjs`
- `tools/external_ai_opencode_helper/test/external_ai.test.mjs`
- `frontend/appflowy_flutter/test/unit_test/settings/external_ai_service_test.dart`
- `.github/workflows/windows_external_ai_manual.yml`

## Verification

Run locally without downloading toolchains:

```powershell
git diff --check
node --test tools/external_ai_opencode_helper/test/external_ai.test.mjs
```

When Flutter 3.27.4 is available (or via manual GitHub Actions workflow `.github/workflows/windows_external_ai_manual.yml`, which uses no secrets and does not publish releases):

```powershell
cd frontend/appflowy_flutter
flutter analyze lib/workspace/presentation/settings/pages/setting_ai_view/external_ai test/unit_test/settings/external_ai_service_test.dart
flutter test test/unit_test/settings/external_ai_service_test.dart
```

## Limitations

- Using the **OpenCode Agent SDK** provider requires Node.js and `@opencode-ai/sdk` to be installed in a runtime-resolvable location; otherwise it fails closed with `SDK_UNAVAILABLE`.
- In environments without Flutter/Dart/Rust toolchains installed, Dart compilation/widget tests and full Windows binary builds are deferred to the manual Windows CI workflow.
- External AI is intentionally isolated to the desktop AI Settings panel and does not alter existing Ollama or AppFlowy Cloud AI editor pipelines.
