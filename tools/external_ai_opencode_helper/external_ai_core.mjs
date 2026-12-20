import http from 'node:http';
import https from 'node:https';
import { performance } from 'node:perf_hooks';
import { StringDecoder } from 'node:string_decoder';

export const OPENCODE_GO_CHAT_URL =
  'https://opencode.ai/inference/go/openai/v1/chat/completions';
export const OPENCODE_GO_MODELS_URL =
  'https://opencode.ai/inference/go/v1/models';

export const PROVIDERS = Object.freeze({
  OPENCODE_GO: 'opencode_go',
  CUSTOM_OPENAI: 'custom_openai_compatible',
  OPENCODE_AGENT_SDK: 'opencode_agent_sdk',
});

const MAX_RESPONSE_BYTES = 2 * 1024 * 1024; // 2 MiB safety cap
const DEFAULT_MAX_STREAM_MS = 5 * 60 * 1000; // 5 min total stream cap

export class ExternalAIError extends Error {
  constructor(code, safeMessage, statusCode = null) {
    super(safeMessage);
    this.name = 'ExternalAIError';
    this.code = code;
    this.safeMessage = safeMessage;
    this.statusCode = statusCode;
  }
}

export function sanitizeErrorMessage(rawMessage, secretToRedact = '', maxLength = 240) {
  let text = String(rawMessage ?? '');
  const trimmedSecret = String(secretToRedact ?? '').trim();
  if (trimmedSecret.length > 0) {
    text = text.split(trimmedSecret).join('[REDACTED]');
  }
  text = text.replace(/Bearer\s+[A-Za-z0-9._\-+/=]+/gi, 'Bearer [REDACTED]');
  text = text.replace(/authorization\s*[:=]\s*[^\s,;]+/gi, 'authorization: [REDACTED]');
  text = text.replace(/\b(sk|oc|pk|api|tok)_[A-Za-z0-9_\-]{6,}\b/gi, '[REDACTED]');
  text = text.replace(/\bsk-[A-Za-z0-9_\-]{8,}\b/g, '[REDACTED]');
  text = text.replace(/[\r\n\t]+/g, ' ').trim();
  if (!text) {
    return 'Request failed with an unexpected error.';
  }
  if (text.length > maxLength) {
    return `${text.slice(0, maxLength - 3)}...`;
  }
  return text;
}

export function resolveEndpoints({
  provider,
  customBaseUrl = '',
  allowLoopbackHttpForTest = false,
}) {
  if (provider === PROVIDERS.OPENCODE_GO) {
    return {
      chatCompletionsUrl: OPENCODE_GO_CHAT_URL,
      modelsUrl: OPENCODE_GO_MODELS_URL,
    };
  }

  if (provider === PROVIDERS.CUSTOM_OPENAI) {
    const trimmed = String(customBaseUrl ?? '').trim();
    if (!trimmed) {
      throw new ExternalAIError(
        'INVALID_ENDPOINT',
        'Enter an HTTPS base URL for the custom OpenAI-compatible provider.',
      );
    }

    let parsed;
    try {
      parsed = new URL(trimmed);
    } catch {
      throw new ExternalAIError(
        'INVALID_ENDPOINT',
        'Custom endpoint must be a valid absolute HTTPS URL.',
      );
    }

    if (!parsed.hostname) {
      throw new ExternalAIError(
        'INVALID_ENDPOINT',
        'Custom endpoint must include a valid hostname.',
      );
    }

    const scheme = parsed.protocol.toLowerCase();
    const isLoopback =
      parsed.hostname === '127.0.0.1' || parsed.hostname === 'localhost';
    const allowedScheme =
      scheme === 'https:' ||
      (allowLoopbackHttpForTest && scheme === 'http:' && isLoopback);
    if (!allowedScheme) {
      throw new ExternalAIError(
        'INVALID_ENDPOINT',
        'Only HTTPS endpoints are permitted to protect credentials in transit.',
      );
    }

    if (parsed.username || parsed.password) {
      throw new ExternalAIError(
        'INVALID_ENDPOINT',
        'Embedded credentials in the endpoint URL are not permitted.',
      );
    }

    if (parsed.search || parsed.hash) {
      throw new ExternalAIError(
        'INVALID_ENDPOINT',
        'Endpoint base URL must not contain query parameters or fragments.',
      );
    }

    const normalizedPath = parsed.pathname.replace(/\/+$/, '');
    if (
      normalizedPath.endsWith('/chat/completions') ||
      normalizedPath.endsWith('/models')
    ) {
      throw new ExternalAIError(
        'INVALID_ENDPOINT',
        'Provide the API base URL (for example https://example.com/v1), not a full endpoint path.',
      );
    }

    const apiBasePath = normalizedPath.endsWith('/v1')
      ? normalizedPath
      : `${normalizedPath}/v1`;

    const origin = parsed.origin;
    return {
      chatCompletionsUrl: `${origin}${apiBasePath}/chat/completions`,
      modelsUrl: `${origin}${apiBasePath}/models`,
    };
  }

  throw new ExternalAIError(
    'INVALID_ENDPOINT',
    'OpenCode Agent SDK uses an isolated local stdio helper rather than HTTP endpoints.',
  );
}

