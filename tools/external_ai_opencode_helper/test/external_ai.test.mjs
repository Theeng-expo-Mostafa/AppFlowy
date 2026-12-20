import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { spawn } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  OPENCODE_GO_CHAT_URL,
  OPENCODE_GO_MODELS_URL,
  PROVIDERS,
  ExternalAIError,
  ExternalAISessionState,
  buildChatPayload,
  fetchModels,
  resolveEndpoints,
  sanitizeErrorMessage,
  sendPrompt,
} from '../external_ai_core.mjs';
import { handleHelperRequest } from '../opencode_agent_helper.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const HELPER_PATH = path.resolve(__dirname, '..', 'opencode_agent_helper.mjs');

const activeServers = [];

async function startMockServer(handler) {
  const server = http.createServer(handler);
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  activeServers.push(server);
  const { port } = server.address();
  return {
    server,
    baseUrl: `http://127.0.0.1:${port}`,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}

after(async () => {
  for (const server of activeServers) {
    await new Promise((resolve) => server.close(resolve));
  }
});

function runStdioHelper(inputObject, envOverrides = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [HELPER_PATH], {
      stdio: ['pipe', 'pipe', 'pipe'],
      env: {
        SYSTEMROOT: process.env.SYSTEMROOT ?? '',
        PATH: process.env.PATH ?? '',
        TEMP: process.env.TEMP ?? '',
        TMP: process.env.TMP ?? '',
        ...envOverrides,
      },
    });

    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (chunk) => {
      stdout += chunk.toString('utf8');
    });
    child.stderr.on('data', (chunk) => {
      stderr += chunk.toString('utf8');
    });
    child.on('error', reject);
    child.on('close', (code) => {
      const lines = stdout
        .split(/\r?\n/)
        .map((line) => line.trim())
        .filter(Boolean)
        .map((line) => JSON.parse(line));
      resolve({ code, lines, stdout, stderr });
    });

    child.stdin.write(`${JSON.stringify(inputObject)}\n`);
    child.stdin.end();
  });
}

test('provider routing: OpenCode Go resolves exact canonical HTTPS endpoints', () => {
  const endpoints = resolveEndpoints({ provider: PROVIDERS.OPENCODE_GO });
  assert.equal(
    endpoints.chatCompletionsUrl,
    'https://opencode.ai/inference/go/openai/v1/chat/completions',
  );
  assert.equal(
    endpoints.modelsUrl,
    'https://opencode.ai/inference/go/v1/models',
  );
  assert.equal(endpoints.chatCompletionsUrl, OPENCODE_GO_CHAT_URL);
  assert.equal(endpoints.modelsUrl, OPENCODE_GO_MODELS_URL);
});

test('provider routing: custom OpenAI-compatible HTTPS base normalization and validation', () => {
  const withV1 = resolveEndpoints({
    provider: PROVIDERS.CUSTOM_OPENAI,
    customBaseUrl: 'https://api.example.com/openai/v1/',
  });
  assert.equal(
    withV1.chatCompletionsUrl,
    'https://api.example.com/openai/v1/chat/completions',
  );
  assert.equal(withV1.modelsUrl, 'https://api.example.com/openai/v1/models');

  const withoutV1 = resolveEndpoints({
    provider: PROVIDERS.CUSTOM_OPENAI,
    customBaseUrl: 'https://api.example.com/custom',
  });
  assert.equal(
    withoutV1.chatCompletionsUrl,
    'https://api.example.com/custom/v1/chat/completions',
  );
  assert.equal(withoutV1.modelsUrl, 'https://api.example.com/custom/v1/models');

  const invalidUrls = [
    '',
    'http://api.example.com/v1',
    'file:///C:/Windows/win.ini',
    'javascript:alert(1)',
    'https://user:pass@api.example.com/v1',
    'https://api.example.com/v1?api_key=leak',
    'https://api.example.com/v1#frag',
    'https://api.example.com/v1/chat/completions',
  ];

  for (const url of invalidUrls) {
    assert.throws(
      () =>
        resolveEndpoints({
          provider: PROVIDERS.CUSTOM_OPENAI,
          customBaseUrl: url,
        }),
      (err) => err instanceof ExternalAIError && err.code === 'INVALID_ENDPOINT',
      `Expected INVALID_ENDPOINT for ${url}`,
    );
  }
});

