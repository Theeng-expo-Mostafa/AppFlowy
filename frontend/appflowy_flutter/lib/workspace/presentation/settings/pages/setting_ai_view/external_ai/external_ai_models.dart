enum ExternalAIProviderType {
  openCodeGo,
  customOpenAICompatible,
  openCodeAgentSdk,
}

extension ExternalAIProviderTypeX on ExternalAIProviderType {
  String get id => switch (this) {
        ExternalAIProviderType.openCodeGo => 'opencode_go',
        ExternalAIProviderType.customOpenAICompatible =>
          'custom_openai_compatible',
        ExternalAIProviderType.openCodeAgentSdk => 'opencode_agent_sdk',
      };

  String get displayName => switch (this) {
        ExternalAIProviderType.openCodeGo => 'OpenCode Go (HTTPS)',
        ExternalAIProviderType.customOpenAICompatible =>
          'Custom OpenAI-Compatible (HTTPS)',
        ExternalAIProviderType.openCodeAgentSdk =>
          'OpenCode Agent SDK (Isolated Stdio)',
      };

  bool get requiresCustomBaseUrl =>
      this == ExternalAIProviderType.customOpenAICompatible;

  bool get requiresBearerKey =>
      this == ExternalAIProviderType.openCodeGo ||
      this == ExternalAIProviderType.customOpenAICompatible;
}

enum ExternalAIErrorCode {
  optInRequired,
  invalidEndpoint,
  missingApiKey,
  missingModel,
  missingPrompt,
  redirectBlocked,
  timeout,
  cancelled,
  unauthorized,
  forbidden,
  notFound,
  rateLimited,
  httpError,
  invalidResponse,
  networkError,
  helperUnavailable,
  sdkUnavailable,
  unsupportedPlatform,
}

class ExternalAIException implements Exception {
  const ExternalAIException(
    this.code,
    this.safeMessage, {
    this.statusCode,
  });

  final ExternalAIErrorCode code;
  final String safeMessage;
  final int? statusCode;

  @override
  String toString() {
    final codeSuffix = statusCode != null ? ' (HTTP $statusCode)' : '';
    return 'ExternalAIException[${code.name}]$codeSuffix: $safeMessage';
  }
}

class ExternalAIEndpoints {
  const ExternalAIEndpoints({
    required this.chatCompletionsUri,
    required this.modelsUri,
  });

  static final Uri openCodeGoChatCompletionsUri = Uri.parse(
    'https://opencode.ai/inference/go/openai/v1/chat/completions',
  );

  static final Uri openCodeGoModelsUri = Uri.parse(
    'https://opencode.ai/inference/go/v1/models',
  );

  final Uri chatCompletionsUri;
  final Uri modelsUri;

  static ExternalAIEndpoints resolve({
    required ExternalAIProviderType provider,
    String customBaseUrl = '',
    bool allowLoopbackHttpForTest = false,
  }) {
    switch (provider) {
      case ExternalAIProviderType.openCodeGo:
        return ExternalAIEndpoints(
          chatCompletionsUri: openCodeGoChatCompletionsUri,
          modelsUri: openCodeGoModelsUri,
        );
      case ExternalAIProviderType.customOpenAICompatible:
        return resolveCustomBaseUrl(
          customBaseUrl,
          allowLoopbackHttpForTest: allowLoopbackHttpForTest,
        );
      case ExternalAIProviderType.openCodeAgentSdk:
        throw const ExternalAIException(
          ExternalAIErrorCode.invalidEndpoint,
          'OpenCode Agent SDK uses an isolated local stdio helper rather than HTTP endpoints.',
        );
    }
  }