export function buildChatPayload({ model, prompt, stream = true }) {
  const trimmedModel = String(model ?? '').trim();
  if (!trimmedModel) {
    throw new ExternalAIError(
      'MISSING_MODEL',
      'Select or enter an explicit model ID before sending a prompt.',
    );
  }
  const trimmedPrompt = String(prompt ?? '').trim();
  if (!trimmedPrompt) {
    throw new ExternalAIError(
      'MISSING_PROMPT',
      'Enter a prompt before sending.',
    );
  }

  // Strictly no tools, no functions, and no paid/model fallback fields.
  return {
    model: trimmedModel,
    messages: [{ role: 'user', content: trimmedPrompt }],
    stream: Boolean(stream),
  };
}

export class ExternalAISessionState {
  #apiKey = '';

  constructor() {
    this.isOptedIn = false;
    this.provider = PROVIDERS.OPENCODE_GO;
    this.customBaseUrl = '';
    this.selectedModel = '';
    this.availableModels = [];
    this.credentialResetCount = 0;
  }

  get hasApiKey() {
    return this.#apiKey.trim().length > 0;
  }

  setOptIn(enabled) {
    this.isOptedIn = Boolean(enabled);
    if (!this.isOptedIn) {
      this.#clearApiKey();
    }
  }

  setApiKey(value) {
    this.#apiKey = String(value ?? '');
  }

  getApiKeyForRequest() {
    return this.#apiKey;
  }

  setProvider(nextProvider) {
    if (this.provider === nextProvider) {
      return;
    }
    this.provider = nextProvider;
    this.#clearApiKey();
    this.availableModels = [];
  }

  setCustomBaseUrl(nextBaseUrl) {
    const next = String(nextBaseUrl ?? '');
    if (this.customBaseUrl === next) {
      return;
    }
    this.customBaseUrl = next;
    this.#clearApiKey();
    this.availableModels = [];
  }

  clearApiKey() {
    this.#clearApiKey();
  }

  dispose() {
    this.#clearApiKey();
    this.availableModels = [];
  }

  toJSON() {
    return {
      isOptedIn: this.isOptedIn,
      provider: this.provider,
      customBaseUrl: this.customBaseUrl,
      selectedModel: this.selectedModel,
      hasApiKey: this.hasApiKey,
    };
  }

  toString() {
    return `ExternalAISessionState(optedIn=${this.isOptedIn}, provider=${this.provider}, hasApiKey=${this.hasApiKey})`;
  }

  #clearApiKey() {
    this.#apiKey = '';
    this.credentialResetCount += 1;
  }
}