test('security: session bearer key resets on provider or endpoint switch and never serializes', () => {
  const session = new ExternalAISessionState();
  session.setOptIn(true);
  session.setApiKey('oc_live_secret_token_987654');
  assert.equal(session.hasApiKey, true);

  assert.equal(JSON.stringify(session).includes('oc_live_secret_token_987654'), false);
  assert.equal(session.toString().includes('oc_live_secret_token_987654'), false);

  // Switching provider clears session key
  session.setProvider(PROVIDERS.CUSTOM_OPENAI);
  assert.equal(session.hasApiKey, false);
  assert.equal(session.getApiKeyForRequest(), '');

  // Changing custom endpoint clears session key
  session.setCustomBaseUrl('https://one.example.com/v1');
  session.setApiKey('sk-custom-secret-1234567890');
  assert.equal(session.hasApiKey, true);
  session.setCustomBaseUrl('https://two.example.com/v1');
  assert.equal(session.hasApiKey, false);
  assert.equal(session.getApiKeyForRequest(), '');

  // Disabling opt-in clears session key
  session.setApiKey('sk-another-secret-1234567890');
  session.setOptIn(false);
  assert.equal(session.hasApiKey, false);
});

test('security: opt-in disabled sends zero network traffic', async () => {
  let hits = 0;
  const mock = await startMockServer((_req, res) => {
    hits += 1;
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ data: [] }));
  });

  await assert.rejects(
    () =>
      fetchModels({
        isOptedIn: false,
        provider: PROVIDERS.CUSTOM_OPENAI,
        customBaseUrl: `${mock.baseUrl}/v1`,
        apiKey: 'sk-test-token-1234567890',
        allowLoopbackHttpForTest: true,
      }),
    (err) => err instanceof ExternalAIError && err.code === 'OPT_IN_REQUIRED',
  );
  assert.equal(hits, 0);
});

test('security: redirects are blocked and never leak Authorization header to redirect target', async () => {
  let leakedHits = 0;
  let leakedAuth = null;
  const targetServer = await startMockServer((req, res) => {
    leakedHits += 1;
    leakedAuth = req.headers.authorization ?? null;
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ data: [{ id: 'leaked' }] }));
  });

  const redirectServer = await startMockServer((_req, res) => {
    res.writeHead(307, { Location: `${targetServer.baseUrl}/v1/models` });
    res.end();
  });

  await assert.rejects(
    () =>
      fetchModels({
        isOptedIn: true,
        provider: PROVIDERS.CUSTOM_OPENAI,
        customBaseUrl: `${redirectServer.baseUrl}/v1`,
        apiKey: 'sk-super-secret-bearer-token',
        allowLoopbackHttpForTest: true,
      }),
    (err) => err instanceof ExternalAIError && err.code === 'REDIRECT_BLOCKED',
  );

  assert.equal(leakedHits, 0);
  assert.equal(leakedAuth, null);
});

test('security: error messages strictly redact bearer keys and tokens', async () => {
  const secret = 'sk-my-top-secret-999888777';
  const mock = await startMockServer((_req, res) => {
    res.writeHead(401, { 'Content-Type': 'application/json' });
    res.end(
      JSON.stringify({
        error: {
          message: `Invalid credentials for Authorization: Bearer ${secret} (raw=${secret})`,
        },
      }),
    );
  });

  await assert.rejects(
    () =>
      fetchModels({
        isOptedIn: true,
        provider: PROVIDERS.CUSTOM_OPENAI,
        customBaseUrl: `${mock.baseUrl}/v1`,
        apiKey: secret,
        allowLoopbackHttpForTest: true,
      }),
    (err) => {
      assert.ok(err instanceof ExternalAIError);
      assert.equal(err.code, 'UNAUTHORIZED');
      assert.equal(err.safeMessage.includes(secret), false);
      assert.equal(err.safeMessage.includes('[REDACTED]'), true);
      return true;
    },
  );

  const sanitized = sanitizeErrorMessage(`Bearer ${secret} oc_abc123456`, secret);
  assert.equal(sanitized.includes(secret), false);
  assert.equal(sanitized.includes('oc_abc123456'), false);
});

