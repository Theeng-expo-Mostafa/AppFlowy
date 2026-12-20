#!/usr/bin/env node
/**
 * Isolated on-demand stdio helper for opt-in OpenCode Agent SDK execution.
 *
 * Security invariants:
 * - Opt-in only (fails closed when optIn !== true).
 * - Explicit model required for prompts; zero paid/model/provider fallback.
 * - No tools, no MCP servers, no workspace access (permission deny-all).
 * - Session-only credentials passed over stdin only; never persisted or logged.
 * - Fails closed with SDK_UNAVAILABLE if @opencode-ai/sdk is not installed.
 */

import { pathToFileURL } from 'node:url';
import { ExternalAIError, sanitizeErrorMessage } from './external_ai_core.mjs';

const FORBIDDEN_POLICY_KEYS = [
  'tools',
  'mcpServers',
  'workspacePath',
  'workspaceDir',
  'projectDir',
  'cwd',
  'fallbackModel',
  'fallbackProvider',
];

const DENY_ALL_PERMISSIONS = Object.freeze({
  '*': 'deny',
  bash: 'deny',
  edit: 'deny',
  read: 'deny',
  write: 'deny',
  glob: 'deny',
  grep: 'deny',
  webfetch: 'deny',
  mcp: 'deny',
  task: 'deny',
});

export function validateHelperRequest(request) {
  if (!request || typeof request !== 'object' || Array.isArray(request)) {
    throw new ExternalAIError(
      'INVALID_REQUEST',
      'Helper request must be a JSON object.',
    );
  }

  if (request.optIn !== true) {
    throw new ExternalAIError(
      'OPT_IN_REQUIRED',
      'Explicit opt-in is required before running the OpenCode Agent SDK helper.',
    );
  }

  if (
    request.allowTools === true ||
    request.allowWorkspaceAccess === true ||
    request.allowFallback === true
  ) {
    throw new ExternalAIError(
      'POLICY_VIOLATION',
      'Tools, workspace access, and model fallback are strictly disabled in the isolated helper.',
    );
  }

  for (const key of FORBIDDEN_POLICY_KEYS) {
    if (request[key] !== undefined && request[key] !== null) {
      throw new ExternalAIError(
        'POLICY_VIOLATION',
        `Disallowed option "${key}" rejected by isolated helper policy.`,
      );
    }
  }

  const action = String(request.action ?? '').trim();
  if (!['sdk_status', 'health', 'list_models', 'prompt'].includes(action)) {
    throw new ExternalAIError(
      'INVALID_REQUEST',
      'Unsupported helper action.',
    );
  }

  if (action === 'prompt') {
    const model = String(request.model ?? '').trim();
    if (!model) {
      throw new ExternalAIError(
        'MISSING_MODEL',
        'An explicit model ID is required for OpenCode Agent SDK prompts.',
      );
    }
    const prompt = String(request.prompt ?? '').trim();
    if (!prompt) {
      throw new ExternalAIError(
        'MISSING_PROMPT',
        'Prompt text is required.',
      );
    }
  }

  return action;
}

export function parseExplicitModelSpec(rawModel) {
  const trimmed = String(rawModel ?? '').trim();
  const slashIndex = trimmed.indexOf('/');
  if (slashIndex > 0 && slashIndex < trimmed.length - 1) {
    return {
      providerID: trimmed.slice(0, slashIndex),
      modelID: trimmed.slice(slashIndex + 1),
      raw: trimmed,
    };
  }
  return {
    providerID: undefined,
    modelID: trimmed,
    raw: trimmed,
  };
}

export async function loadOpenCodeSdk() {
  const candidates = ['@opencode-ai/sdk'];
  for (const specifier of candidates) {
    try {
      const mod = await import(specifier);
      if (mod && (typeof mod.createOpencode === 'function')) {
        return { specifier, mod };
      }
    } catch {
      // Try next official OpenCode SDK entrypoint before failing closed.
    }
  }

  throw new ExternalAIError(
    'SDK_UNAVAILABLE',
    '@opencode-ai/sdk is not installed in the isolated helper environment. Failing closed with no fallback.',
  );
}

function extractTextFromSdkPromptResult(result) {
  if (!result) {
    return '';
  }
  if (typeof result === 'string') {
    return result;
  }
  if (typeof result.content === 'string') {
    return result.content;
  }
  if (typeof result.text === 'string') {
    return result.text;
  }

  const parts = Array.isArray(result.parts)
    ? result.parts
    : Array.isArray(result.data?.parts)
      ? result.data.parts
      : [];

  const textChunks = [];
  for (const part of parts) {
    if (part?.type === 'text' && typeof part.text === 'string') {
      textChunks.push(part.text);
    }
  }
  return textChunks.join('');
}