function requireOptIn(isOptedIn) {
  if (!isOptedIn) {
    throw new ExternalAIError(
      'OPT_IN_REQUIRED',
      'Enable External AI opt-in before sending requests.',
    );
  }
}

function requireApiKey(apiKey) {
  const trimmed = String(apiKey ?? '').trim();
  if (!trimmed) {
    throw new ExternalAIError(
      'MISSING_API_KEY',
      'Enter a session bearer key before connecting.',
    );
  }
  if (/[\r\n]/.test(trimmed)) {
    throw new ExternalAIError(
      'MISSING_API_KEY',
      'Bearer key contains invalid control characters.',
    );
  }
  return trimmed;
}

function extractSafeApiError(bodyText, secretToRedact) {
  const trimmed = String(bodyText ?? '').trim();
  if (!trimmed) {
    return null;
  }
  try {
    const parsed = JSON.parse(trimmed);
    if (parsed && typeof parsed === 'object') {
      if (parsed.error && typeof parsed.error === 'object' && typeof parsed.error.message === 'string') {
        return sanitizeErrorMessage(parsed.error.message, secretToRedact);
      }
      if (typeof parsed.error === 'string') {
        return sanitizeErrorMessage(parsed.error, secretToRedact);
      }
      if (typeof parsed.message === 'string') {
        return sanitizeErrorMessage(parsed.message, secretToRedact);
      }
    }
  } catch {
    // Do not expose raw HTML or unparsed upstream bodies.
  }
  return null;
}

function mapHttpError(statusCode, bodyText, secretToRedact) {
  const detail = extractSafeApiError(bodyText, secretToRedact);
  if (statusCode === 401) {
    return new ExternalAIError(
      'UNAUTHORIZED',
      detail ?? 'Authentication failed (HTTP 401). Check your session bearer key.',
      statusCode,
    );
  }
  if (statusCode === 403) {
    return new ExternalAIError(
      'FORBIDDEN',
      detail ?? 'Access denied by provider (HTTP 403).',
      statusCode,
    );
  }
  if (statusCode === 404) {
    return new ExternalAIError(
      'NOT_FOUND',
      detail ?? 'Endpoint or model not found (HTTP 404). No fallback was attempted.',
      statusCode,
    );
  }
  if (statusCode === 429) {
    return new ExternalAIError(
      'RATE_LIMITED',
      detail ?? 'Rate limit exceeded (HTTP 429). No paid fallback was attempted.',
      statusCode,
    );
  }
  return new ExternalAIError(
    'HTTP_ERROR',
    detail ?? `Provider returned HTTP ${statusCode}.`,
    statusCode,
  );
}

export function requestNoRedirects({
  url,
  method = 'GET',
  headers = {},
  body = null,
  timeoutMs = 30000,
  signal = null,
  secretToRedact = '',
}) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(new ExternalAIError('CANCELLED', 'Request cancelled by user.'));
      return;
    }

    const parsed = new URL(url);
    const transport = parsed.protocol === 'https:' ? https : http;
    let settled = false;

    const finishError = (err) => {
      if (settled) {
        return;
      }
      settled = true;
      clearTimeout(timer);
      if (signal) {
        signal.removeEventListener('abort', onAbort);
      }
      reject(err);
    };

    const req = transport.request(
      parsed,
      {
        method,
        headers,
      },
      (res) => {
        const statusCode = res.statusCode ?? 0;
        if (statusCode >= 300 && statusCode < 400) {
          res.destroy();
          finishError(
            new ExternalAIError(
              'REDIRECT_BLOCKED',
              'HTTP redirect blocked to prevent bearer key leakage.',
              statusCode,
            ),
          );
          return;
        }
        if (settled) {
          res.destroy();
          return;
        }
        settled = true;
        clearTimeout(timer);
        if (signal) {
          signal.removeEventListener('abort', onAbort);
        }
        resolve({ statusCode, headers: res.headers, stream: res, req });
      },
    );

    const onAbort = () => {
      req.destroy();
      finishError(new ExternalAIError('CANCELLED', 'Request cancelled by user.'));
    };

    const timer = setTimeout(() => {
      req.destroy();
      finishError(new ExternalAIError('TIMEOUT', 'The external AI request timed out.'));
    }, timeoutMs);

    if (signal) {
      signal.addEventListener('abort', onAbort, { once: true });
    }

    req.on('error', (err) => {
      if (signal?.aborted) {
        finishError(new ExternalAIError('CANCELLED', 'Request cancelled by user.'));
        return;
      }
      finishError(
        new ExternalAIError(
          'NETWORK_ERROR',
          sanitizeErrorMessage(`Network error: ${err.message}`, secretToRedact),
        ),
      );
    });

    try {
      if (body !== null) {
        req.write(body);
      }
      req.end();
    } catch (err) {
      req.destroy();
      finishError(
        new ExternalAIError(
          'NETWORK_ERROR',
          sanitizeErrorMessage(`Network error: ${err?.message ?? String(err)}`, secretToRedact),
        ),
      );
    }
  });
}