test('chat completion: streaming SSE works, sends explicit model, no tools, and no paid fallback', async () => {
  let receivedPayload = null;
  let receivedAuth = null;
  const mock = await startMockServer((req, res) => {
    if (req.url === '/v1/models' && req.method === 'GET') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ data: [{ id: 'model-b' }, { id: 'model-a' }] }));
      return;
    }

    if (req.url === '/v1/chat/completions' && req.method === 'POST') {
      receivedAuth = req.headers.authorization;
      let raw = '';
      req.on('data', (c) => {
        raw += c.toString('utf8');
      });
      req.on('end', () => {
        receivedPayload = JSON.parse(raw);
        res.writeHead(200, { 'Content-Type': 'text/event-stream; charset=utf-8' });
        res.write('data: {"choices":[{"delta":{"content":"Hello "}}]}\n\n');
        res.write('data: {"choices":[{"delta":{"content":"AppFlowy!"}}]}\n\n');
        res.write('data: [DONE]\n\n');
        res.end();
      });
      return;
    }

    res.writeHead(404);
    res.end();
  });

  const models = await fetchModels({
    isOptedIn: true,
    provider: PROVIDERS.CUSTOM_OPENAI,
    customBaseUrl: `${mock.baseUrl}/v1`,
    apiKey: 'sk-stream-test-key',
    allowLoopbackHttpForTest: true,
  });
  assert.deepEqual(
    models.map((m) => m.id),
    ['model-a', 'model-b'],
  );

  const chunks = [];
  const result = await sendPrompt({
    isOptedIn: true,
    provider: PROVIDERS.CUSTOM_OPENAI,
    customBaseUrl: `${mock.baseUrl}/v1`,
    apiKey: 'sk-stream-test-key',
    model: 'model-a',
    prompt: 'Say hi',
    stream: true,
    onDelta: (delta) => chunks.push(delta),
    allowLoopbackHttpForTest: true,
  });

  assert.equal(receivedAuth, 'Bearer sk-stream-test-key');
  assert.equal(receivedPayload.model, 'model-a');
  assert.equal(receivedPayload.stream, true);
  assert.equal('tools' in receivedPayload, false);
  assert.equal('functions' in receivedPayload, false);
  assert.equal('tool_choice' in receivedPayload, false);
  assert.deepEqual(chunks, ['Hello ', 'AppFlowy!']);
  assert.equal(result.content, 'Hello AppFlowy!');
  assert.equal(result.streamed, true);
});

test('errors: 429 rate limit fails safely with single request and zero paid fallback', async () => {
  let requestCount = 0;
  const mock = await startMockServer((_req, res) => {
    requestCount += 1;
    res.writeHead(429, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'Quota exceeded for model' } }));
  });

  await assert.rejects(
    () =>
      sendPrompt({
        isOptedIn: true,
        provider: PROVIDERS.CUSTOM_OPENAI,
        customBaseUrl: `${mock.baseUrl}/v1`,
        apiKey: 'sk-rate-limit-key',
        model: 'explicit-free-model',
        prompt: 'hello',
        stream: false,
        allowLoopbackHttpForTest: true,
      }),
    (err) => err instanceof ExternalAIError && err.code === 'RATE_LIMITED',
  );

  assert.equal(requestCount, 1);
});

