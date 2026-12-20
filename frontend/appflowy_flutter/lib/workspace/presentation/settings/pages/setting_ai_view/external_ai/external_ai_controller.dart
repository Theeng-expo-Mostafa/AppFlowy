import 'package:flutter/foundation.dart';

import 'external_ai_client.dart';
import 'external_ai_models.dart';
import 'opencode_agent_sdk_bridge.dart';

enum ExternalAIActivity {
  idle,
  testingConnection,
  refreshingModels,
  sendingPrompt,
}

class ExternalAIController extends ChangeNotifier {
  ExternalAIController({
    ExternalAIHttpClient? httpClient,
    OpenCodeAgentSdkBridge? sdkBridge,
  })  : _httpClient = httpClient ?? const ExternalAIHttpClient(),
        _sdkBridge = sdkBridge ?? OpenCodeAgentSdkBridge();

  final ExternalAIHttpClient _httpClient;
  final OpenCodeAgentSdkBridge _sdkBridge;

  bool _isOptedIn = false;
  ExternalAIProviderType _provider = ExternalAIProviderType.openCodeGo;
  String _customBaseUrl = '';
  // Session-only secret: never persisted, never logged, cleared on switch/dispose.
  String _apiKey = '';
  int _credentialResetEpoch = 0;

  String _selectedModel = '';
  List<ExternalAIModelInfo> _availableModels = const [];
  bool _streamEnabled = true;

  ExternalAIActivity _activity = ExternalAIActivity.idle;
  String? _statusMessage;
  String? _errorMessage;
  String _responseText = '';
  ExternalAICancellationToken? _activeCancellationToken;
  bool _disposed = false;

  bool get isOptedIn => _isOptedIn;
  ExternalAIProviderType get provider => _provider;
  String get customBaseUrl => _customBaseUrl;
  bool get hasApiKey => _apiKey.trim().isNotEmpty;
  int get credentialResetEpoch => _credentialResetEpoch;
  String get selectedModel => _selectedModel;
  List<ExternalAIModelInfo> get availableModels =>
      List<ExternalAIModelInfo>.unmodifiable(_availableModels);
  bool get streamEnabled => _streamEnabled;
  ExternalAIActivity get activity => _activity;
  bool get isBusy => _activity != ExternalAIActivity.idle;
  String? get statusMessage => _statusMessage;
  String? get errorMessage => _errorMessage;
  String get responseText => _responseText;

  void setOptIn(bool enabled) {
    if (_isOptedIn == enabled) {
      return;
    }
    _isOptedIn = enabled;
    if (!enabled) {
      cancelActiveRequest();
      _clearSessionApiKey();
      _statusMessage = 'External AI disabled. No requests will be sent.';
      _errorMessage = null;
    } else {
      _statusMessage =
          'External AI enabled for this session. Traffic is sent only when you trigger an action.';
      _errorMessage = null;
    }
    _safeNotify();
  }

  void setProvider(ExternalAIProviderType nextProvider) {
    if (_provider == nextProvider) {
      return;
    }
    cancelActiveRequest();
    final hadKey = hasApiKey;
    _provider = nextProvider;
    _clearSessionApiKey();
    _availableModels = const [];
    _errorMessage = null;
    _statusMessage = hadKey
        ? 'Provider switched to ${nextProvider.displayName}. Session bearer key was cleared.'
        : 'Provider switched to ${nextProvider.displayName}.';
    _safeNotify();
  }

  void setCustomBaseUrl(String nextBaseUrl) {
    if (_customBaseUrl == nextBaseUrl) {
      return;
    }
    cancelActiveRequest();
    final hadKey = hasApiKey;
    _customBaseUrl = nextBaseUrl;
    _clearSessionApiKey();
    _availableModels = const [];
    _errorMessage = null;
    if (hadKey) {
      _statusMessage =
          'Custom endpoint changed. Session bearer key was cleared to prevent key leakage.';
    }
    _safeNotify();
  }