function remainingBudgetMs(startedAtMs, totalTimeoutMs) {
  const remaining = Math.ceil(totalTimeoutMs - (performance.now() - startedAtMs));
  if (remaining <= 0) {
    throw new ExternalAIError('TIMEOUT', 'The external AI request timed out.');
  }
  return remaining;
}

function readStreamBounded(stream, { timeoutMs, signal, secretToRedact }) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let totalBytes = 0;
    let done = false;

    const fail = (err) => {
      if (done) {
        return;
      }
      done = true;
      clearTimeout(timer);
      if (signal) {
        signal.removeEventListener('abort', onAbort);
      }
      stream.destroy();
      reject(err);
    };

    const onAbort = () => {
      fail(new ExternalAIError('CANCELLED', 'Request cancelled by user.'));
    };

    const timer = setTimeout(() => {
      fail(new ExternalAIError('TIMEOUT', 'Timed out reading external AI response.'));
    }, timeoutMs);

    if (signal) {
      if (signal.aborted) {
        onAbort();
        return;
      }
      signal.addEventListener('abort', onAbort, { once: true });
    }

    stream.on('data', (chunk) => {
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      totalBytes += buf.length;
      if (totalBytes > MAX_RESPONSE_BYTES) {
        fail(
          new ExternalAIError(
            'INVALID_RESPONSE',
            'External AI response exceeded safe size limit.',
          ),
        );
        return;
      }
      chunks.push(buf);
    });

    stream.on('error', (err) => {
      fail(
        new ExternalAIError(
          'NETWORK_ERROR',
          sanitizeErrorMessage(err.message, secretToRedact),
        ),
      );
    });

    stream.on('end', () => {
      if (done) {
        return;
      }
      done = true;
      clearTimeout(timer);
      if (signal) {
        signal.removeEventListener('abort', onAbort);
      }
      resolve(Buffer.concat(chunks).toString('utf8'));
    });
  });
}