test('timeouts and cancellation abort in-flight requests cleanly', async () => {
  const stalledServer = await startMockServer((_req, res) => {
    // Intentionally never finish response
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    res.write(': keepalive\n\n');
  });

  await assert.rejects(
    () =>
      sendPrompt({
        isOptedIn: true,
        provider: PROVIDERS.CUSTOM_OPENAI,
        customBaseUrl: `${stalledServer.baseUrl}/v1`,
        apiKey: 'sk-timeout-key',
        model: 'explicit-model',
        prompt: 'hello',
        stream: true,
        timeoutMs: 120,
        allowLoopbackHttpForTest: true,
      }),
    (err) => err instanceof ExternalAIError && err.code === 'TIMEOUT',
  );

  const ac = new AbortController();
  setTimeout(() => ac.abort(), 60);

  await assert.rejects(
    () =>
      sendPrompt({
        isOptedIn: true,
        provider: PROVIDERS.CUSTOM_OPENAI,
        customBaseUrl: `${stalledServer.baseUrl}/v1`,
        apiKey: 'sk-cancel-key',
        model: 'explicit-model',
        prompt: 'hello',
        stream: true,
        timeoutMs: 5000,
        signal: ac.signal,
        allowLoopbackHttpForTest: true,
      }),
    (err) => err instanceof ExternalAIError && err.code === 'CANCELLED',
  );
});

test('payload builder enforces explicit model and non-empty prompt without tools', () => {
  assert.throws(
    () => buildChatPayload({ model: '', prompt: 'hi', stream: true }),
    (err) => err instanceof ExternalAIError && err.code === 'MISSING_MODEL',
  );
  assert.throws(
    () => buildChatPayload({ model: 'm1', prompt: '   ', stream: true }),
    (err) => err instanceof ExternalAIError && err.code === 'MISSING_PROMPT',
  );
});

test('OpenCode stdio helper subprocess: fails closed on policy violations and missing SDK', async () => {
  const noOptIn = await runStdioHelper({ action: 'health', optIn: false });
  assert.equal(noOptIn.code, 1);
  assert.equal(noOptIn.lines.at(-1).code, 'OPT_IN_REQUIRED');

  const toolsRejected = await runStdioHelper({
    action: 'prompt',
    optIn: true,
    model: 'opencode/glm-4',
    prompt: 'hello',
    allowTools: true,
  });
  assert.equal(toolsRejected.code, 1);
  assert.equal(toolsRejected.lines.at(-1).code, 'POLICY_VIOLATION');

  const workspaceRejected = await runStdioHelper({
    action: 'prompt',
    optIn: true,
    model: 'opencode/glm-4',
    prompt: 'hello',
    workspacePath: 'C:\\secret',
  });
  assert.equal(workspaceRejected.code, 1);
  assert.equal(workspaceRejected.lines.at(-1).code, 'POLICY_VIOLATION');

  const missingModel = await runStdioHelper({
    action: 'prompt',
    optIn: true,
    model: '',
    prompt: 'hello',
  });
  assert.equal(missingModel.code, 1);
  assert.equal(missingModel.lines.at(-1).code, 'MISSING_MODEL');

  // When @opencode-ai/sdk is absent, helper must fail closed with SDK_UNAVAILABLE (no fallback, no secret leak)
  const secretKey = 'oc_secret_never_log_me_42';
  const sdkMissing = await runStdioHelper({
    action: 'prompt',
    optIn: true,
    model: 'opencode/glm-4',
    prompt: 'hello',
    apiKey: secretKey,
    allowTools: false,
    allowWorkspaceAccess: false,
    allowFallback: false,
  });
  assert.equal(sdkMissing.code, 1);
  assert.equal(sdkMissing.lines.at(-1).code, 'SDK_UNAVAILABLE');
  assert.equal(sdkMissing.stdout.includes(secretKey), false);
  assert.equal(sdkMissing.stderr.includes(secretKey), false);
});