  void setApiKey(String value) {
    if (_apiKey == value) {
      return;
    }
    _apiKey = value;
    _errorMessage = null;
    _safeNotify();
  }

  void clearApiKey() {
    if (!hasApiKey && _apiKey.isEmpty) {
      return;
    }
    _clearSessionApiKey();
    _statusMessage = 'Session bearer key cleared.';
    _errorMessage = null;
    _safeNotify();
  }

  void setSelectedModel(String modelId) {
    if (_selectedModel == modelId) {
      return;
    }
    _selectedModel = modelId;
    _errorMessage = null;
    _safeNotify();
  }

  void setStreamEnabled(bool enabled) {
    if (_streamEnabled == enabled) {
      return;
    }
    _streamEnabled = enabled;
    _safeNotify();
  }

  void clearResponse() {
    _responseText = '';
    _errorMessage = null;
    _safeNotify();
  }

  void cancelActiveRequest() {
    final token = _activeCancellationToken;
    if (token != null && !token.isCancelled) {
      token.cancel();
    }
    _activeCancellationToken = null;
    if (_activity != ExternalAIActivity.idle) {
      _activity = ExternalAIActivity.idle;
      _statusMessage = 'Request cancelled.';
      _safeNotify();
    }
  }

  Future<void> testConnection() async {
    if (!_ensureCanStart(ExternalAIActivity.testingConnection)) {
      return;
    }
    final token = _startActivity(
      ExternalAIActivity.testingConnection,
      status: 'Testing connection...',
    );

    try {
      final result = switch (_provider) {
        ExternalAIProviderType.openCodeGo ||
        ExternalAIProviderType.customOpenAICompatible =>
          await _httpClient.testConnection(
            isOptedIn: _isOptedIn,
            provider: _provider,
            apiKey: _apiKey,
            customBaseUrl: _customBaseUrl,
            cancellationToken: token,
          ),
        ExternalAIProviderType.openCodeAgentSdk =>
          await _sdkBridge.testConnection(
            isOptedIn: _isOptedIn,
            apiKey: _apiKey,
            cancellationToken: token,
          ),
      };

      if (token.isCancelled || _disposed) {
        return;
      }
      if (result.models.isNotEmpty) {
        _availableModels = result.models;
      }
      _statusMessage = result.message;
      _errorMessage = null;
    } on ExternalAIException catch (e) {
      _handleException(e, token);
    } catch (e) {
      _handleUnexpectedError(e, token);
    } finally {
      _finishActivity(token);
    }
  }

  Future<void> refreshModels() async {
    if (!_ensureCanStart(ExternalAIActivity.refreshingModels)) {
      return;
    }
    final token = _startActivity(
      ExternalAIActivity.refreshingModels,
      status: 'Refreshing models...',
    );

    try {
      final models = switch (_provider) {
        ExternalAIProviderType.openCodeGo ||
        ExternalAIProviderType.customOpenAICompatible =>
          await _httpClient.fetchModels(
            isOptedIn: _isOptedIn,
            provider: _provider,
            apiKey: _apiKey,
            customBaseUrl: _customBaseUrl,
            cancellationToken: token,
          ),
        ExternalAIProviderType.openCodeAgentSdk => await _sdkBridge.fetchModels(
            isOptedIn: _isOptedIn,
            apiKey: _apiKey,
            cancellationToken: token,
          ),
      };

      if (token.isCancelled || _disposed) {
        return;
      }
      _availableModels = models;
      _statusMessage = models.isEmpty
          ? 'No models returned. Enter a model ID manually.'
          : 'Loaded ${models.length} models. Select a model manually.';
      _errorMessage = null;
    } on ExternalAIException catch (e) {
      _handleException(e, token);
    } catch (e) {
      _handleUnexpectedError(e, token);
    } finally {
      _finishActivity(token);
    }
  }