function consumeSseStream(
  stream,
  {
    timeoutMs,
    maxStreamMs = DEFAULT_MAX_STREAM_MS,
    signal,
    secretToRedact,
    onDelta,
  },
) {
  return new Promise((resolve, reject) => {
    const decoder = new StringDecoder('utf8');
    let buffer = '';
    let content = '';
    let totalRawBytes = 0;
    let done = false;
    let timer = null;
    let totalTimer = null;

    const cleanup = () => {
      clearTimeout(timer);
      clearTimeout(totalTimer);
      if (signal) {
        signal.removeEventListener('abort', onAbort);
      }
    };

    const fail = (err) => {
      if (done) {
        return;
      }
      done = true;
      cleanup();
      stream.destroy();
      reject(err);
    };

    const finish = () => {
      if (done) {
        return;
      }
      done = true;
      cleanup();
      resolve(content);
    };

    const resetTimer = () => {
      clearTimeout(timer);
      timer = setTimeout(() => {
        fail(new ExternalAIError('TIMEOUT', 'Streaming response timed out.'));
      }, timeoutMs);
    };

    const onAbort = () => {
      fail(new ExternalAIError('CANCELLED', 'Request cancelled by user.'));
    };

    if (signal) {
      if (signal.aborted) {
        onAbort();
        return;
      }
      signal.addEventListener('abort', onAbort, { once: true });
    }
    resetTimer();
    totalTimer = setTimeout(() => {
      fail(
        new ExternalAIError(
          'TIMEOUT',
          'Streaming response exceeded maximum duration.',
        ),
      );
    }, maxStreamMs);

    const processLine = (rawLine) => {
      const line = rawLine.trim();
      if (!line || line.startsWith(':') || !line.startsWith('data:')) {
        return;
      }
      const data = line.slice(5).trim();
      if (data === '[DONE]') {
        stream.destroy();
        finish();
        return;
      }
      let parsed;
      try {
        parsed = JSON.parse(data);
      } catch {
        // Ignore non-JSON SSE keepalive lines.
        return;
      }
      if (parsed?.error) {
        const safe = extractSafeApiError(data, secretToRedact);
        fail(
          new ExternalAIError(
            'HTTP_ERROR',
            safe ?? 'Provider returned a streaming error.',
          ),
        );
        return;
      }
      const deltaText = parsed?.choices?.[0]?.delta?.content;
      if (typeof deltaText === 'string' && deltaText.length > 0) {
        content += deltaText;
        if (content.length > MAX_RESPONSE_BYTES) {
          fail(
            new ExternalAIError(
              'INVALID_RESPONSE',
              'Streaming response exceeded safe size limit.',
            ),
          );
          return;
        }
        onDelta?.(deltaText);
      }
    };

    stream.on('data', (chunk) => {
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      totalRawBytes += buf.length;
      if (totalRawBytes > MAX_RESPONSE_BYTES) {
        fail(
          new ExternalAIError(
            'INVALID_RESPONSE',
            'Streaming response exceeded safe size limit.',
          ),
        );
        return;
      }
      resetTimer();
      buffer += decoder.write(buf);
      const lines = buffer.split(/\r?\n/);
      buffer = lines.pop() ?? '';
      for (const line of lines) {
        if (done) {
          return;
        }
        processLine(line);
      }
    });

    stream.on('error', (err) => {
      if (done) {
        return;
      }
      fail(
        new ExternalAIError(
          'NETWORK_ERROR',
          sanitizeErrorMessage(err.message, secretToRedact),
        ),
      );
    });

    stream.on('end', () => {
      buffer += decoder.end();
      if (buffer.trim().length > 0 && !done) {
        processLine(buffer);
      }
      finish();
    });
  });
}

export async function fetchModels({
  isOptedIn,
  provider,
  apiKey,
  customBaseUrl = '',
  timeoutMs = 30000,
  signal = null,
  allowLoopbackHttpForTest = false,
}) {
  requireOptIn(isOptedIn);
  const key = requireApiKey(apiKey);
  const { modelsUrl } = resolveEndpoints({
    provider,
    customBaseUrl,
    allowLoopbackHttpForTest,
  });

  const startedAtMs = performance.now();
  const response = await requestNoRedirects({
    url: modelsUrl,
    method: 'GET',
    headers: {
      Authorization: `Bearer ${key}`,
      Accept: 'application/json',
    },
    timeoutMs,
    signal,
    secretToRedact: key,
  });

  const bodyText = await readStreamBounded(response.stream, {
    timeoutMs: remainingBudgetMs(startedAtMs, timeoutMs),
    signal,
    secretToRedact: key,
  });

  if (response.statusCode < 200 || response.statusCode >= 300) {
    throw mapHttpError(response.statusCode, bodyText, key);
  }

  let parsed;
  try {
    parsed = JSON.parse(bodyText);
  } catch {
    throw new ExternalAIError('INVALID_RESPONSE', 'Provider returned invalid JSON.');
  }

  const rawList = Array.isArray(parsed)
    ? parsed
    : Array.isArray(parsed?.data)
      ? parsed.data
      : Array.isArray(parsed?.models)
        ? parsed.models
        : null;

  if (!rawList) {
    throw new ExternalAIError(
      'INVALID_RESPONSE',
      'Models response did not include a valid model list.',
    );
  }

  const seen = new Set();
  const models = [];
  for (const item of rawList) {
    const id =
      typeof item === 'string'
        ? item.trim()
        : typeof item?.id === 'string'
          ? item.id.trim()
          : typeof item?.name === 'string'
            ? item.name.trim()
            : '';
    if (id && !seen.has(id)) {
      seen.add(id);
      models.push({
        id,
        ownedBy: typeof item?.owned_by === 'string' ? item.owned_by.trim() : null,
      });
    }
  }
  models.sort((a, b) => a.id.localeCompare(b.id));
  return models;
}

