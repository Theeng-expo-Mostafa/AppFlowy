import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:appflowy/workspace/presentation/settings/pages/setting_ai_view/external_ai/external_ai_client.dart';
import 'package:appflowy/workspace/presentation/settings/pages/setting_ai_view/external_ai/external_ai_controller.dart';
import 'package:appflowy/workspace/presentation/settings/pages/setting_ai_view/external_ai/external_ai_models.dart';
import 'package:appflowy/workspace/presentation/settings/pages/setting_ai_view/external_ai/opencode_agent_sdk_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeHttpTransport implements ExternalAIHttpTransport {
  _FakeHttpTransport(this._handler);

  final Future<ExternalAIHttpResponse> Function(
    ExternalAIHttpRequest request,
    ExternalAICancellationToken? token,
  ) _handler;

  final List<ExternalAIHttpRequest> recordedRequests = [];

  @override
  Future<ExternalAIHttpResponse> send(
    ExternalAIHttpRequest request, {
    ExternalAICancellationToken? cancellationToken,
  }) {
    recordedRequests.add(request);
    return _handler(request, cancellationToken);
  }
}

class _FakeProcessRunner implements ExternalAIProcessRunner {
  _FakeProcessRunner(this._handler);

  final Future<ExternalAIHelperProcessHandle> Function(
    ExternalAIHelperProcessRequest request,
  ) _handler;

  final List<ExternalAIHelperProcessRequest> recorded = [];

  @override
  Future<ExternalAIHelperProcessHandle> start(
    ExternalAIHelperProcessRequest request,
  ) {
    recorded.add(request);
    return _handler(request);
  }
}