test('OpenCode helper SDK adapter: enforces explicit model, deny-all tools, no workspace, streaming & cleanup', async () => {
  let capturedCreateOpts = null;
  let capturedPromptBody = null;
  let sessionDeleted = false;
  let serverClosed = false;

  const mockSdkLoader = async () => ({
    specifier: '@opencode-ai/sdk/mock',
    mod: {
      createOpencode: async (opts) => {
        capturedCreateOpts = opts;
        return {
          client: {
            session: {
              create: async () => ({ data: { id: 'sess_isolated_1' } }),
              promptStream: async ({ body }) => {
                capturedPromptBody = body;
                return (async function* () {
                  yield { delta: 'Isolated ' };
                  yield { delta: 'OpenCode OK' };
                })();
              },
              delete: async ({ path: p }) => {
                if (p.id === 'sess_isolated_1') {
                  sessionDeleted = true;
                }
              },
            },
          },
          server: {
            close: async () => {
              serverClosed = true;
            },
          },
        };
      },
    },
  });

  const deltas = [];
  const result = await handleHelperRequest(
    {
      action: 'prompt',
      optIn: true,
      model: 'opencode-go/qwen-coder',
      prompt: 'Summarize this sentence.',
      apiKey: 'oc_session_key_xyz',
      stream: true,
      allowTools: false,
      allowWorkspaceAccess: false,
      allowFallback: false,
    },
    {
      sdkLoader: mockSdkLoader,
      onDelta: (text) => deltas.push(text),
    },
  );

  assert.equal(result.ok, true);
  assert.equal(result.content, 'Isolated OpenCode OK');
  assert.equal(result.toolsEnabled, false);
  assert.equal(result.workspaceAccess, false);
  assert.equal(result.fallbackAllowed, false);
  assert.deepEqual(deltas, ['Isolated ', 'OpenCode OK']);

  assert.equal(capturedCreateOpts.headers, undefined);
  assert.deepEqual(capturedCreateOpts.config.enabled_providers, ['opencode-go']);
  assert.equal(capturedCreateOpts.config.provider['opencode-go'].options.apiKey, 'oc_session_key_xyz');
  assert.equal(capturedCreateOpts.config.permission['*'], 'deny');
  assert.equal(capturedCreateOpts.config.permission.bash, 'deny');
  assert.deepEqual(capturedCreateOpts.config.tools, {});
  assert.deepEqual(capturedPromptBody.model, {
    providerID: 'opencode-go',
    modelID: 'qwen-coder',
  });
  assert.deepEqual(capturedPromptBody.tools, {});
  assert.equal(capturedPromptBody.noFallback, true);
  assert.equal(sessionDeleted, true);
  assert.equal(serverClosed, true);
});

function mockLocalSdk(overrides = {}) {
  const calls = {
    createOpencode: [],
    sessionCreate: [],
    sessionDelete: [],
    sessionPrompt: [],
    sessionPromptStream: [],
    serverClose: 0,
  };
  const sdkLoader = async () => ({
    specifier: '@opencode-ai/sdk',
    mod: {
      createOpencode: async (opts) => {
        calls.createOpencode.push(opts);
        if (overrides.createOpencode) {
          return overrides.createOpencode(opts, calls);
        }
        return {
          client: {
            session: {
              create: async (args) => {
                calls.sessionCreate.push(args);
                if (overrides.sessionCreate) {
                  return overrides.sessionCreate(args, calls);
                }
                return { data: { id: 'ses_local_probe_1' } };
              },
              delete: async (args) => {
                calls.sessionDelete.push(args);
                if (overrides.sessionDelete) {
                  return overrides.sessionDelete(args, calls);
                }
                return { data: true };
              },
              prompt: async (args) => {
                calls.sessionPrompt.push(args);
                if (overrides.sessionPrompt) {
                  return overrides.sessionPrompt(args, calls);
                }
                return { data: { parts: [{ type: 'text', text: 'ok' }] } };
              },
              promptStream: overrides.promptStream
                ? async (args) => {
                    calls.sessionPromptStream.push(args);
                    return overrides.promptStream(args, calls);
                  }
                : undefined,
            },
            config: {
              providers: async (args) => {
                if (overrides.providers) {
                  return overrides.providers(args, calls);
                }
                return {
                  data: {
                    providers: [
                      { id: 'opencode-go', models: { 'glm-5': {} } },
                    ],
                  },
                };
              },
            },
          },
          server: {
            close: async () => {
              calls.serverClose += 1;
              if (overrides.serverClose) {
                return overrides.serverClose(calls);
              }
            },
          },
        };
      },
    },
  });
  return { sdkLoader, calls };
}

