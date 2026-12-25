import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'l10n/generated/app_localizations.dart';

DialogRoute<void> deviceCodeDialog(BuildContext context, String id) {
  final t = AppLocalizations.of(context)!;
  final navigator = Navigator.of(context, rootNavigator: true);
  String? copyStatus;
  return DialogRoute<void>(
    context: context,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    barrierColor:
        DialogTheme.of(context).barrierColor ??
        Theme.of(context).dialogTheme.barrierColor ??
        Colors.black54,
    traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
    builder: (context) => StatefulBuilder(
      builder: (context, update) => AlertDialog(
        title: Text(t.deviceCode),
        scrollable: true,
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(t.showDeviceCode),
              const SizedBox(height: 12),
              Center(
                child: SizedBox.square(
                  dimension: 192,
                  child: QrImageView(
                    data: 'vela:1:$id',
                    backgroundColor: Colors.white,
                    semanticsLabel: t.deviceCode,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              SelectableText.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: id.substring(0, 8),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    TextSpan(text: id.substring(8, id.length - 8)),
                    TextSpan(
                      text: id.substring(id.length - 8),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
                key: const ValueKey('device-id'),
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(fontFamily: 'monospace'),
              ),
              if (copyStatus != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Semantics(liveRegion: true, child: Text(copyStatus!)),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t.close),
          ),
          FilledButton.icon(
            onPressed: () async {
              String message;
              try {
                await Clipboard.setData(ClipboardData(text: id));
                message = t.deviceCodeCopied;
              } catch (_) {
                message = t.copyDeviceCodeFailed;
              }
              if (context.mounted) update(() => copyStatus = message);
            },
            icon: const Icon(Icons.copy_rounded, size: 18),
            label: Text(t.copyDeviceCode),
          ),
        ],
      ),
    ),
  );
}

class TextComposeDialog extends StatefulWidget {
  const TextComposeDialog(this.draft, {super.key});
  final String draft;

  @override
  State<TextComposeDialog> createState() => _TextComposeDialogState();
}

class _TextComposeDialogState extends State<TextComposeDialog> {
  late final controller = TextEditingController.fromValue(
    TextEditingValue(
      text: widget.draft,
      selection: TextSelection.collapsed(offset: widget.draft.length),
    ),
  );
  late bool hasText = widget.draft.isNotEmpty;
  String? error;

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void _submit() {
    final t = AppLocalizations.of(context)!;
    final text = controller.text;
    if (text.isEmpty) return;
    if (utf8.encode(text).length > 1024 * 1024) {
      setState(() => error = t.textTooLarge);
    } else {
      Navigator.pop(context, text);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context)!;
    return AlertDialog(
      scrollable: true,
      title: Text(t.sendText),
      content: SizedBox(
        width: 480,
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.enter, meta: true):
                _submit,
            const SingleActivator(LogicalKeyboardKey.enter, control: true):
                _submit,
          },
          child: TextField(
            controller: controller,
            autofocus: true,
            minLines: 4,
            maxLines: 12,
            decoration: InputDecoration(
              hintText: t.enterText,
              errorText: error,
              errorMaxLines: 3,
            ),
            onChanged: (value) {
              if (error == null && hasText == value.isNotEmpty) return;
              setState(() {
                hasText = value.isNotEmpty;
                error = null;
              });
            },
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(t.cancel),
        ),
        FilledButton(
          onPressed: hasText ? _submit : null,
          child: Text(t.chooseDevice),
        ),
      ],
    );
  }
}
