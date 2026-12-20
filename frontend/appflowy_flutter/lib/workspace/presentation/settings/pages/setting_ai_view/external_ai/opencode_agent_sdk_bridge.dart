import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'external_ai_models.dart';

class ExternalAIHelperProcessRequest {
  const ExternalAIHelperProcessRequest({
    required this.executable,
    required this.arguments,
    required this.workingDirectory,
    required this.environment,
    required this.stdinPayload,
    required this.timeout,
  });

  final String executable;
  final List<String> arguments;
  final String workingDirectory;
  final Map<String, String> environment;
  final String stdinPayload;
  final Duration timeout;
}

class ExternalAIHelperProcessHandle {
  const ExternalAIHelperProcessHandle({
    required this.stdoutLines,
    required this.exitCode,
    required this.kill,
  });

  final Stream<String> stdoutLines;
  final Future<int> exitCode;
  final void Function() kill;
}

abstract class ExternalAIProcessRunner {
  Future<ExternalAIHelperProcessHandle> start(
    ExternalAIHelperProcessRequest request,
  );
}

class DartIoExternalAIProcessRunner implements ExternalAIProcessRunner {
  const DartIoExternalAIProcessRunner();

  @override
  Future<ExternalAIHelperProcessHandle> start(
    ExternalAIHelperProcessRequest request,
  ) async {
    final process = await Process.start(
      request.executable,
      request.arguments,
      workingDirectory: request.workingDirectory,
      environment: request.environment,
      includeParentEnvironment: false,
    );

    // Drain stderr immediately so the child process never blocks on stderr buffers.
    unawaited(process.stderr.drain<void>().catchError((_) {}));

    try {
      process.stdin.writeln(request.stdinPayload);
      await process.stdin.flush().timeout(request.timeout);
      await process.stdin.close().timeout(request.timeout);
    } catch (_) {
      process.kill(ProcessSignal.sigkill);
      rethrow;
    }

    final stdoutLines = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter());

    return ExternalAIHelperProcessHandle(
      stdoutLines: stdoutLines,
      exitCode: process.exitCode,
      kill: () {
        if (Platform.isWindows) {
          process.kill(ProcessSignal.sigkill);
          return;
        }
        process.kill();
        unawaited(
          process.exitCode.timeout(
            const Duration(milliseconds: 500),
            onTimeout: () {
              process.kill(ProcessSignal.sigkill);
              return -1;
            },
          ),
        );
      },
    );
  }
}

class OpenCodeAgentSdkBridge {
  OpenCodeAgentSdkBridge({
    ExternalAIProcessRunner? processRunner,
    String? helperScriptPath,
    String? nodeExecutable,
    this.timeout = const Duration(seconds: 45),
    bool? isDesktopOverride,
  })  : _processRunner = processRunner ?? const DartIoExternalAIProcessRunner(),
        _helperScriptPath = helperScriptPath,
        _nodeExecutable = nodeExecutable ?? (Platform.isWindows ? 'node.exe' : 'node'),
        _isDesktopOverride = isDesktopOverride;

  final ExternalAIProcessRunner _processRunner;
  final String? _helperScriptPath;
  final String _nodeExecutable;
  final Duration timeout;
  final bool? _isDesktopOverride;