export async function sendPrompt({
  isOptedIn,
  provider,
  apiKey,
  model,
  prompt,
  customBaseUrl = '',
  stream = true,
  onDelta = null,
  timeoutMs = 30000,
  maxStreamMs = DEFAULT_MAX_STREAM_MS,
  signal = null,
  allowLoopbackHttpForTest = false,
}) {
  requireOptIn(isOptedIn);
  const key = requireApiKey(apiKey);
  const { chatCompletionsUrl } = resolveEndpoints({
    provider,
    customBaseUrl,
    allowLoopbackHttpForTest,
  });
  const payload = buildChatPayload({ model, prompt, stream });

  const startedAtMs = performance.now();
  const response = await requestNoRedirects({
    url: chatCompletionsUrl,
    method: 'POST',
    headers: {
      Authorization: `Bearer ${key}`,
      'Content-Type': 'application/json',
      Accept: stream ? 'text/event-stream, application/json' : 'application/json',
    },
    body: JSON.stringify(payload),
    timeoutMs,
    signal,
    secretToRedact: key,
  });

  if (response.statusCode < 200 || response.statusCode >= 300) {
    const errBody = await readStreamBounded(response.stream, {
      timeoutMs: remainingBudgetMs(startedAtMs, timeoutMs),
      signal,
      secretToRedact: key,
    });
    throw mapHttpError(response.statusCode, errBody, key);
  }

  const contentType = String(response.headers['content-type'] ?? '').toLowerCase();
  if (stream && contentType.includes('text/event-stream')) {
    const content = await consumeSseStream(response.stream, {
      timeoutMs,
      maxStreamMs,
      signal,
      secretToRedact: key,
      onDelta,
    });
    return { model: payload.model, content, streamed: true };
  }

  const bodyText = await readStreamBounded(response.stream, {
    timeoutMs: remainingBudgetMs(startedAtMs, timeoutMs),
    signal,
    secretToRedact: key,
  });
  let parsed;
  try {
    parsed = JSON.parse(bodyText);
  } catch {
    throw new ExternalAIError('INVALID_RESPONSE', 'Provider returned invalid JSON.');
  }

  const messageContent = parsed?.choices?.[0]?.message?.content;
  let content = '';
  if (typeof messageContent === 'string') {
    content = messageContent;
  } else if (Array.isArray(messageContent)) {
    content = messageContent
      .filter((part) => typeof part?.text === 'string')
      .map((part) => part.text)
      .join('');
  } else if (typeof parsed?.choices?.[0]?.text === 'string') {
    content = parsed.choices[0].text;
  } else {
    throw new ExternalAIError(
      'INVALID_RESPONSE',
      'Provider returned no text content (tool calls are disabled).',
    );
  }

  if (content) {
    onDelta?.(content);
  }
  return { model: payload.model, content, streamed: false };
}