function assertNoSdkErrorEnvelope(response, message) {
  if (response?.error || response?.data?.error || response?.data?.info?.error ||
      response?.ok === false || response?.response?.ok === false) {
    // SDK errors may contain request headers or the full document.
    throw new ExternalAIError('HELPER_ERROR', message);
  }
}

function extractSessionId(resp) {
  const raw = resp?.data?.id ?? resp?.id;
  if (typeof raw !== 'string') {
    return null;
  }
  const trimmed = raw.trim();
  return trimmed ? trimmed : null;
}

async function closeSdkInstance(instance) {
  try {
    if (typeof instance?.server?.close === 'function') {
      await instance.server.close();
    } else if (typeof instance?.close === 'function') {
      await instance.close();
    }
  } catch {
    // Best-effort isolated server cleanup.
  }
}

async function createIsolatedSdkHandle(sdk, { apiKey, timeoutMs }) {
  const trimmedKey = String(apiKey ?? '').trim();
  if (!trimmedKey) throw new ExternalAIError('MISSING_KEY', 'Enter a Go session key.');
  if (/[\r\n]/.test(trimmedKey)) {
    throw new ExternalAIError('MISSING_KEY', 'Session key contains invalid control characters.');
  }
  const isolatedConfig = {
    permission: { ...DENY_ALL_PERMISSIONS },
    tools: {},
    mcp: {},
    enabled_providers: ['opencode-go'],
    provider: { 'opencode-go': { options: { apiKey: trimmedKey } } },
    autoupdate: false,
    share: 'disabled',
  };

  if (typeof sdk.createOpencode === 'function') {
    const instance = await sdk.createOpencode({
      hostname: '127.0.0.1',
      port: 0,
      timeout: timeoutMs,
      config: isolatedConfig,
    });
    try {
      assertNoSdkErrorEnvelope(
        instance,
        'OpenCode SDK returned an error while starting isolated local runtime.',
      );
      if (!instance?.client) {
        throw new ExternalAIError(
          'HELPER_ERROR',
          'OpenCode SDK did not return a client for the isolated local runtime.',
        );
      }
    } catch (err) {
      await closeSdkInstance(instance);
      throw err;
    }
    return {
      client: instance.client,
      close: async () => {
        await closeSdkInstance(instance);
      },
    };
  }

  throw new ExternalAIError(
    'SDK_UNAVAILABLE',
    'OpenCode SDK module did not export a supported client factory. Failing closed.',
  );
}

function normalizeModelList(raw) {
  const list = Array.isArray(raw)
    ? raw
    : Array.isArray(raw?.data)
      ? raw.data
      : Array.isArray(raw?.models)
        ? raw.models
        : [];

  const seen = new Set();
  const models = [];
  for (const entry of list) {
    const id =
      typeof entry === 'string'
        ? entry.trim()
        : typeof entry?.id === 'string'
          ? entry.id.trim()
          : '';
    if (id && !seen.has(id)) {
      seen.add(id);
      models.push({ id });
    }
  }
  models.sort((a, b) => a.id.localeCompare(b.id));
  return models;
}