  bool get _isDesktop =>
      _isDesktopOverride ??
      (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  String? resolveHelperScriptPath() {
    if (_helperScriptPath != null) {
      return File(_helperScriptPath).existsSync() ? _helperScriptPath : null;
    }

    final exeDir = p.dirname(Platform.resolvedExecutable);
    final candidates = <String>[
      p.join(
        exeDir,
        'tools',
        'external_ai_opencode_helper',
        'opencode_agent_helper.mjs',
      ),
    ];

    for (final candidate in candidates) {
      final normalized = p.normalize(candidate);
      if (File(normalized).existsSync()) {
        return normalized;
      }
    }
    return null;
  }

  Map<String, String> buildMinimalIsolatedEnvironment() {
    final env = <String, String>{};
    final allowedKeys = Platform.isWindows
        ? const ['SYSTEMROOT', 'COMSPEC', 'PATH', 'PATHEXT', 'TEMP', 'TMP']
        : const ['PATH', 'TMPDIR'];
    for (final key in allowedKeys) {
      final value = Platform.environment[key];
      if (value != null && value.isNotEmpty) {
        env[key] = value;
      }
    }
    env['APPFLOWY_EXTERNAL_AI_ISOLATED'] = '1';
    env['APPFLOWY_EXTERNAL_AI_NO_TOOLS'] = '1';
    env['APPFLOWY_EXTERNAL_AI_NO_WORKSPACE'] = '1';
    return env;
  }

  Future<ExternalAIConnectionResult> testConnection({
    required bool isOptedIn,
    String apiKey = '',
    ExternalAICancellationToken? cancellationToken,
  }) async {
    final payload = <String, dynamic>{
      'action': 'health',
      if (apiKey.trim().isNotEmpty) 'apiKey': apiKey.trim(),
      'optIn': isOptedIn,
      'allowTools': false,
      'allowWorkspaceAccess': false,
      'allowFallback': false,
    };

    final result = await _invokeHelper(
      isOptedIn: isOptedIn,
      payload: payload,
      secretToRedact: apiKey,
      cancellationToken: cancellationToken,
    );

    if (result['ok'] != true ||
        result['action'] != 'health' ||
        result['localSessionVerified'] != true ||
        result['inferenceExecuted'] != false) {
      throw const ExternalAIException(
        ExternalAIErrorCode.invalidResponse,
        'The helper did not verify a local SDK session.',
      );
    }
    const message =
        'Local SDK session verified. The provider and key were not tested.';

    return ExternalAIConnectionResult(
      ok: true,
      message: message,
      models: _parseHelperModels(result['models']),
    );
  }

  Future<List<ExternalAIModelInfo>> fetchModels({
    required bool isOptedIn,
    String apiKey = '',
    ExternalAICancellationToken? cancellationToken,
  }) async {
    final payload = <String, dynamic>{
      'action': 'list_models',
      'optIn': isOptedIn,
      'allowTools': false,
      'allowWorkspaceAccess': false,
      'allowFallback': false,
      if (apiKey.trim().isNotEmpty) 'apiKey': apiKey.trim(),
    };

    final result = await _invokeHelper(
      isOptedIn: isOptedIn,
      payload: payload,
      secretToRedact: apiKey,
      cancellationToken: cancellationToken,
    );

    return _parseHelperModels(result['models']);
  }

  Future<ExternalAIPromptResult> sendPrompt({
    required bool isOptedIn,
    required String model,
    required String prompt,
    String apiKey = '',
    bool stream = true,
    void Function(String delta)? onDelta,
    ExternalAICancellationToken? cancellationToken,
  }) async {
    final trimmedModel = model.trim();
    if (trimmedModel.isEmpty) {
      throw const ExternalAIException(
        ExternalAIErrorCode.missingModel,
        'Enter an explicit model ID for the OpenCode Agent SDK helper.',
      );
    }
    final trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty) {
      throw const ExternalAIException(
        ExternalAIErrorCode.missingPrompt,
        'Enter a prompt before sending.',
      );
    }

    final payload = <String, dynamic>{
      'action': 'prompt',
      'optIn': isOptedIn,
      'model': trimmedModel,
      'prompt': trimmedPrompt,
      'stream': stream,
      'allowTools': false,
      'allowWorkspaceAccess': false,
      'allowFallback': false,
      if (apiKey.trim().isNotEmpty) 'apiKey': apiKey.trim(),
    };

    final streamedBuffer = StringBuffer();
    var receivedDelta = false;
    final result = await _invokeHelper(
      isOptedIn: isOptedIn,
      payload: payload,
      secretToRedact: apiKey,
      cancellationToken: cancellationToken,
      onDelta: (delta) {
        receivedDelta = true;
        streamedBuffer.write(delta);
        onDelta?.call(delta);
      },
    );

    final content = receivedDelta
        ? streamedBuffer.toString()
        : (result['content'] is String ? result['content'] as String : '');
    if (!receivedDelta && content.isNotEmpty) {
      onDelta?.call(content);
    }

    return ExternalAIPromptResult(
      model: trimmedModel,
      content: content,
      streamed: receivedDelta,
    );
  }

