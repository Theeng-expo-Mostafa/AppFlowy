import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'external_ai_models.dart';

class ExternalAIHttpRequest {
  const ExternalAIHttpRequest({
    required this.method,
    required this.uri,
    required this.headers,
    this.body,
    required this.timeout,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String? body;
  final Duration timeout;
}

class ExternalAIHttpResponse {
  const ExternalAIHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.bodyStream,
    required this.close,
  });

  final int statusCode;
  final Map<String, String> headers;
  final Stream<List<int>> bodyStream;
  final void Function() close;
}

abstract class ExternalAIHttpTransport {
  Future<ExternalAIHttpResponse> send(
    ExternalAIHttpRequest request, {
    ExternalAICancellationToken? cancellationToken,
  });
}

class DartIoExternalAIHttpTransport implements ExternalAIHttpTransport {
  const DartIoExternalAIHttpTransport();

  @override
  Future<ExternalAIHttpResponse> send(
    ExternalAIHttpRequest request, {
    ExternalAICancellationToken? cancellationToken,
  }) async {
    cancellationToken?.throwIfCancelled();

    final stopwatch = Stopwatch()..start();
    Duration remainingTimeout() {
      final remaining = request.timeout - stopwatch.elapsed;
      if (remaining <= Duration.zero) {
        throw const ExternalAIException(
          ExternalAIErrorCode.timeout,
          'The external AI request timed out.',
        );
      }
      return remaining;
    }

    final client = HttpClient()
      ..connectionTimeout = request.timeout
      ..idleTimeout = request.timeout
      ..autoUncompress = true;

    void onCancel() {
      client.close(force: true);
    }

    cancellationToken?.addListener(onCancel);

    void closeAndDetach() {
      cancellationToken?.removeListener(onCancel);
      client.close(force: true);
    }

    try {
      final ioRequest = await client
          .openUrl(request.method, request.uri)
          .timeout(remainingTimeout());

      // Explicitly block all HTTP redirects to prevent leaking Authorization headers.
      ioRequest.followRedirects = false;
      ioRequest.maxRedirects = 0;

      request.headers.forEach((key, value) {
        ioRequest.headers.set(key, value);
      });

      if (request.body != null) {
        final bytes = utf8.encode(request.body!);
        ioRequest.contentLength = bytes.length;
        ioRequest.add(bytes);
      }

      final ioResponse =
          await ioRequest.close().timeout(remainingTimeout());
      cancellationToken?.throwIfCancelled();

      final normalizedHeaders = <String, String>{};
      ioResponse.headers.forEach((name, values) {
        if (values.isNotEmpty) {
          normalizedHeaders[name.toLowerCase()] = values.join(', ');
        }
      });

      return ExternalAIHttpResponse(
        statusCode: ioResponse.statusCode,
        headers: normalizedHeaders,
        bodyStream: ioResponse,
        close: closeAndDetach,
      );
    } on TimeoutException {
      closeAndDetach();
      throw const ExternalAIException(
        ExternalAIErrorCode.timeout,
        'The external AI request timed out.',
      );
    } on SocketException catch (e) {
      closeAndDetach();
      if (cancellationToken?.isCancelled == true) {
        throw const ExternalAIException(
          ExternalAIErrorCode.cancelled,
          'Request cancelled by user.',
        );
      }
      throw ExternalAIException(
        ExternalAIErrorCode.networkError,
        sanitizeExternalAIError('Network error: ${e.message}'),
      );
    } on HttpException catch (e) {
      closeAndDetach();
      if (cancellationToken?.isCancelled == true) {
        throw const ExternalAIException(
          ExternalAIErrorCode.cancelled,
          'Request cancelled by user.',
        );
      }
      throw ExternalAIException(
        ExternalAIErrorCode.networkError,
        sanitizeExternalAIError('HTTP transport error: ${e.message}'),
      );
    } on ExternalAIException {
      closeAndDetach();
      rethrow;
    } catch (e) {
      closeAndDetach();
      if (cancellationToken?.isCancelled == true) {
        throw const ExternalAIException(
          ExternalAIErrorCode.cancelled,
          'Request cancelled by user.',
        );
      }
      throw ExternalAIException(
        ExternalAIErrorCode.networkError,
        sanitizeExternalAIError(e.toString()),
      );
    }
  }
}

