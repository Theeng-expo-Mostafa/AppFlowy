import 'dart:async';

import 'package:appflowy/workspace/presentation/widgets/toggle/toggle.dart';
import 'package:appflowy_ui/appflowy_ui.dart';
import 'package:expandable/expandable.dart';
import 'package:flowy_infra_ui/flowy_infra_ui.dart';
import 'package:flutter/material.dart';

import 'external_ai_controller.dart';
import 'external_ai_models.dart';

class ExternalAISetting extends StatefulWidget {
  const ExternalAISetting({
    super.key,
    this.controller,
  });

  final ExternalAIController? controller;

  @override
  State<ExternalAISetting> createState() => _ExternalAISettingState();
}

class _ExternalAISettingState extends State<ExternalAISetting> {
  late ExternalAIController _controller;
  late bool _ownsController;
  late final ExpandableController _expandableController;
  final TextEditingController _customUrlController = TextEditingController();
  final TextEditingController _apiKeyController = TextEditingController();
  final TextEditingController _modelController = TextEditingController();
  final TextEditingController _promptController = TextEditingController();

  int _lastCredentialEpoch = 0;

  @override
  void initState() {
    super.initState();
    _ownsController = widget.controller == null;
    _controller = widget.controller ?? ExternalAIController();
    _expandableController = ExpandableController(
      initialExpanded: _controller.isOptedIn,
    );
    _lastCredentialEpoch = _controller.credentialResetEpoch;
    _syncControllersFromState();
    _controller.addListener(_onControllerChanged);
  }