  Future<void> sendPrompt(String prompt) async {
    if (!_ensureCanStart(ExternalAIActivity.sendingPrompt)) {
      return;
    }
    final token = _startActivity(
      ExternalAIActivity.sendingPrompt,
      status: _streamEnabled ? 'Streaming response...' : 'Waiting for response...',
    );
    _responseText = '';
    _safeNotify();

    try {
      final result = switch (_provider) {
        ExternalAIProviderType.openCodeGo ||
        ExternalAIProviderType.customOpenAICompatible =>
          await _httpClient.sendPrompt(
            isOptedIn: _isOptedIn,
            provider: _provider,
            apiKey: _apiKey,
            model: _selectedModel,
            prompt: prompt,
            customBaseUrl: _customBaseUrl,
            stream: _streamEnabled,
            cancellationToken: token,
            onDelta: (delta) {
              if (token.isCancelled || _disposed) {
                return;
              }
              _responseText += delta;
              _safeNotify();
            },
          ),
        ExternalAIProviderType.openCodeAgentSdk => await _sdkBridge.sendPrompt(
            isOptedIn: _isOptedIn,
            model: _selectedModel,
            prompt: prompt,
            apiKey: _apiKey,
            stream: _streamEnabled,
            cancellationToken: token,
            onDelta: (delta) {
              if (token.isCancelled || _disposed) {
                return;
              }
              _responseText += delta;
              _safeNotify();
            },
          ),
      };

      if (token.isCancelled || _disposed) {
        return;
      }
      if (_responseText.isEmpty && result.content.isNotEmpty) {
        _responseText = result.content;
      }
      _statusMessage = result.streamed
          ? 'Completed (streamed) with ${result.model}.'
          : 'Completed with ${result.model}.';
      _errorMessage = null;
    } on ExternalAIException catch (e) {
      _handleException(e, token);
    } catch (e) {
      _handleUnexpectedError(e, token);
    } finally {
      _finishActivity(token);
    }
  }

  bool _ensureCanStart(ExternalAIActivity nextActivity) {
    if (!_isOptedIn) {
      _errorMessage = 'Enable External AI opt-in first. No automatic requests are sent.';
      _safeNotify();
      return false;
    }
    if (isBusy) {
      _errorMessage = 'Another External AI request is already running. Cancel it first.';
      _safeNotify();
      return false;
    }
    return nextActivity != ExternalAIActivity.idle;
  }

  ExternalAICancellationToken _startActivity(
    ExternalAIActivity activity, {
    required String status,
  }) {
    final token = ExternalAICancellationToken();
    _activeCancellationToken = token;
    _activity = activity;
    _statusMessage = status;
    _errorMessage = null;
    _safeNotify();
    return token;
  }

  void _handleException(
    ExternalAIException exception,
    ExternalAICancellationToken token,
  ) {
    if (_disposed) {
      return;
    }
    if (exception.code == ExternalAIErrorCode.cancelled || token.isCancelled) {
      _statusMessage = 'Request cancelled.';
      _errorMessage = null;
      return;
    }
    _errorMessage = sanitizeExternalAIError(
      exception.safeMessage,
      secretToRedact: _apiKey,
    );
    _statusMessage = null;
  }

  void _handleUnexpectedError(
    Object error,
    ExternalAICancellationToken token,
  ) {
    if (_disposed || token.isCancelled) {
      return;
    }
    _errorMessage = sanitizeExternalAIError(
      error.toString(),
      secretToRedact: _apiKey,
    );
    _statusMessage = null;
  }

  void _finishActivity(ExternalAICancellationToken token) {
    if (identical(_activeCancellationToken, token)) {
      _activeCancellationToken = null;
      _activity = ExternalAIActivity.idle;
      _safeNotify();
    }
  }

  void _clearSessionApiKey() {
    _apiKey = '';
    _credentialResetEpoch++;
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _activeCancellationToken?.cancel();
    _activeCancellationToken = null;
    _apiKey = '';
    super.dispose();
  }

  @override
  String toString() {
    return 'ExternalAIController(optedIn=$_isOptedIn, provider=${_provider.id}, '
        'model=$_selectedModel, hasKey=$hasApiKey)';
  }
}