class ExternalAIHttpClient {
  const ExternalAIHttpClient({
    ExternalAIHttpTransport? transport,
    this.requestTimeout = const Duration(seconds: 30),
    this.streamIdleTimeout = const Duration(seconds: 45),
    this.maxStreamDuration = const Duration(minutes: 5),
    this.allowLoopbackHttpForTest = false,
  }) : _transport = transport ?? const DartIoExternalAIHttpTransport();

  final ExternalAIHttpTransport _transport;
  final Duration requestTimeout;
  final Duration streamIdleTimeout;
  final Duration maxStreamDuration;
  final bool allowLoopbackHttpForTest;

  static const int _maxResponseBytes = 2 * 1024 * 1024; // 2 MiB safety cap

  Duration _remainingBudget(Stopwatch stopwatch) {
    final remaining = requestTimeout - stopwatch.elapsed;
    if (remaining <= Duration.zero) {
      throw const ExternalAIException(
        ExternalAIErrorCode.timeout,
        'The external AI request timed out.',
      );
    }
    return remaining;
  }

  Future<ExternalAIHttpResponse> _sendRedacted(
    ExternalAIHttpRequest request, {
    required String secretToRedact,
    ExternalAICancellationToken? cancellationToken,
  }) async {
    try {
      return await _transport.send(
        request,
        cancellationToken: cancellationToken,
      );
    } on ExternalAIException catch (e) {
      throw ExternalAIException(
        e.code,
        sanitizeExternalAIError(
          e.safeMessage,
          secretToRedact: secretToRedact,
        ),
        statusCode: e.statusCode,
      );
    }
  }

  Map<String, dynamic> buildChatRequestPayload({
    required String model,
    required String prompt,
    required bool stream,
  }) {
    final trimmedModel = model.trim();
    if (trimmedModel.isEmpty) {
      throw const ExternalAIException(
        ExternalAIErrorCode.missingModel,
        'Select or enter an explicit model ID before sending a prompt.',
      );
    }
    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty) {
      throw const ExternalAIException(
        ExternalAIErrorCode.missingPrompt,
        'Enter a prompt before sending.',
      );
    }