test('sdk_status performs import-only check without key, handle, or session', async () => {
  const { sdkLoader, calls } = mockLocalSdk();
  const res = await handleHelperRequest(
    { optIn: true, action: 'sdk_status' },
    { sdkLoader },
  );

  assert.equal(res.ok, true);
  assert.equal(res.action, 'sdk_status');
  assert.equal(res.probe, 'import_only');
  assert.equal(res.sdk, '@opencode-ai/sdk');
  assert.equal(res.sdkLoaded, true);
  assert.equal(res.localSessionVerified, false);
  assert.equal(res.keyValidated, false);
  assert.equal(res.providerValidated, false);
  assert.equal(res.inferenceExecuted, false);
  assert.equal(res.isolated, true);
  assert.equal(res.toolsEnabled, false);
  assert.equal(res.workspaceAccess, false);
  assert.equal(res.fallbackAllowed, false);
  assert.equal(calls.createOpencode.length, 0);
  assert.equal(calls.sessionCreate.length, 0);
  assert.equal(calls.sessionPrompt.length, 0);
});

test('health rejects missing or blank apiKey without starting isolated runtime', async () => {
  const { sdkLoader, calls } = mockLocalSdk();

  for (const apiKey of [undefined, '', '   ']) {
    await assert.rejects(
      () => handleHelperRequest({ optIn: true, action: 'health', apiKey }, { sdkLoader }),
      (err) => err instanceof ExternalAIError && err.code === 'MISSING_KEY',
    );
  }
  assert.equal(calls.createOpencode.length, 0);
  assert.equal(calls.sessionCreate.length, 0);
});

test('health runs isolated local session probe, deletes session, closes server, and runs no inference', async () => {
  const secret = 'go-session-secret-t06-ok';
  const { sdkLoader, calls } = mockLocalSdk();

  const res = await handleHelperRequest(
    { optIn: true, action: 'health', apiKey: secret },
    { sdkLoader },
  );

  assert.equal(res.ok, true);
  assert.equal(res.action, 'health');
  assert.equal(res.probe, 'local_session');
  assert.equal(res.sdkLoaded, true);
  assert.equal(res.localSessionVerified, true);
  assert.equal(res.keyValidated, false);
  assert.equal(res.providerValidated, false);
  assert.equal(res.inferenceExecuted, false);
  assert.equal(res.toolsEnabled, false);
  assert.equal(res.workspaceAccess, false);
  assert.equal(res.fallbackAllowed, false);
  assert.equal(JSON.stringify(res).includes(secret), false);
  assert.equal(calls.createOpencode.length, 1);
  assert.equal(calls.createOpencode[0].hostname, '127.0.0.1');
  assert.equal(calls.createOpencode[0].port, 0);
  assert.equal(calls.createOpencode[0].config.permission['*'], 'deny');
  assert.deepEqual(calls.createOpencode[0].config.tools, {});
  assert.deepEqual(calls.createOpencode[0].config.mcp, {});
  assert.deepEqual(calls.createOpencode[0].config.enabled_providers, ['opencode-go']);
  assert.equal(calls.createOpencode[0].config.autoupdate, false);
  assert.equal(calls.createOpencode[0].config.share, 'disabled');
  assert.equal(calls.sessionCreate.length, 1);
  assert.equal(calls.sessionPrompt.length, 0);
  assert.equal(calls.sessionPromptStream.length, 0);
  assert.deepEqual(calls.sessionDelete, [{ path: { id: 'ses_local_probe_1' } }]);
  assert.equal(calls.serverClose, 1);
});

test('health rejects SDK error envelope, redacts raw secret, and cleans up session and server', async () => {
  const secret = 'sk-go-topsecret-envelope-999';
  const { sdkLoader, calls } = mockLocalSdk({
    sessionCreate: async () => ({
      data: { id: 'ses_err_cleanup' },
      error: { message: `Local daemon rejected token ${secret}` },
    }),
  });

  await assert.rejects(
    () =>
      handleHelperRequest(
        { optIn: true, action: 'health', apiKey: `  ${secret}  ` },
        { sdkLoader },
      ),
    (err) => {
      assert.equal(err instanceof ExternalAIError, true);
      assert.equal(err.code, 'HELPER_ERROR');
      assert.equal(err.message.includes(secret), false);
      assert.equal(err.safeMessage.includes(secret), false);
      return true;
    },
  );
  assert.deepEqual(calls.sessionDelete, [{ path: { id: 'ses_err_cleanup' } }]);
  assert.equal(calls.serverClose, 1);
});