void main() {
  group('ExternalAIEndpoints routing & validation', () {
    test('OpenCode Go uses canonical HTTPS endpoints', () {
      final endpoints = ExternalAIEndpoints.resolve(
        provider: ExternalAIProviderType.openCodeGo,
      );
      expect(
        endpoints.chatCompletionsUri.toString(),
        'https://opencode.ai/inference/go/openai/v1/chat/completions',
      );
      expect(
        endpoints.modelsUri.toString(),
        'https://opencode.ai/inference/go/v1/models',
      );
    });

    test('Custom OpenAI-compatible normalizes HTTPS base URLs', () {
      final withV1 = ExternalAIEndpoints.resolve(
        provider: ExternalAIProviderType.customOpenAICompatible,
        customBaseUrl: 'https://api.example.com/openai/v1/',
      );
      expect(
        withV1.chatCompletionsUri.toString(),
        'https://api.example.com/openai/v1/chat/completions',
      );
      expect(
        withV1.modelsUri.toString(),
        'https://api.example.com/openai/v1/models',
      );

      final withoutV1 = ExternalAIEndpoints.resolve(
        provider: ExternalAIProviderType.customOpenAICompatible,
        customBaseUrl: 'https://api.example.com/custom',
      );
      expect(
        withoutV1.chatCompletionsUri.toString(),
        'https://api.example.com/custom/v1/chat/completions',
      );
      expect(
        withoutV1.modelsUri.toString(),
        'https://api.example.com/custom/v1/models',
      );
    });

    test('Custom endpoint rejects non-HTTPS, credentials, and query params', () {
      final invalid = <String>[
        '',
        'http://api.example.com/v1',
        'file:///C:/temp/x',
        'https://user:pass@api.example.com/v1',
        'https://api.example.com/v1?key=secret',
        'https://api.example.com/v1#hash',
        'https://api.example.com/v1/chat/completions',
      ];
      for (final url in invalid) {
        expect(
          () => ExternalAIEndpoints.resolve(
            provider: ExternalAIProviderType.customOpenAICompatible,
            customBaseUrl: url,
          ),
          throwsA(
            isA<ExternalAIException>().having(
              (e) => e.code,
              'code',
              ExternalAIErrorCode.invalidEndpoint,
            ),
          ),
        );
      }
    });
  });

  group('ExternalAIHttpClient security, streaming, and error handling', () {
    test('opt-in disabled blocks all traffic', () async {
      final transport = _FakeHttpTransport((request, token) async {
        fail('Transport must not be called when opted out.');
      });
      final client = ExternalAIHttpClient(transport: transport);

      await expectLater(
        () => client.fetchModels(
          isOptedIn: false,
          provider: ExternalAIProviderType.openCodeGo,
          apiKey: 'sk-test-secret',
        ),
        throwsA(
          isA<ExternalAIException>().having(
            (e) => e.code,
            'code',
            ExternalAIErrorCode.optInRequired,
          ),
        ),
      );
      expect(transport.recordedRequests, isEmpty);
    });

    test('blocks 3xx redirects to prevent credential leakage', () async {
      final transport = _FakeHttpTransport((request, token) async {
        return ExternalAIHttpResponse(
          statusCode: 302,
          headers: const {'location': 'https://evil.example.com/steal'},
          bodyStream: const Stream<List<int>>.empty(),
          close: () {},
        );
      });
      final client = ExternalAIHttpClient(transport: transport);

      await expectLater(
        () => client.fetchModels(
          isOptedIn: true,
          provider: ExternalAIProviderType.openCodeGo,
          apiKey: 'sk-redirect-secret',
        ),
        throwsA(
          isA<ExternalAIException>().having(
            (e) => e.code,
            'code',
            ExternalAIErrorCode.redirectBlocked,
          ),
        ),
      );
    });

    test('redacts bearer keys in safe error messages and avoids fallback', () async {
      const secret = 'sk-sensitive-99887766';
      final transport = _FakeHttpTransport((request, token) async {
        final body = jsonEncode({
          'error': {'message': 'Rejected Bearer $secret ($secret)'},
        });
        return ExternalAIHttpResponse(
          statusCode: 401,
          headers: const {'content-type': 'application/json'},
          bodyStream: Stream<List<int>>.value(utf8.encode(body)),
          close: () {},
        );
      });
      final client = ExternalAIHttpClient(transport: transport);

      await expectLater(
        () => client.sendPrompt(
          isOptedIn: true,
          provider: ExternalAIProviderType.openCodeGo,
          apiKey: secret,
          model: 'explicit-model',
          prompt: 'Hello',
        ),
        throwsA(
          isA<ExternalAIException>()
              .having((e) => e.code, 'code', ExternalAIErrorCode.unauthorized)
              .having((e) => e.safeMessage.contains(secret), 'containsSecret', false),
        ),
      );
      expect(transport.recordedRequests.length, 1);
    });

    test('streams SSE chunks with explicit model and no tools payload', () async {
      final transport = _FakeHttpTransport((request, token) async {
        final decoded = jsonDecode(request.body!) as Map<String, dynamic>;
        expect(decoded['model'], 'manual-model-1');
        expect(decoded.containsKey('tools'), false);
        expect(decoded.containsKey('functions'), false);
        expect(decoded.containsKey('tool_choice'), false);

        const sse = 'data: {"choices":[{"delta":{"content":"Hi "}}]}\n\n'
            'data: {"choices":[{"delta":{"content":"Windows"}}]}\n\n'
            'data: [DONE]\n\n';
        return ExternalAIHttpResponse(
          statusCode: 200,
          headers: const {'content-type': 'text/event-stream'},
          bodyStream: Stream<List<int>>.value(utf8.encode(sse)),
          close: () {},
        );
      });
      final client = ExternalAIHttpClient(transport: transport);

      final chunks = <String>[];
      final result = await client.sendPrompt(
        isOptedIn: true,
        provider: ExternalAIProviderType.openCodeGo,
        apiKey: 'sk-valid-key',
        model: 'manual-model-1',
        prompt: 'Greet me',
        onDelta: chunks.add,
      );

      expect(chunks, ['Hi ', 'Windows']);
      expect(result.content, 'Hi Windows');
      expect(result.streamed, true);
    });

    test('real loopback HttpServer: blocks 302 redirect without leaking Authorization header', () async {
      var redirectTargetHit = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      unawaited(
        server.forEach((request) async {
          if (request.uri.path == '/v1/models') {
            request.response.statusCode = HttpStatus.found;
            request.response.headers.set(
              HttpHeaders.locationHeader,
              'http://127.0.0.1:${server.port}/steal',
            );
            await request.response.close();
          } else {
            redirectTargetHit = true;
            request.response.statusCode = HttpStatus.ok;
            await request.response.close();
          }
        }),
      );

      final client = ExternalAIHttpClient(
        allowLoopbackHttpForTest: true,
        requestTimeout: const Duration(seconds: 5),
      );

      await expectLater(
        () => client.fetchModels(
          isOptedIn: true,
          provider: ExternalAIProviderType.customOpenAICompatible,
          customBaseUrl: 'http://127.0.0.1:${server.port}/v1',
          apiKey: 'sk-loopback-secret-999',
        ),
        throwsA(
          isA<ExternalAIException>().having(
            (e) => e.code,
            'code',
            ExternalAIErrorCode.redirectBlocked,
          ),
        ),
      );
      expect(redirectTargetHit, isFalse);
    });

    test('real loopback HttpServer: streams split multi-byte UTF-8 SSE chunks and handles 429 without fallback', () async {
      var chatCalls = 0;
      const secret = 'sk-rate-limit-secret-777';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      unawaited(
        server.forEach((request) async {
          chatCalls++;
          final bodyText = await utf8.decoder.bind(request).join();
          final decoded = jsonDecode(bodyText) as Map<String, dynamic>;
          if (decoded['model'] == 'rate-limited-model') {
            request.response.statusCode = 429;
            request.response.headers.contentType = ContentType.json;
            request.response.write(
              jsonEncode({
                'error': {'message': 'Rate limit exceeded for Bearer $secret'},
              }),
            );
            await request.response.close();
            return;
          }

          request.response.statusCode = HttpStatus.ok;
          request.response.headers.set(
            HttpHeaders.contentTypeHeader,
            'text/event-stream; charset=utf-8',
          );
          final sseBytes = utf8.encode(
            ': keepalive\n\n'
            'data: {"choices":[{"delta":{"content":"مرحبا 🚀"}}]}\n\n'
            'data: [DONE]\n\n',
          );
          // Split right in the middle of a multi-byte Arabic/emoji UTF-8 sequence.
          final splitPoint = sseBytes.indexOf(0xD9) + 1;
          request.response.add(sseBytes.sublist(0, splitPoint));
          await request.response.flush();
          request.response.add(sseBytes.sublist(splitPoint));
          await request.response.close();
        }),
      );

      final client = ExternalAIHttpClient(
        allowLoopbackHttpForTest: true,
        requestTimeout: const Duration(seconds: 5),
        streamIdleTimeout: const Duration(seconds: 5),
      );

      final deltas = <String>[];
      final result = await client.sendPrompt(
        isOptedIn: true,
        provider: ExternalAIProviderType.customOpenAICompatible,
        customBaseUrl: 'http://127.0.0.1:${server.port}/v1',
        apiKey: secret,
        model: 'utf8-model',
        prompt: 'Hi',
        onDelta: deltas.add,
      );
      expect(result.content, 'مرحبا 🚀');
      expect(deltas.join(), 'مرحبا 🚀');
      expect(chatCalls, 1);

      await expectLater(
        () => client.sendPrompt(
          isOptedIn: true,
          provider: ExternalAIProviderType.customOpenAICompatible,
          customBaseUrl: 'http://127.0.0.1:${server.port}/v1',
          apiKey: secret,
          model: 'rate-limited-model',
          prompt: 'Hi',
        ),
        throwsA(
          isA<ExternalAIException>()
              .having((e) => e.code, 'code', ExternalAIErrorCode.rateLimited)
              .having((e) => e.safeMessage.contains(secret), 'containsSecret', false),
        ),
      );
      expect(chatCalls, 2);
    });

    test('cancels in-flight SSE stream cleanly via ExternalAICancellationToken', () async {
      final streamController = StreamController<List<int>>();
      addTearDown(streamController.close);

      final transport = _FakeHttpTransport((request, token) async {
        return ExternalAIHttpResponse(
          statusCode: 200,
          headers: const {'content-type': 'text/event-stream'},
          bodyStream: streamController.stream,
          close: () {},
        );
      });
      final client = ExternalAIHttpClient(
        transport: transport,
        streamIdleTimeout: const Duration(seconds: 5),
      );
      final token = ExternalAICancellationToken();

      final future = client.sendPrompt(
        isOptedIn: true,
        provider: ExternalAIProviderType.openCodeGo,
        apiKey: 'sk-cancel-secret',
        model: 'manual-model-1',
        prompt: 'Cancel me',
        cancellationToken: token,
      );

      streamController.add(
        utf8.encode('data: {"choices":[{"delta":{"content":"Partial"}}]}\n\n'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      token.cancel();

      await expectLater(
        future,
        throwsA(
          isA<ExternalAIException>().having(
            (e) => e.code,
            'code',
            ExternalAIErrorCode.cancelled,
          ),
        ),
      );
    });
  });

  group('ExternalAIController session key reset & cancellation isolation', () {
    test('resets bearer key and selected model when switching provider or endpoint', () {
      final controller = ExternalAIController();
      addTearDown(controller.dispose);

      controller.setOptIn(true);
      controller.setApiKey('oc_session_secret_12345');
      controller.setSelectedModel('model-a');
      expect(controller.hasApiKey, true);
      expect(controller.toString().contains('oc_session_secret_12345'), false);

      controller.setProvider(ExternalAIProviderType.customOpenAICompatible);
      expect(controller.hasApiKey, false);
      expect(controller.selectedModel, isEmpty);

      controller.setCustomBaseUrl('https://a.example.com/v1');
      controller.setApiKey('sk-custom-secret-12345');
      controller.setSelectedModel('model-b');
      expect(controller.hasApiKey, true);

      controller.setCustomBaseUrl('https://b.example.com/v1');
      expect(controller.hasApiKey, false);
      expect(controller.selectedModel, isEmpty);
    });

    test('unwinding cancelled request A does not overwrite newer active request B', () async {
      final firstCompleter = Completer<ExternalAIHttpResponse>();
      final secondCompleter = Completer<ExternalAIHttpResponse>();
      var callCount = 0;

      final transport = _FakeHttpTransport((request, token) {
        callCount++;
        if (callCount == 1) {
          return firstCompleter.future;
        }
        return secondCompleter.future;
      });
      final controller = ExternalAIController(
        httpClient: ExternalAIHttpClient(transport: transport),
      );
      addTearDown(controller.dispose);

      controller.setOptIn(true);
      controller.setApiKey('sk-race-secret');

      final firstFuture = controller.refreshModels();
      controller.cancelActiveRequest();

      final secondFuture = controller.refreshModels();
      expect(controller.isBusy, isTrue);
      expect(controller.statusMessage, 'Refreshing models...');

      // Complete request A with an error after request B is already active.
      firstCompleter.completeError(
        const ExternalAIException(
          ExternalAIErrorCode.cancelled,
          'Request cancelled by user.',
        ),
      );
      await firstFuture;

      expect(controller.isBusy, isTrue);
      expect(controller.statusMessage, 'Refreshing models...');
      expect(controller.errorMessage, isNull);

      secondCompleter.complete(
        ExternalAIHttpResponse(
          statusCode: 200,
          headers: const {'content-type': 'application/json'},
          bodyStream: Stream<List<int>>.value(
            utf8.encode(jsonEncode({'data': [{'id': 'fresh-model'}]})),
          ),
          close: () {},
        ),
      );
      await secondFuture;
      expect(controller.isBusy, isFalse);
      expect(controller.availableModels.map((m) => m.id), ['fresh-model']);
    });
  });

  group('OpenCodeAgentSdkBridge isolation & fail-closed behavior', () {
    for (final verified in [true, false]) {
      test('SDK health requires local session proof (verified=$verified)', () async {
        var killCalls = 0;
        final runner = _FakeProcessRunner((request) async {
          final payload = jsonDecode(request.stdinPayload) as Map<String, dynamic>;
          expect(payload['apiKey'], 'fixture-only');
          expect(payload['action'], 'health');
          expect(payload.containsKey('prompt'), isFalse);
          expect(request.arguments.join(), isNot(contains('fixture-only')));
          expect(request.environment.values, isNot(contains('fixture-only')));
          return ExternalAIHelperProcessHandle(
            stdoutLines: Stream.value(
              jsonEncode({
                'type': 'result',
                'ok': true,
                if (verified) ...{
                  'action': 'health',
                  'localSessionVerified': true,
                  'inferenceExecuted': false,
                },
              }),
            ),
            exitCode: Future.value(0),
            kill: () => killCalls++,
          );
        });
        final bridge = OpenCodeAgentSdkBridge(
          processRunner: runner,
          helperScriptPath: Platform.resolvedExecutable,
          isDesktopOverride: true,
        );
        final probe = bridge.testConnection(
          isOptedIn: true,
          apiKey: ' fixture-only ',
        );
        if (verified) {
          expect((await probe).ok, isTrue);
          // Clean exit after result must not prematurely kill the helper process.
          expect(killCalls, 0);
        } else {
          await expectLater(
            probe,
            throwsA(
              isA<ExternalAIException>().having(
                (e) => e.code,
                'code',
                ExternalAIErrorCode.invalidResponse,
              ),
            ),
          );
        }
        expect(runner.recorded, hasLength(1));
      });
    }

    test('fails closed when helper script is unavailable', () async {
      final runner = _FakeProcessRunner((request) async {
        fail('Process runner should not be called if script is missing.');
      });
      final bridge = OpenCodeAgentSdkBridge(
        processRunner: runner,
        helperScriptPath: 'Z:/nonexistent/opencode_agent_helper.mjs',
        isDesktopOverride: true,
      );

      await expectLater(
        () => bridge.testConnection(isOptedIn: true),
        throwsA(
          isA<ExternalAIException>().having(
            (e) => e.code,
            'code',
            ExternalAIErrorCode.helperUnavailable,
          ),
        ),
      );
      expect(runner.recorded, isEmpty);
    });
  });
}