    // Explicitly no tools, no functions, and no paid/model fallback fields.
    return <String, dynamic>{
      'model': trimmedModel,
      'messages': <Map<String, String>>[
        <String, String>{
          'role': 'user',
          'content': trimmedPrompt,
        },
      ],
      'stream': stream,
    };
  }

  Future<List<ExternalAIModelInfo>> fetchModels({
    required bool isOptedIn,
    required ExternalAIProviderType provider,
    required String apiKey,
    String customBaseUrl = '',
    ExternalAICancellationToken? cancellationToken,
  }) async {
    _requireOptIn(isOptedIn);
    final sanitizedKey = _requireApiKey(apiKey);
    final endpoints = ExternalAIEndpoints.resolve(
      provider: provider,
      customBaseUrl: customBaseUrl,
      allowLoopbackHttpForTest: allowLoopbackHttpForTest,
    );

    final stopwatch = Stopwatch()..start();
    final response = await _sendRedacted(
      ExternalAIHttpRequest(
        method: 'GET',
        uri: endpoints.modelsUri,
        headers: _buildHeaders(sanitizedKey, acceptSse: false),
        timeout: requestTimeout,
      ),
      secretToRedact: sanitizedKey,
      cancellationToken: cancellationToken,
    );

    try {
      _checkRedirect(response);
      final bodyText = await _readBodyBounded(
        response.bodyStream,
        timeout: _remainingBudget(stopwatch),
        secretToRedact: sanitizedKey,
        cancellationToken: cancellationToken,
      );
      _checkHttpStatus(
        response.statusCode,
        bodyText,
        secretToRedact: sanitizedKey,
      );

      final decoded = _decodeJson(bodyText, secretToRedact: sanitizedKey);
      return _parseModelsResponse(decoded);
    } finally {
      response.close();
    }
  }

  Future<ExternalAIConnectionResult> testConnection({
    required bool isOptedIn,
    required ExternalAIProviderType provider,
    required String apiKey,
    String customBaseUrl = '',
    ExternalAICancellationToken? cancellationToken,
  }) async {
    final models = await fetchModels(
      isOptedIn: isOptedIn,
      provider: provider,
      apiKey: apiKey,
      customBaseUrl: customBaseUrl,
      cancellationToken: cancellationToken,
    );

    return ExternalAIConnectionResult(
      ok: true,
      message: 'Connected (${models.length} models listed).',
      models: models,
    );
  }

  Future<ExternalAIPromptResult> sendPrompt({
    required bool isOptedIn,
    required ExternalAIProviderType provider,
    required String apiKey,
    required String model,
    required String prompt,
    String customBaseUrl = '',
    bool stream = true,
    void Function(String delta)? onDelta,
    ExternalAICancellationToken? cancellationToken,
  }) async {
    _requireOptIn(isOptedIn);
    final sanitizedKey = _requireApiKey(apiKey);
    final endpoints = ExternalAIEndpoints.resolve(
      provider: provider,
      customBaseUrl: customBaseUrl,
      allowLoopbackHttpForTest: allowLoopbackHttpForTest,
    );

    final payload = buildChatRequestPayload(
      model: model,
      prompt: prompt,
      stream: stream,
    );

    final stopwatch = Stopwatch()..start();
    final response = await _sendRedacted(
      ExternalAIHttpRequest(
        method: 'POST',
        uri: endpoints.chatCompletionsUri,
        headers: _buildHeaders(sanitizedKey, acceptSse: stream),
        body: jsonEncode(payload),
        timeout: requestTimeout,
      ),
      secretToRedact: sanitizedKey,
      cancellationToken: cancellationToken,
    );

    try {
      _checkRedirect(response);

      if (response.statusCode < 200 || response.statusCode >= 300) {
        final errorBody = await _readBodyBounded(
          response.bodyStream,
          timeout: _remainingBudget(stopwatch),
          secretToRedact: sanitizedKey,
          cancellationToken: cancellationToken,
        );
        _checkHttpStatus(
          response.statusCode,
          errorBody,
          secretToRedact: sanitizedKey,
        );
      }

      final contentType = response.headers['content-type']?.toLowerCase() ?? '';
      if (stream && contentType.contains('text/event-stream')) {
        final content = await _consumeSseStream(
          response.bodyStream,
          onDelta: onDelta,
          cancellationToken: cancellationToken,
          secretToRedact: sanitizedKey,
        );
        return ExternalAIPromptResult(
          model: model.trim(),
          content: content,
          streamed: true,
        );
      }

      final bodyText = await _readBodyBounded(
        response.bodyStream,
        timeout: _remainingBudget(stopwatch),
        secretToRedact: sanitizedKey,
        cancellationToken: cancellationToken,
      );
      final decoded = _decodeJson(bodyText, secretToRedact: sanitizedKey);
      final content = _extractNonStreamingContent(decoded);
      if (content.isNotEmpty) {
        onDelta?.call(content);
      }
      return ExternalAIPromptResult(
        model: model.trim(),
        content: content,
        streamed: false,
      );
    } finally {
      response.close();
    }
  }

  void _requireOptIn(bool isOptedIn) {
    if (!isOptedIn) {
      throw const ExternalAIException(
        ExternalAIErrorCode.optInRequired,
        'Enable External AI opt-in before sending requests.',
      );
    }
  }

  String _requireApiKey(String apiKey) {
    final trimmed = apiKey.trim();
    if (trimmed.isEmpty) {
      throw const ExternalAIException(
        ExternalAIErrorCode.missingApiKey,
        'Enter a session bearer key before connecting.',
      );
    }
    if (trimmed.contains('\r') || trimmed.contains('\n')) {
      throw const ExternalAIException(
        ExternalAIErrorCode.missingApiKey,
        'Bearer key contains invalid control characters.',
      );
    }
    return trimmed;
  }

  Map<String, String> _buildHeaders(
    String apiKey, {
    required bool acceptSse,
  }) {
    return <String, String>{
      'Authorization': 'Bearer $apiKey',
      'Content-Type': 'application/json',
      'Accept': acceptSse ? 'text/event-stream, application/json' : 'application/json',
    };
  }

  void _checkRedirect(ExternalAIHttpResponse response) {
    if (response.statusCode >= 300 && response.statusCode < 400) {
      throw ExternalAIException(
        ExternalAIErrorCode.redirectBlocked,
        'HTTP redirect blocked to prevent bearer key leakage.',
        statusCode: response.statusCode,
      );
    }
  }

  void _checkHttpStatus(
    int statusCode,
    String bodyText, {
    required String secretToRedact,
  }) {
    if (statusCode >= 200 && statusCode < 300) {
      return;
    }

    final apiErrorMessage = _extractSafeApiErrorMessage(
      bodyText,
      secretToRedact: secretToRedact,
    );

    if (statusCode == 401) {
      throw ExternalAIException(
        ExternalAIErrorCode.unauthorized,
        apiErrorMessage ?? 'Authentication failed (HTTP 401). Check your session bearer key.',
        statusCode: statusCode,
      );
    }
    if (statusCode == 403) {
      throw ExternalAIException(
        ExternalAIErrorCode.forbidden,
        apiErrorMessage ?? 'Access denied by provider (HTTP 403).',
        statusCode: statusCode,
      );
    }
    if (statusCode == 404) {
      throw ExternalAIException(
        ExternalAIErrorCode.notFound,
        apiErrorMessage ?? 'Endpoint or model not found (HTTP 404). No fallback was attempted.',
        statusCode: statusCode,
      );
    }
    if (statusCode == 429) {
      throw ExternalAIException(
        ExternalAIErrorCode.rateLimited,
        apiErrorMessage ?? 'Rate limit exceeded (HTTP 429). No paid fallback was attempted.',
        statusCode: statusCode,
      );
    }

    throw ExternalAIException(
      ExternalAIErrorCode.httpError,
      apiErrorMessage ?? 'Provider returned HTTP $statusCode.',
      statusCode: statusCode,
    );
  }

  String? _extractSafeApiErrorMessage(
    String bodyText, {
    required String secretToRedact,
  }) {
    final trimmed = bodyText.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    try {
      final dynamic decoded = jsonDecode(trimmed);
      if (decoded is Map<String, dynamic>) {
        final dynamic error = decoded['error'];
        if (error is Map<String, dynamic> && error['message'] is String) {
          return sanitizeExternalAIError(
            error['message'] as String,
            secretToRedact: secretToRedact,
          );
        }
        if (error is String) {
          return sanitizeExternalAIError(
            error,
            secretToRedact: secretToRedact,
          );
        }
        if (decoded['message'] is String) {
          return sanitizeExternalAIError(
            decoded['message'] as String,
            secretToRedact: secretToRedact,
          );
        }
      }
    } catch (_) {
      // Ignore non-JSON error pages (such as HTML proxy pages).
    }
    return null;
  }

  dynamic _decodeJson(
    String bodyText, {
    required String secretToRedact,
  }) {
    try {
      return jsonDecode(bodyText);
    } catch (e) {
      throw ExternalAIException(
        ExternalAIErrorCode.invalidResponse,
        sanitizeExternalAIError(
          'Provider returned invalid JSON.',
          secretToRedact: secretToRedact,
        ),
      );
    }
  }

  List<ExternalAIModelInfo> _parseModelsResponse(dynamic decoded) {
    final List<dynamic>? rawList;
    if (decoded is Map<String, dynamic>) {
      if (decoded['data'] is List<dynamic>) {
        rawList = decoded['data'] as List<dynamic>;
      } else if (decoded['models'] is List<dynamic>) {
        rawList = decoded['models'] as List<dynamic>;
      } else {
        rawList = null;
      }
    } else if (decoded is List<dynamic>) {
      rawList = decoded;
    } else {
      rawList = null;
    }

    if (rawList == null) {
      throw const ExternalAIException(
        ExternalAIErrorCode.invalidResponse,
        'Models response did not include a valid model list.',
      );
    }

    final seen = <String>{};
    final models = <ExternalAIModelInfo>[];
    for (final item in rawList) {
      String? id;
      String? ownedBy;
      if (item is String) {
        id = item.trim();
      } else if (item is Map<String, dynamic>) {
        final rawId = item['id'] ?? item['name'];
        if (rawId is String) {
          id = rawId.trim();
        }
        if (item['owned_by'] is String) {
          ownedBy = (item['owned_by'] as String).trim();
        }
      }
      if (id != null && id.isNotEmpty && seen.add(id)) {
        models.add(ExternalAIModelInfo(id: id, ownedBy: ownedBy));
      }
    }
    models.sort((a, b) => a.id.compareTo(b.id));
    return models;
  }

  String _extractNonStreamingContent(dynamic decoded) {
    if (decoded is! Map<String, dynamic>) {
      throw const ExternalAIException(
        ExternalAIErrorCode.invalidResponse,
        'Chat response must be a JSON object.',
      );
    }
    final dynamic choices = decoded['choices'];
    if (choices is! List<dynamic> || choices.isEmpty) {
      throw const ExternalAIException(
        ExternalAIErrorCode.invalidResponse,
        'Chat response contained no completion choices.',
      );
    }
    final dynamic first = choices.first;
    if (first is! Map<String, dynamic>) {
      throw const ExternalAIException(
        ExternalAIErrorCode.invalidResponse,
        'Invalid completion choice structure.',
      );
    }
    final dynamic message = first['message'];
    if (message is Map<String, dynamic>) {
      final dynamic content = message['content'];
      if (content is String) {
        return content;
      }
      if (content is List<dynamic>) {
        final buffer = StringBuffer();
        for (final part in content) {
          if (part is Map<String, dynamic> && part['text'] is String) {
            buffer.write(part['text'] as String);
          }
        }
        return buffer.toString();
      }
    }
    if (first['text'] is String) {
      return first['text'] as String;
    }
    throw const ExternalAIException(
      ExternalAIErrorCode.invalidResponse,
      'Provider returned no text content (tool calls are disabled).',
    );
  }

  Future<String> _readBodyBounded(
    Stream<List<int>> stream, {
    required Duration timeout,
    required String secretToRedact,
    ExternalAICancellationToken? cancellationToken,
  }) async {
    cancellationToken?.throwIfCancelled();
    if (timeout <= Duration.zero) {
      throw const ExternalAIException(
        ExternalAIErrorCode.timeout,
        'Timed out reading external AI response.',
      );
    }

    final completer = Completer<String>();
    final bytes = <int>[];
    StreamSubscription<List<int>>? subscription;
    Timer? timer;

    void finishError(Object error) {
      timer?.cancel();
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
      unawaited(subscription?.cancel());
    }

    void onCancel() {
      finishError(
        const ExternalAIException(
          ExternalAIErrorCode.cancelled,
          'Request cancelled by user.',
        ),
      );
    }

    timer = Timer(timeout, () {
      finishError(
        const ExternalAIException(
          ExternalAIErrorCode.timeout,
          'Timed out reading external AI response.',
        ),
      );
    });

    subscription = stream.listen(
      (chunk) {
        if (bytes.length + chunk.length > _maxResponseBytes) {
          finishError(
            const ExternalAIException(
              ExternalAIErrorCode.invalidResponse,
              'External AI response exceeded safe size limit.',
            ),
          );
          return;
        }
        bytes.addAll(chunk);
      },
      onError: (Object error) {
        if (cancellationToken?.isCancelled == true) {
          finishError(
            const ExternalAIException(
              ExternalAIErrorCode.cancelled,
              'Request cancelled by user.',
            ),
          );
          return;
        }
        finishError(
          ExternalAIException(
            ExternalAIErrorCode.networkError,
            sanitizeExternalAIError(
              error.toString(),
              secretToRedact: secretToRedact,
            ),
          ),
        );
      },
      onDone: () {
        timer?.cancel();
        if (!completer.isCompleted) {
          completer.complete(utf8.decode(bytes, allowMalformed: true));
        }
      },
      cancelOnError: true,
    );

    cancellationToken?.addListener(onCancel);

    try {
      return await completer.future;
    } finally {
      timer.cancel();
      cancellationToken?.removeListener(onCancel);
      unawaited(subscription.cancel());
    }
  }

  Future<String> _consumeSseStream(
    Stream<List<int>> byteStream, {
    required void Function(String delta)? onDelta,
    required ExternalAICancellationToken? cancellationToken,
    required String secretToRedact,
  }) async {
    cancellationToken?.throwIfCancelled();

    final completer = Completer<String>();
    final fullText = StringBuffer();
    var totalRawBytes = 0;
    var totalChars = 0;
    StreamSubscription<String>? subscription;
    Timer? idleTimer;
    Timer? totalTimer;

    void finishError(Object error) {
      idleTimer?.cancel();
      totalTimer?.cancel();
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
      unawaited(subscription?.cancel());
    }

    void onCancel() {
      finishError(
        const ExternalAIException(
          ExternalAIErrorCode.cancelled,
          'Request cancelled by user.',
        ),
      );
    }

    void resetIdleTimer() {
      idleTimer?.cancel();
      idleTimer = Timer(streamIdleTimeout, () {
        finishError(
          const ExternalAIException(
            ExternalAIErrorCode.timeout,
            'Streaming response timed out.',
          ),
        );
      });
    }

    resetIdleTimer();
    totalTimer = Timer(maxStreamDuration, () {
      finishError(
        const ExternalAIException(
          ExternalAIErrorCode.timeout,
          'Streaming response exceeded maximum duration.',
        ),
      );
    });

    final boundedByteStream = byteStream.transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (chunk, sink) {
          totalRawBytes += chunk.length;
          if (totalRawBytes > _maxResponseBytes) {
            sink.addError(
              const ExternalAIException(
                ExternalAIErrorCode.invalidResponse,
                'Streaming response exceeded safe size limit.',
              ),
            );
            sink.close();
            return;
          }
          sink.add(chunk);
        },
      ),
    );

    final lineStream = boundedByteStream
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter());

    subscription = lineStream.listen(
      (line) {
        resetIdleTimer();
        final trimmed = line.trim();
        if (trimmed.isEmpty || trimmed.startsWith(':')) {
          return;
        }
        if (!trimmed.startsWith('data:')) {
          return;
        }
        final data = trimmed.substring(5).trim();
        if (data == '[DONE]') {
          idleTimer?.cancel();
          totalTimer?.cancel();
          if (!completer.isCompleted) {
            completer.complete(fullText.toString());
          }
          unawaited(subscription?.cancel());
          return;
        }

        final dynamic decoded;
        try {
          decoded = jsonDecode(data);
        } catch (_) {
          // Ignore malformed SSE keepalive payloads without leaking raw bytes.
          return;
        }

        if (decoded is Map<String, dynamic>) {
          if (decoded['error'] != null) {
            final safe = _extractSafeApiErrorMessage(
              data,
              secretToRedact: secretToRedact,
            );
            finishError(
              ExternalAIException(
                ExternalAIErrorCode.httpError,
                safe ?? 'Provider returned a streaming error.',
              ),
            );
            return;
          }
          final dynamic choices = decoded['choices'];
          if (choices is List<dynamic> && choices.isNotEmpty) {
            final dynamic first = choices.first;
            if (first is Map<String, dynamic>) {
              final dynamic delta = first['delta'];
              if (delta is Map<String, dynamic> && delta['content'] is String) {
                final textChunk = delta['content'] as String;
                if (textChunk.isNotEmpty) {
                  totalChars += textChunk.length;
                  if (totalChars > _maxResponseBytes) {
                    finishError(
                      const ExternalAIException(
                        ExternalAIErrorCode.invalidResponse,
                        'Streaming response exceeded safe size limit.',
                      ),
                    );
                    return;
                  }
                  fullText.write(textChunk);
                  onDelta?.call(textChunk);
                }
              }
            }
          }
        }
      },
      onError: (Object error) {
        if (cancellationToken?.isCancelled == true) {
          finishError(
            const ExternalAIException(
              ExternalAIErrorCode.cancelled,
              'Request cancelled by user.',
            ),
          );
          return;
        }
        if (error is ExternalAIException) {
          finishError(error);
          return;
        }
        finishError(
          ExternalAIException(
            ExternalAIErrorCode.networkError,
            sanitizeExternalAIError(
              error.toString(),
              secretToRedact: secretToRedact,
            ),
          ),
        );
      },
      onDone: () {
        idleTimer?.cancel();
        totalTimer?.cancel();
        if (!completer.isCompleted) {
          completer.complete(fullText.toString());
        }
      },
      cancelOnError: true,
    );

    cancellationToken?.addListener(onCancel);

    try {
      return await completer.future;
    } finally {
      idleTimer?.cancel();
      totalTimer.cancel();
      cancellationToken?.removeListener(onCancel);
      unawaited(subscription.cancel());
    }
  }
}