  @override
  void didUpdateWidget(covariant ExternalAISetting oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller != oldWidget.controller) {
      _controller.removeListener(_onControllerChanged);
      if (_ownsController) {
        _controller.dispose();
      }
      _ownsController = widget.controller == null;
      _controller = widget.controller ?? ExternalAIController();
      _lastCredentialEpoch = _controller.credentialResetEpoch;
      _apiKeyController.clear();
      _syncControllersFromState();
      _controller.addListener(_onControllerChanged);
    }
  }

  void _syncControllersFromState() {
    if (_expandableController.value != _controller.isOptedIn) {
      _expandableController.value = _controller.isOptedIn;
    }
    if (_customUrlController.text != _controller.customBaseUrl) {
      _customUrlController.value = TextEditingValue(
        text: _controller.customBaseUrl,
        selection: TextSelection.collapsed(
          offset: _controller.customBaseUrl.length,
        ),
      );
    }
    if (_modelController.text != _controller.selectedModel) {
      _modelController.value = TextEditingValue(
        text: _controller.selectedModel,
        selection: TextSelection.collapsed(
          offset: _controller.selectedModel.length,
        ),
      );
    }
  }

  void _onControllerChanged() {
    if (_lastCredentialEpoch != _controller.credentialResetEpoch) {
      _lastCredentialEpoch = _controller.credentialResetEpoch;
      if (_apiKeyController.text.isNotEmpty) {
        _apiKeyController.clear();
      }
    }
    _syncControllersFromState();
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    _expandableController.dispose();
    _customUrlController.dispose();
    _apiKeyController.clear();
    _apiKeyController.dispose();
    _modelController.dispose();
    _promptController.dispose();
    if (_ownsController) {
      _controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        return Semantics(
          container: true,
          label: 'External AI Settings',
          child: FocusTraversalGroup(
            child: ExpandablePanel(
              controller: _expandableController,
              theme: const ExpandableThemeData(
                tapBodyToCollapse: false,
                hasIcon: false,
                tapBodyToExpand: false,
                tapHeaderToExpand: false,
              ),
              header: _ExternalAIHeader(
                isOptedIn: _controller.isOptedIn,
                onOptInChanged: _controller.setOptIn,
              ),
              collapsed: const SizedBox.shrink(),
              expanded: Padding(
                padding: const EdgeInsets.only(top: 12),
                child: _ExternalAIPanelBody(
                  controller: _controller,
                  customUrlController: _customUrlController,
                  apiKeyController: _apiKeyController,
                  modelController: _modelController,
                  promptController: _promptController,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ExternalAIHeader extends StatelessWidget {
  const _ExternalAIHeader({
    required this.isOptedIn,
    required this.onOptInChanged,
  });

  final bool isOptedIn;
  final ValueChanged<bool> onOptInChanged;

  @override
  Widget build(BuildContext context) {
    final theme = AppFlowyTheme.of(context);

    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'External AI (Opt-In)',
                style: theme.textStyle.body.enhanced(
                  color: theme.textColorScheme.primary,
                ),
              ),
              const VSpace(4),
              const FlowyText(
                'Separate from Local AI (Ollama). Disabled by default with zero automatic traffic. '
                'Bearer keys stay masked in memory only and reset when changing provider or endpoint.',
                maxLines: 3,
                fontSize: 12,
              ),
            ],
          ),
        ),
        const HSpace(8),
        Semantics(
          toggled: isOptedIn,
          label: 'Enable External AI opt-in',
          hint: 'Allows manual external AI requests when triggered',
          child: Toggle(
            key: const Key('external_ai_opt_in_toggle'),
            value: isOptedIn,
            onChanged: onOptInChanged,
          ),
        ),
      ],
    );
  }
}

class _ExternalAIPanelBody extends StatelessWidget {
  const _ExternalAIPanelBody({
    required this.controller,
    required this.customUrlController,
    required this.apiKeyController,
    required this.modelController,
    required this.promptController,
  });

  final ExternalAIController controller;
  final TextEditingController customUrlController;
  final TextEditingController apiKeyController;
  final TextEditingController modelController;
  final TextEditingController promptController;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final availableModels = controller.availableModels;
    final selectedInDropdown = controller.selectedModelInDropdown;

    return Container(
      key: const Key('external_ai_panel_body'),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest,
        borderRadius: const BorderRadius.all(Radius.circular(8.0)),
      ),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildProviderSection(context),
          const VSpace(10),
          if (controller.showOpenCodeGoEndpointInfo)
            _buildReadOnlyEndpointSummary(context)
          else if (controller.showCustomEndpointField)
            _buildCustomEndpointField(context)
          else
            _buildOpenCodeSdkNotice(context),
          const VSpace(10),
          _buildBearerKeySection(context),
          const VSpace(10),
          _buildModelPickerSection(
            context,
            availableModels: availableModels,
            selectedInDropdown: selectedInDropdown,
          ),
          const VSpace(10),
          _buildConnectionAndStreamRow(context),
          const VSpace(12),
          const Divider(height: 1),
          const VSpace(12),
          _buildPromptSection(context),
          if (controller.statusMessage != null ||
              controller.errorMessage != null) ...[
            const VSpace(10),
            _buildStatusBanner(context),
          ],
          if (controller.responseText.isNotEmpty) ...[
            const VSpace(10),
            _buildResponseBox(context),
          ],
        ],
      ),
    );
  }

  Widget _buildProviderSection(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const FlowyText.medium(
          'Provider',
          fontSize: 12,
          figmaLineHeight: 16,
        ),
        const VSpace(4),
        Semantics(
          label: 'External AI provider selector',
          child: DropdownButtonFormField<ExternalAIProviderType>(
            key: const Key('external_ai_provider_dropdown'),
            value: controller.provider,
            isExpanded: true,
            decoration: const InputDecoration(
              isDense: true,
              border: OutlineInputBorder(),
              contentPadding: EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 8,
              ),
            ),
            items: ExternalAIProviderType.values
                .map(
                  (provider) => DropdownMenuItem<ExternalAIProviderType>(
                    value: provider,
                    child: Text(
                      provider.displayName,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                )
                .toList(),
            onChanged: controller.isBusy
                ? null
                : (value) {
                    if (value != null) {
                      controller.setProvider(value);
                    }
                  },
          ),
        ),
      ],
    );
  }

  Widget _buildReadOnlyEndpointSummary(BuildContext context) {
    final textStyle = Theme.of(context).textTheme.bodySmall;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: const BorderRadius.all(Radius.circular(6)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              controller.openCodeGoChatEndpointText,
              style: textStyle,
            ),
            const VSpace(2),
            Text(
              controller.openCodeGoModelsEndpointText,
              style: textStyle,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCustomEndpointField(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const FlowyText.medium(
          'Custom OpenAI-Compatible HTTPS Base URL',
          fontSize: 12,
          figmaLineHeight: 16,
        ),
        const VSpace(4),
        Semantics(
          label: 'Custom HTTPS base URL',
          child: TextField(
            key: const Key('external_ai_custom_url_field'),
            controller: customUrlController,
            enabled: !controller.isBusy,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(
              isDense: true,
              border: OutlineInputBorder(),
              hintText: 'https://api.example.com/v1',
              helperText:
                  'HTTPS only. Redirects are blocked. Editing resets the session key.',
              contentPadding: EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 10,
              ),
            ),
            onChanged: controller.setCustomBaseUrl,
          ),
        ),
      ],
    );
  }

  Widget _buildOpenCodeSdkNotice(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: const BorderRadius.all(Radius.circular(6)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Text(
          'Runs an isolated on-demand local stdio helper using @opencode-ai/sdk '
          'with an explicit model, no tools, no workspace access, and no fallback. '
          'Fails closed if Node.js or the SDK is unavailable.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ),
    );
  }

  Widget _buildBearerKeySection(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FlowyText.medium(
          controller.bearerKeyLabel,
          fontSize: 12,
          figmaLineHeight: 16,
        ),
        const VSpace(4),
        Row(
          children: [
            Expanded(
              child: Semantics(
                label: 'Session bearer key',
                obscured: true,
                child: TextField(
                  key: const Key('external_ai_bearer_key_field'),
                  controller: apiKeyController,
                  enabled: !controller.isBusy,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    isDense: true,
                    border: OutlineInputBorder(),
                    hintText: 'Enter session bearer key (never saved or logged)',
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 10,
                    ),
                  ),
                  onChanged: controller.setApiKey,
                ),
              ),
            ),
            const HSpace(8),
            OutlinedButton(
              key: const Key('external_ai_clear_key_button'),
              onPressed: controller.hasApiKey && !controller.isBusy
                  ? controller.clearApiKey
                  : null,
              child: const Text('Clear Key'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildModelPickerSection(
    BuildContext context, {
    required List<ExternalAIModelInfo> availableModels,
    required String? selectedInDropdown,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const FlowyText.medium(
          'Manual Model Picker (Explicit Model ID, No Paid Fallback)',
          fontSize: 12,
          figmaLineHeight: 16,
        ),
        const VSpace(4),
        Row(
          children: [
            Expanded(
              child: Semantics(
                label: 'Manual model ID',
                child: TextField(
                  key: const Key('external_ai_model_field'),
                  controller: modelController,
                  enabled: !controller.isBusy,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    isDense: true,
                    border: OutlineInputBorder(),
                    hintText: 'Enter explicit model ID or pick after Refresh Models',
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 10,
                    ),
                  ),
                  onChanged: controller.setSelectedModel,
                ),
              ),
            ),
            const HSpace(8),
            OutlinedButton(
              key: const Key('external_ai_refresh_models_button'),
              onPressed: controller.isBusy ? null : controller.refreshModels,
              child: const Text('Refresh Models'),
            ),
          ],
        ),
        if (availableModels.isNotEmpty) ...[
          const VSpace(8),
          Semantics(
            label: 'Refreshed models list',
            child: DropdownButtonFormField<String>(
              key: const Key('external_ai_models_dropdown'),
              value: selectedInDropdown,
              isExpanded: true,
              hint: Text('Select from ${availableModels.length} refreshed models'),
              decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
              ),
              items: availableModels
                  .map(
                    (model) => DropdownMenuItem<String>(
                      value: model.id,
                      child: Text(
                        model.id,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  )
                  .toList(),
              onChanged: controller.isBusy
                  ? null
                  : (value) {
                      if (value != null) {
                        controller.setSelectedModel(value);
                      }
                    },
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildConnectionAndStreamRow(BuildContext context) {
    return Wrap(
      spacing: 12,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        OutlinedButton(
          key: const Key('external_ai_test_connection_button'),
          onPressed: controller.isBusy ? null : controller.testConnection,
          child: Text(controller.primaryTestActionLabel),
        ),
        Semantics(
          toggled: controller.streamEnabled,
          label: 'Stream responses when supported',
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Checkbox(
                key: const Key('external_ai_stream_checkbox'),
                value: controller.streamEnabled,
                onChanged: controller.isBusy
                    ? null
                    : (value) {
                        if (value != null) {
                          controller.setStreamEnabled(value);
                        }
                      },
              ),
              const Text('Stream response'),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPromptSection(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const FlowyText.medium(
          'Prompt (No Tools · No Workspace Access · Explicit Model)',
          fontSize: 12,
          figmaLineHeight: 16,
        ),
        const VSpace(4),
        Semantics(
          label: 'External AI prompt input',
          child: TextField(
            key: const Key('external_ai_prompt_field'),
            controller: promptController,
            enabled: !controller.isBusy,
            minLines: 2,
            maxLines: 5,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              hintText: 'Enter a prompt to send to the selected external model...',
              contentPadding: EdgeInsets.all(10),
            ),
          ),
        ),
        const VSpace(8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton(
              key: const Key('external_ai_send_button'),
              onPressed: controller.isBusy
                  ? null
                  : () {
                      unawaited(controller.sendPrompt(promptController.text));
                    },
              child: const Text('Send Prompt'),
            ),
            if (controller.isBusy)
              OutlinedButton(
                key: const Key('external_ai_cancel_button'),
                onPressed: controller.cancelActiveRequest,
                child: const Text('Cancel'),
              ),
            if (controller.responseText.isNotEmpty && !controller.isBusy)
              OutlinedButton(
                key: const Key('external_ai_clear_response_button'),
                onPressed: controller.clearResponse,
                child: const Text('Clear Output'),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildStatusBanner(BuildContext context) {
    final isError = controller.errorMessage != null;
    final text = controller.errorMessage ?? controller.statusMessage ?? '';
    final colorScheme = Theme.of(context).colorScheme;

    return Semantics(
      liveRegion: true,
      label: isError ? 'External AI error' : 'External AI status',
      child: DecoratedBox(
        key: const Key('external_ai_status_banner'),
        decoration: BoxDecoration(
          color: isError
              ? colorScheme.errorContainer
              : colorScheme.secondaryContainer,
          borderRadius: const BorderRadius.all(Radius.circular(6)),
        ),
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: [
              if (controller.isBusy) ...[
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const HSpace(8),
              ],
              Expanded(
                child: Text(
                  text,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: isError
                            ? colorScheme.onErrorContainer
                            : colorScheme.onSecondaryContainer,
                      ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildResponseBox(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Semantics(
      label: 'External AI response output',
      child: DecoratedBox(
        key: const Key('external_ai_response_box'),
        decoration: BoxDecoration(
          color: colorScheme.surface,
          border: Border.all(color: colorScheme.outlineVariant),
          borderRadius: const BorderRadius.all(Radius.circular(6)),
        ),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: SizedBox(
            width: double.infinity,
            child: SelectableText(
              controller.responseText,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
        ),
      ),
    );
  }
}