  static ExternalAIEndpoints resolveCustomBaseUrl(
    String rawBaseUrl, {
    bool allowLoopbackHttpForTest = false,
  }) {
    final trimmed = rawBaseUrl.trim();
    if (trimmed.isEmpty) {
      throw const ExternalAIException(
        ExternalAIErrorCode.invalidEndpoint,
        'Enter an HTTPS base URL for the custom OpenAI-compatible provider.',
      );
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw const ExternalAIException(
        ExternalAIErrorCode.invalidEndpoint,
        'Custom endpoint must be a valid absolute HTTPS URL.',
      );
    }

    final scheme = uri.scheme.toLowerCase();
    final isLoopback = uri.host == '127.0.0.1' ||
        uri.host == 'localhost' ||
        uri.host == '::1';
    final isAllowedScheme = scheme == 'https' ||
        allowLoopbackHttpForTest && scheme == 'http' && isLoopback;
    if (!isAllowedScheme) {
      throw const ExternalAIException(
        ExternalAIErrorCode.invalidEndpoint,
        'Only HTTPS endpoints are permitted to protect credentials in transit.',
      );
    }

    if (uri.userInfo.isNotEmpty) {
      throw const ExternalAIException(
        ExternalAIErrorCode.invalidEndpoint,
        'Embedded credentials in the endpoint URL are not permitted.',
      );
    }

    if (uri.hasQuery || uri.hasFragment) {
      throw const ExternalAIException(
        ExternalAIErrorCode.invalidEndpoint,
        'Endpoint base URL must not contain query parameters or fragments.',
      );
    }

    final normalizedPath = uri.path.replaceAll(RegExp(r'/+$'), '');
    if (normalizedPath.endsWith('/chat/completions') ||
        normalizedPath.endsWith('/models')) {
      throw const ExternalAIException(
        ExternalAIErrorCode.invalidEndpoint,
        'Provide the API base URL (for example https://example.com/v1), not a full endpoint path.',
      );
    }

    final apiBasePath =
        normalizedPath.endsWith('/v1') ? normalizedPath : '$normalizedPath/v1';

    final chatUri = uri.replace(
      path: '$apiBasePath/chat/completions',
    );
    final modelsUri = uri.replace(
      path: '$apiBasePath/models',
    );

    return ExternalAIEndpoints(
      chatCompletionsUri: chatUri,
      modelsUri: modelsUri,
    );
  }
}

class ExternalAIModelInfo {
  const ExternalAIModelInfo({
    required this.id,
    this.ownedBy,
  });

  final String id;
  final String? ownedBy;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is ExternalAIModelInfo && other.id == id;
  }

  @override
  int get hashCode => id.hashCode;
}

class ExternalAIConnectionResult {
  const ExternalAIConnectionResult({
    required this.ok,
    required this.message,
    this.models = const [],
  });

  final bool ok;
  final String message;
  final List<ExternalAIModelInfo> models;
}

class ExternalAIPromptResult {
  const ExternalAIPromptResult({
    required this.model,
    required this.content,
    required this.streamed,
  });

  final String model;
  final String content;
  final bool streamed;
}

class ExternalAICancellationToken {
  ExternalAICancellationToken();

  bool _isCancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _isCancelled;

  void addListener(void Function() listener) {
    if (_isCancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void cancel() {
    if (_isCancelled) {
      return;
    }
    _isCancelled = true;
    final snapshot = List<void Function()>.from(_listeners);
    _listeners.clear();
    for (final listener in snapshot) {
      try {
        listener();
      } catch (_) {
        // Never allow cancellation cleanup errors to leak secrets or crash.
      }
    }
  }

  void throwIfCancelled() {
    if (_isCancelled) {
      throw const ExternalAIException(
        ExternalAIErrorCode.cancelled,
        'Request cancelled by user.',
      );
    }
  }
}

String sanitizeExternalAIError(
  String rawMessage, {
  String? secretToRedact,
  int maxLength = 240,
}) {
  var text = rawMessage;
  if (secretToRedact != null && secretToRedact.trim().isNotEmpty) {
    text = text.replaceAll(secretToRedact.trim(), '[REDACTED]');
  }
  text = text.replaceAll(
    RegExp(r'Bearer\s+[A-Za-z0-9._\-+/=]+', caseSensitive: false),
    'Bearer [REDACTED]',
  );
  text = text.replaceAll(
    RegExp(r'(authorization|x-api-key)\s*[:=]\s*[^\s,;]+', caseSensitive: false),
    'authorization: [REDACTED]',
  );
  text = text.replaceAll(
    RegExp(r'\b(sk|oc|pk|api|tok)_[A-Za-z0-9_\-]{6,}\b', caseSensitive: false),
    '[REDACTED]',
  );
  text = text.replaceAll(
    RegExp(r'\b(sk|oc|pk)-[A-Za-z0-9_\-]{8,}\b', caseSensitive: false),
    '[REDACTED]',
  );
  text = text.replaceAll(RegExp(r'[\r\n\t]+'), ' ').trim();
  if (text.isEmpty) {
    return 'Request failed with an unexpected error.';
  }
  if (maxLength <= 0) {
    return '';
  }
  if (text.length > maxLength) {
    if (maxLength <= 3) {
      return text.substring(0, maxLength);
    }
    return '${text.substring(0, maxLength - 3)}...';
  }
  return text;
}