  Future<Map<String, dynamic>> _invokeHelper({
    required bool isOptedIn,
    required Map<String, dynamic> payload,
    required String secretToRedact,
    ExternalAICancellationToken? cancellationToken,
    void Function(String delta)? onDelta,
  }) async {
    if (!isOptedIn) {
      throw const ExternalAIException(
        ExternalAIErrorCode.optInRequired,
        'Enable External AI opt-in before invoking the OpenCode Agent SDK helper.',
      );
    }
    if (!_isDesktop) {
      throw const ExternalAIException(
        ExternalAIErrorCode.unsupportedPlatform,
        'OpenCode Agent SDK stdio helper is supported on desktop platforms only.',
      );
    }
    cancellationToken?.throwIfCancelled();

    final scriptPath = resolveHelperScriptPath();
    if (scriptPath == null) {
      throw const ExternalAIException(
        ExternalAIErrorCode.helperUnavailable,
        'Isolated OpenCode helper script was not found. Failing closed without fallback.',
      );
    }

    final trimmedSecret = secretToRedact.trim();
    if (trimmedSecret.isEmpty) {
      throw const ExternalAIException(
        ExternalAIErrorCode.missingApiKey,
        'Enter a Go session key.',
      );
    }
    if (trimmedSecret.contains('\r') || trimmedSecret.contains('\n')) {
      throw const ExternalAIException(
        ExternalAIErrorCode.missingApiKey,
        'Session key contains invalid control characters.',
      );
    }

    final isolatedDir = await Directory.systemTemp.createTemp(
      'appflowy_opencode_isolated_',
    );

    ExternalAIHelperProcessHandle? handle;
    StreamSubscription<String>? stdoutSub;
    Timer? timer;
    void Function()? cancelListener;
    var exitedCleanly = false;
    var killed = false;

    void killOnce() {
      if (!killed && !exitedCleanly) {
        killed = true;
        handle?.kill();
      }
    }

    try {
      cancellationToken?.throwIfCancelled();

      handle = await _processRunner.start(
        ExternalAIHelperProcessRequest(
          executable: _nodeExecutable,
          arguments: <String>[scriptPath],
          workingDirectory: isolatedDir.path,
          environment: {
            ...buildMinimalIsolatedEnvironment(),
            for (final key in [
              'HOME',
              'USERPROFILE',
              'APPDATA',
              'LOCALAPPDATA',
              'XDG_CONFIG_HOME',
              'XDG_DATA_HOME',
              'XDG_CACHE_HOME',
              'XDG_STATE_HOME',
            ])
              key: isolatedDir.path,
            'OPENCODE_DISABLE_PROJECT_CONFIG': '1',
            'OPENCODE_DISABLE_DEFAULT_PLUGINS': '1',
          },
          stdinPayload: jsonEncode(payload),
          timeout: timeout,
        ),
      );

      cancellationToken?.throwIfCancelled();

      final completer = Completer<Map<String, dynamic>>();
      var totalStdoutChars = 0;
      const maxStdoutChars = 2 * 1024 * 1024;

      void fail(ExternalAIException exception) {
        timer?.cancel();
        killOnce();
        if (!completer.isCompleted) {
          completer.completeError(exception);
        }
        unawaited(stdoutSub?.cancel());
      }

      timer = Timer(timeout, () {
        fail(
          const ExternalAIException(
            ExternalAIErrorCode.timeout,
            'Isolated OpenCode helper timed out. Failing closed.',
          ),
        );
      });

      stdoutSub = handle.stdoutLines.listen(
        (line) {
          totalStdoutChars += line.length;
          if (totalStdoutChars > maxStdoutChars) {
            fail(
              const ExternalAIException(
                ExternalAIErrorCode.invalidResponse,
                'Isolated OpenCode helper output exceeded safe size limit.',
              ),
            );
            return;
          }
          final trimmed = line.trim();
          if (trimmed.isEmpty) {
            return;
          }
          try {
            final dynamic decoded = jsonDecode(trimmed);
            if (decoded is! Map<String, dynamic>) {
              return;
            }
            final type = decoded['type'];
            if (type == 'delta' && decoded['text'] is String) {
              onDelta?.call(decoded['text'] as String);
            } else if (type == 'result') {
              timer?.cancel();
              if (!completer.isCompleted) {
                completer.complete(decoded);
              }
            } else if (type == 'error') {
              final rawCode = decoded['code'] is String
                  ? decoded['code'] as String
                  : 'HELPER_ERROR';
              final rawMessage = decoded['message'] is String
                  ? decoded['message'] as String
                  : 'OpenCode Agent SDK helper failed.';
              fail(
                ExternalAIException(
                  _mapHelperErrorCode(rawCode),
                  sanitizeExternalAIError(
                    rawMessage,
                    secretToRedact: trimmedSecret,
                  ),
                ),
              );
            }
          } catch (_) {
            // Ignore non-JSON stdout noise without leaking secrets.
          }
        },
        onError: (Object error) {
          fail(
            ExternalAIException(
              ExternalAIErrorCode.helperUnavailable,
              sanitizeExternalAIError(
                error.toString(),
                secretToRedact: trimmedSecret,
              ),
            ),
          );
        },
        onDone: () {
          timer?.cancel();
          if (!completer.isCompleted) {
            completer.completeError(
              const ExternalAIException(
                ExternalAIErrorCode.helperUnavailable,
                'Isolated OpenCode helper exited without returning a result. Failing closed.',
              ),
            );
          }
        },
        cancelOnError: true,
      );

      cancelListener = () {
        fail(
          const ExternalAIException(
            ExternalAIErrorCode.cancelled,
            'Request cancelled by user.',
          ),
        );
      };
      cancellationToken?.addListener(cancelListener);

      final result = await completer.future;

      // Allow the helper to finish clean session.delete() / server.close() before exit.
      try {
        await handle.exitCode.timeout(const Duration(seconds: 2));
        exitedCleanly = true;
      } on TimeoutException {
        killOnce();
      }
      return result;
    } on ProcessException {
      throw const ExternalAIException(
        ExternalAIErrorCode.helperUnavailable,
        'Node.js runtime is unavailable for the isolated OpenCode helper. Failing closed.',
      );
    } on ExternalAIException {
      rethrow;
    } catch (e) {
      throw ExternalAIException(
        ExternalAIErrorCode.helperUnavailable,
        sanitizeExternalAIError(
          e.toString(),
          secretToRedact: trimmedSecret,
        ),
      );
    } finally {
      timer?.cancel();
      if (cancelListener != null) {
        cancellationToken?.removeListener(cancelListener);
      }
      unawaited(stdoutSub?.cancel());
      if (!exitedCleanly && handle != null) {
        killOnce();
        try {
          await handle.exitCode.timeout(const Duration(milliseconds: 500));
        } catch (_) {
          // Best-effort wait so Windows releases handles before temp dir deletion.
        }
      }
      try {
        if (isolatedDir.existsSync()) {
          await isolatedDir.delete(recursive: true);
        }
      } catch (_) {
        // Ignore temp cleanup errors.
      }
    }
  }