export async function handleHelperRequest(
  request,
  {
    sdkLoader = loadOpenCodeSdk,
    onDelta = null,
    timeoutMs = 40000,
    signal = null,
  } = {},
) {
  const secretToRedact = typeof request?.apiKey === 'string' ? request.apiKey : '';
  const action = validateHelperRequest(request);

  if (signal?.aborted) {
    throw new ExternalAIError('CANCELLED', 'Request cancelled by user.');
  }

  const { specifier, mod: sdk } = await sdkLoader();

  if (signal?.aborted) {
    throw new ExternalAIError('CANCELLED', 'Request cancelled by user.');
  }

  if (action === 'sdk_status') {
    return {
      type: 'result',
      ok: true,
      action: 'sdk_status',
      probe: 'import_only',
      sdk: specifier,
      sdkLoaded: true,
      localSessionVerified: false,
      keyValidated: false,
      providerValidated: false,
      inferenceExecuted: false,
      isolated: true,
      toolsEnabled: false,
      workspaceAccess: false,
      fallbackAllowed: false,
      message: `OpenCode Agent SDK module loaded (${specifier}; import-only check, local isolated session and credentials not verified).`,
      models: [],
    };
  }

  let handle = null;
  let createdSessionId = null;
  try {
    handle = await createIsolatedSdkHandle(sdk, {
      apiKey: secretToRedact,
      timeoutMs,
    });

    if (signal?.aborted) {
      throw new ExternalAIError('CANCELLED', 'Request cancelled by user.');
    }

    if (action === 'list_models') {
      let models = [];
      if (typeof handle.client?.config?.providers === 'function') {
        const providersResp = await handle.client.config.providers({});
        assertNoSdkErrorEnvelope(
          providersResp,
          'OpenCode SDK returned an error while listing providers.',
        );
        const providers = providersResp?.data?.providers ?? providersResp?.providers ?? [];
        const collected = [];
        for (const p of providers) {
          const providerId = p?.id ?? '';
          const providerModels = p?.models ? Object.keys(p.models) : [];
          for (const modelId of providerModels) {
            collected.push(providerId ? `${providerId}/${modelId}` : modelId);
          }
        }
        models = normalizeModelList(collected);
      } else if (typeof handle.client?.models?.list === 'function') {
        const resp = await handle.client.models.list({});
        assertNoSdkErrorEnvelope(
          resp,
          'OpenCode SDK returned an error while listing models.',
        );
        models = normalizeModelList(resp);
      }
      return {
        type: 'result',
        ok: true,
        models,
      };
    }

    const checking = action === 'health';
    const modelSpec = checking ? null : parseExplicitModelSpec(request.model);
    if (modelSpec && modelSpec.providerID && modelSpec.providerID !== 'opencode-go') {
      throw new ExternalAIError('INVALID_PROVIDER', 'Choose an opencode-go model.');
    }
    if (typeof handle.client?.session?.create !== 'function') {
      throw new ExternalAIError(
        'HELPER_ERROR',
        'OpenCode SDK client does not support isolated session creation.',
      );
    }
    const sessionResp = await handle.client.session.create({
      body: {
        title: checking ? 'AppFlowy Local Probe' : 'AppFlowy External AI Isolated Prompt',
      },
      ...(signal ? { signal } : {}),
    });
    createdSessionId = extractSessionId(sessionResp);
    if (signal?.aborted) {
      throw new ExternalAIError('CANCELLED', 'Request cancelled by user.');
    }
    assertNoSdkErrorEnvelope(
      sessionResp,
      'OpenCode SDK returned an error while creating an isolated session.',
    );
    if (!createdSessionId) {
      throw new ExternalAIError(
        'HELPER_ERROR',
        'OpenCode SDK failed to create an isolated session.',
      );
    }

    if (checking) {
      return {
        type: 'result',
        ok: true,
        action: 'health',
        probe: 'local_session',
        sdk: specifier,
        sdkLoaded: true,
        localSessionVerified: true,
        keyValidated: false,
        providerValidated: false,
        inferenceExecuted: false,
        toolsEnabled: false,
        workspaceAccess: false,
        fallbackAllowed: false,
        message: 'Local SDK session created. No inference, key or provider validation performed.',
        models: [],
      };
    }

    const promptBody = {
      model: { providerID: 'opencode-go', modelID: modelSpec.modelID },
      tools: {},
      permission: { ...DENY_ALL_PERMISSIONS },
      noFallback: true,
      parts: [{ type: 'text', text: String(request.prompt).trim() }],
    };

    let content = '';
    if (
      request.stream !== false &&
      typeof handle.client.session.promptStream === 'function'
    ) {
      const iterable = await handle.client.session.promptStream({
        path: { id: createdSessionId },
        body: promptBody,
        signal,
      });
      for await (const chunk of iterable) {
        if (signal?.aborted) {
          throw new ExternalAIError('CANCELLED', 'Request cancelled by user.');
        }
        assertNoSdkErrorEnvelope(
          chunk,
          'OpenCode SDK returned an error while streaming prompt.',
        );
        const delta =
          typeof chunk === 'string'
            ? chunk
            : typeof chunk?.delta === 'string'
              ? chunk.delta
              : typeof chunk?.text === 'string'
                ? chunk.text
                : '';
        if (delta) {
          content += delta;
          onDelta?.(delta);
        }
      }
    } else {
      const promptResp = await handle.client.session.prompt({
        path: { id: createdSessionId },
        body: promptBody,
        signal,
      });
      assertNoSdkErrorEnvelope(
        promptResp,
        'OpenCode SDK returned an error while executing prompt.',
      );
      content = extractTextFromSdkPromptResult(promptResp);
      if (content) {
        onDelta?.(content);
      }
    }

    return {
      type: 'result',
      ok: true,
      model: modelSpec.raw,
      content,
      toolsEnabled: false,
      workspaceAccess: false,
      fallbackAllowed: false,
    };
  } catch (err) {
    if (signal?.aborted) {
      throw new ExternalAIError('CANCELLED', 'Request cancelled by user.');
    }
    if (err instanceof ExternalAIError) {
      throw new ExternalAIError(err.code, sanitizeErrorMessage(err.safeMessage, secretToRedact.trim()), err.statusCode);
    }
    throw new ExternalAIError('HELPER_ERROR', 'OpenCode SDK operation failed.');
  } finally {
    const runBoundedCleanup = async (fn, ms = 1500) => {
      let cleanupTimer = null;
      try {
        await Promise.race([
          Promise.resolve().then(fn),
          new Promise((resolve) => {
            cleanupTimer = setTimeout(resolve, ms);
          }),
        ]);
      } catch {
        // Best-effort isolated cleanup.
      } finally {
        clearTimeout(cleanupTimer);
      }
    };
    if (createdSessionId && typeof handle?.client?.session?.delete === 'function') {
      await runBoundedCleanup(() =>
        handle.client.session.delete({ path: { id: createdSessionId } }),
      );
    }
    if (handle) {
      await runBoundedCleanup(() => handle.close());
    }
  }
}