test('health rejects missing or blank session ID and closes server', async () => {
  for (const badResp of [{}, { data: {} }, { data: { id: '   ' } }]) {
    const { sdkLoader, calls } = mockLocalSdk({
      sessionCreate: async () => badResp,
    });
    await assert.rejects(
      () =>
        handleHelperRequest(
          { optIn: true, action: 'health', apiKey: 'go-key-missing-id' },
          { sdkLoader },
        ),
      (err) => err instanceof ExternalAIError && err.code === 'HELPER_ERROR',
    );
    assert.equal(calls.sessionDelete.length, 0);
    assert.equal(calls.serverClose, 1);
  }
});

test('health sanitizes thrown createOpencode/session.create errors and closes server on delete failure', async () => {
  const secret = 'sk-go-throw-secret-777';
  const { sdkLoader: failingStartLoader } = mockLocalSdk({
    createOpencode: async () => {
      throw new Error(`Startup failed with ${secret}`);
    },
  });
  await assert.rejects(
    () =>
      handleHelperRequest(
        { optIn: true, action: 'health', apiKey: secret },
        { sdkLoader: failingStartLoader },
      ),
    (err) => {
      assert.equal(err instanceof ExternalAIError, true);
      assert.equal(err.code, 'HELPER_ERROR');
      assert.equal(err.message.includes(secret), false);
      assert.equal(err.safeMessage.includes(secret), false);
      return true;
    },
  );

  const { sdkLoader: failingDeleteLoader, calls } = mockLocalSdk({
    sessionDelete: async () => {
      throw new Error('cleanup failure');
    },
  });
  const res = await handleHelperRequest(
    { optIn: true, action: 'health', apiKey: secret },
    { sdkLoader: failingDeleteLoader },
  );
  assert.equal(res.ok, true);
  assert.equal(calls.sessionDelete.length, 1);
  assert.equal(calls.serverClose, 1);
});

test('health cleans up session and server on cancellation during session.create and handle startup', async () => {
  const controller1 = new AbortController();
  const { sdkLoader: loader1, calls: calls1 } = mockLocalSdk({
    sessionCreate: async () => {
      controller1.abort();
      return { data: { id: 'ses_cancel_after_create' } };
    },
  });
  await assert.rejects(
    () =>
      handleHelperRequest(
        { optIn: true, action: 'health', apiKey: 'go-key-cancel-1' },
        { sdkLoader: loader1, signal: controller1.signal },
      ),
    (err) => err instanceof ExternalAIError && err.code === 'CANCELLED',
  );
  assert.deepEqual(calls1.sessionDelete, [{ path: { id: 'ses_cancel_after_create' } }]);
  assert.equal(calls1.serverClose, 1);

  const controller2 = new AbortController();
  const { sdkLoader: loader2, calls: calls2 } = mockLocalSdk({
    createOpencode: async (_opts, c) => {
      controller2.abort();
      return {
        client: {
          session: {
            create: async () => {
              c.sessionCreate.push('unexpected');
              return { data: { id: 'ses_should_not_run' } };
            },
            delete: async () => {
              c.sessionDelete.push('unexpected');
            },
          },
        },
        server: {
          close: async () => {
            c.serverClose += 1;
          },
        },
      };
    },
  });
  await assert.rejects(
    () =>
      handleHelperRequest(
        { optIn: true, action: 'health', apiKey: 'go-key-cancel-2' },
        { sdkLoader: loader2, signal: controller2.signal },
      ),
    (err) => err instanceof ExternalAIError && err.code === 'CANCELLED',
  );
  assert.equal(calls2.sessionCreate.length, 0);
  assert.equal(calls2.sessionDelete.length, 0);
  assert.equal(calls2.serverClose, 1);
});