  ExternalAIErrorCode _mapHelperErrorCode(String rawCode) {
    return switch (rawCode) {
      'OPT_IN_REQUIRED' => ExternalAIErrorCode.optInRequired,
      'MISSING_KEY' => ExternalAIErrorCode.missingApiKey,
      'MISSING_MODEL' => ExternalAIErrorCode.missingModel,
      'MISSING_PROMPT' => ExternalAIErrorCode.missingPrompt,
      'SDK_UNAVAILABLE' => ExternalAIErrorCode.sdkUnavailable,
      'TIMEOUT' => ExternalAIErrorCode.timeout,
      'CANCELLED' => ExternalAIErrorCode.cancelled,
      'UNAUTHORIZED' => ExternalAIErrorCode.unauthorized,
      _ => ExternalAIErrorCode.helperUnavailable,
    };
  }

  List<ExternalAIModelInfo> _parseHelperModels(dynamic rawModels) {
    if (rawModels is! List<dynamic>) {
      return const [];
    }
    final models = <ExternalAIModelInfo>[];
    final seen = <String>{};
    for (final entry in rawModels) {
      String? id;
      if (entry is String) {
        id = entry.trim();
      } else if (entry is Map<String, dynamic> && entry['id'] is String) {
        id = (entry['id'] as String).trim();
      }
      if (id != null && id.isNotEmpty && seen.add(id)) {
        models.add(ExternalAIModelInfo(id: id));
      }
    }
    models.sort((a, b) => a.id.compareTo(b.id));
    return models;
  }
}