function writeNdjson(obj) {
  if (process.stdout.destroyed || !process.stdout.writable) {
    return;
  }
  try {
    process.stdout.write(`${JSON.stringify(obj)}\n`);
  } catch {
    // Ignore broken stdout pipe when parent process has already cancelled.
  }
}

async function readStdinUtf8(maxBytes = 512 * 1024, { signal = null, timeoutMs = 15000 } = {}) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let settled = false;

    const cleanup = () => {
      clearTimeout(timer);
      process.stdin.off('data', onData);
      process.stdin.off('error', onError);
      process.stdin.off('end', onEnd);
      if (signal) {
        signal.removeEventListener('abort', onAbort);
      }
    };

    const fail = (err) => {
      if (settled) {
        return;
      }
      settled = true;
      cleanup();
      process.stdin.destroy();
      reject(err);
    };

    const onAbort = () => {
      fail(new ExternalAIError('CANCELLED', 'Request cancelled by user.'));
    };

    const onData = (chunk) => {
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      total += buf.length;
      if (total > maxBytes) {
        fail(new ExternalAIError('INVALID_REQUEST', 'Stdin request exceeded limit.'));
        return;
      }
      chunks.push(buf);
    };

    const onError = (err) => {
      fail(new ExternalAIError('INVALID_REQUEST', sanitizeErrorMessage(err.message)));
    };

    const onEnd = () => {
      if (settled) {
        return;
      }
      settled = true;
      cleanup();
      resolve(Buffer.concat(chunks).toString('utf8'));
    };

    const timer = setTimeout(() => {
      fail(new ExternalAIError('TIMEOUT', 'Timed out reading stdin request.'));
    }, timeoutMs);

    if (signal) {
      if (signal.aborted) {
        onAbort();
        return;
      }
      signal.addEventListener('abort', onAbort, { once: true });
    }

    process.stdin.on('data', onData);
    process.stdin.on('error', onError);
    process.stdin.on('end', onEnd);
  });
}

async function runCli() {
  const controller = new AbortController();
  process.on('SIGTERM', () => controller.abort());
  process.on('SIGINT', () => controller.abort());
  process.stdout.on('error', (err) => {
    if (err?.code === 'EPIPE') {
      controller.abort();
    }
  });

  let rawSecret = '';
  try {
    const raw = await readStdinUtf8(512 * 1024, { signal: controller.signal });
    if (!raw.trim()) {
      throw new ExternalAIError('INVALID_REQUEST', 'Empty stdin request.');
    }
    let request;
    try {
      request = JSON.parse(raw);
    } catch {
      throw new ExternalAIError('INVALID_REQUEST', 'Malformed JSON stdin request.');
    }
    rawSecret = typeof request?.apiKey === 'string' ? request.apiKey : '';

    const result = await handleHelperRequest(request, {
      signal: controller.signal,
      onDelta: (text) => {
        writeNdjson({ type: 'delta', text });
      },
    });
    writeNdjson(result);
    process.exitCode = 0;
  } catch (err) {
    const code = err instanceof ExternalAIError ? err.code : 'HELPER_ERROR';
    const message = sanitizeErrorMessage(
      err instanceof ExternalAIError ? err.safeMessage : err?.message ?? String(err),
      rawSecret.trim(),
    );
    writeNdjson({ type: 'error', code, message });
    process.exitCode = 1;
  }
}

const isDirectExecution =
  process.argv[1] &&
  import.meta.url === pathToFileURL(process.argv[1]).href;

if (isDirectExecution) {
  await runCli();
}