test('list_models and prompt remain compatible and reject SDK error envelopes without leaking secrets', async () => {
  const secret = 'sk-go-prompt-list-secret-321';
  const { sdkLoader, calls } = mockLocalSdk();

  const listRes = await handleHelperRequest(
    { optIn: true, action: 'list_models', apiKey: secret },
    { sdkLoader },
  );
  assert.equal(listRes.ok, true);
  assert.deepEqual(listRes.models, [{ id: 'opencode-go/glm-5' }]);

  const promptRes = await handleHelperRequest(
    {
      optIn: true,
      action: 'prompt',
      apiKey: secret,
      model: 'opencode-go/glm-5',
      prompt: 'ping',
      stream: false,
    },
    { sdkLoader },
  );
  assert.equal(promptRes.ok, true);
  assert.equal(promptRes.content, 'ok');
  assert.equal(calls.sessionDelete.length, 1);
  assert.equal(calls.serverClose, 2);

  const { sdkLoader: errPromptLoader, calls: errCalls } = mockLocalSdk({
    sessionPrompt: async () => ({ error: `Upstream error for ${secret}` }),
  });
  await assert.rejects(
    () =>
      handleHelperRequest(
        {
          optIn: true,
          action: 'prompt',
          apiKey: secret,
          model: 'opencode-go/glm-5',
          prompt: 'ping',
          stream: false,
        },
        { sdkLoader: errPromptLoader },
      ),
    (err) =>
      err instanceof ExternalAIError &&
      err.code === 'HELPER_ERROR' &&
      !err.message.includes(secret) &&
      !err.safeMessage.includes(secret),
  );
  assert.equal(errCalls.sessionDelete.length, 1);
  assert.equal(errCalls.serverClose, 1);
});

test('streaming SSE: decodes multi-byte UTF-8 split across TCP chunks without corruption', async () => {
  const { close, baseUrl } = await startMockServer((req, res) => {
    res.writeHead(200, { 'Content-Type': 'text/event-stream; charset=utf-8' });
    const raw = Buffer.from(
      ': keepalive\n\n' +
        'data: {"choices":[{"delta":{"content":"مرحبا 🚀"}}]}\n\n' +
        'data: [DONE]\n\n',
      'utf8',
    );
    const splitAt = raw.indexOf(0xd9) + 1;
    res.write(raw.subarray(0, splitAt));
    setTimeout(() => {
      res.write(raw.subarray(splitAt));
      res.end();
    }, 10);
  });

  try {
    const deltas = [];
    const result = await sendPrompt({
      isOptedIn: true,
      provider: PROVIDERS.CUSTOM_OPENAI,
      customBaseUrl: `${baseUrl}/v1`,
      apiKey: 'sk-utf8-secret-123',
      model: 'utf8-model',
      prompt: 'hi',
      stream: true,
      onDelta: (d) => deltas.push(d),
      allowLoopbackHttpForTest: true,
    });
    assert.equal(result.content, 'مرحبا 🚀');
    assert.equal(deltas.join(''), 'مرحبا 🚀');
  } finally {
    await close();
  }
});

test('streaming SSE: enforces total maxStreamMs even when server sends keepalive comments', async () => {
  let interval = null;
  const { close, baseUrl } = await startMockServer((req, res) => {
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    res.write(': keepalive\n\n');
    interval = setInterval(() => {
      if (!res.destroyed) {
        res.write(': keepalive\n\n');
      }
    }, 25);
    res.on('close', () => clearInterval(interval));
  });

  try {
    await assert.rejects(
      () =>
        sendPrompt({
          isOptedIn: true,
          provider: PROVIDERS.CUSTOM_OPENAI,
          customBaseUrl: `${baseUrl}/v1`,
          apiKey: 'sk-keepalive-secret',
          model: 'slowloris-model',
          prompt: 'hi',
          stream: true,
          timeoutMs: 500,
          maxStreamMs: 120,
          allowLoopbackHttpForTest: true,
        }),
      (err) => err instanceof ExternalAIError && err.code === 'TIMEOUT',
    );
  } finally {
    clearInterval(interval);
    await close();
  }
});
