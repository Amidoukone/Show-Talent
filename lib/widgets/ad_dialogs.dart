import 'package:flutter/material.dart';

import '../theme/ad_colors.dart';
import '../theme/ad_tokens.dart';
import 'ad_button.dart';
import 'ad_loading_dialog.dart';

class AdBlockingDialogController {
  AdBlockingDialogController._(this._navigator);

  final NavigatorState _navigator;
  bool _isOpen = true;

  void close<T extends Object?>([T? result]) {
    if (!_isOpen) return;
    _isOpen = false;
    _navigator.pop<T>(result);
  }
}

class AdDialogs {
  AdDialogs._();

  static Future<bool> confirm({
    required BuildContext context,
    required String title,
    required String message,
    String confirmLabel = 'Confirmer',
    String cancelLabel = 'Annuler',
    bool danger = false,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actionsAlignment: MainAxisAlignment.end,
        actionsPadding: const EdgeInsets.fromLTRB(
          AdSpacing.md,
          0,
          AdSpacing.md,
          AdSpacing.md,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(cancelLabel),
          ),
          AdButton(
            label: confirmLabel,
            expanded: false,
            kind: danger ? AdButtonKind.danger : AdButtonKind.primary,
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ],
      ),
    );

    return result == true;
  }

  /// Demande une confirmation accompagnee d'une explication libre.
  ///
  /// [confirm] suffit quand il n'y a qu'un oui ou un non a recueillir. Ici
  /// l'explication fait partie de la decision : une contestation de
  /// rattachement sans un mot oblige l'administration a rappeler le joueur
  /// pour lui demander ce qu'il reproche, ce qui transforme un geste de dix
  /// secondes en echange de deux jours.
  ///
  /// Renvoie le texte saisi, vide compris quand le champ est facultatif, et
  /// null si l'utilisateur referme. Ces deux cas ne veulent pas dire la meme
  /// chose : le premier confirme sans expliquer, le second renonce.
  ///
  /// Vit ici et non dans l'ecran appelant parce que le garde-fou du systeme de
  /// design interdit `showDialog` ailleurs, et il a raison : c'est ce qui a
  /// evite au portail les treize tailles de police eparpillees que
  /// l'historique raconte.
  static Future<String?> promptForReason({
    required BuildContext context,
    required String title,
    required String message,
    required String fieldLabel,
    String confirmLabel = 'Confirmer',
    String cancelLabel = 'Annuler',
    int maxLines = 3,
    bool danger = false,
  }) {
    return showDialog<String>(
      context: context,
      builder: (_) => _ReasonPromptDialog(
        title: title,
        message: message,
        fieldLabel: fieldLabel,
        confirmLabel: confirmLabel,
        cancelLabel: cancelLabel,
        maxLines: maxLines,
        danger: danger,
      ),
    );
  }

  static Future<void> info({
    required BuildContext context,
    required String title,
    required String message,
    String buttonLabel = 'Fermer',
  }) {
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(
              buttonLabel,
              style: const TextStyle(
                color: AdColors.brand,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  static AdBlockingDialogController showBlocking({
    required BuildContext context,
    required Widget child,
    bool barrierDismissible = false,
  }) {
    final navigator = Navigator.of(context, rootNavigator: true);

    showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: barrierDismissible,
      builder: (_) => PopScope(
        canPop: false,
        child: child,
      ),
    );

    return AdBlockingDialogController._(navigator);
  }

  static AdBlockingDialogController showLoading({
    required BuildContext context,
    String title = 'Traitement en cours',
    String message = 'Veuillez patienter quelques secondes.',
  }) {
    return showBlocking(
      context: context,
      child: AdLoadingDialog(
        title: title,
        message: message,
      ),
    );
  }
}

class _ReasonPromptDialog extends StatefulWidget {
  const _ReasonPromptDialog({
    required this.title,
    required this.message,
    required this.fieldLabel,
    required this.confirmLabel,
    required this.cancelLabel,
    required this.maxLines,
    required this.danger,
  });

  final String title;
  final String message;
  final String fieldLabel;
  final String confirmLabel;
  final String cancelLabel;
  final int maxLines;
  final bool danger;

  @override
  State<_ReasonPromptDialog> createState() => _ReasonPromptDialogState();
}

class _ReasonPromptDialogState extends State<_ReasonPromptDialog> {
  late final TextEditingController _controller = TextEditingController()
    ..addListener(() => setState(() {}));

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.message),
          const SizedBox(height: AdSpacing.md),
          TextField(
            controller: _controller,
            maxLines: widget.maxLines,
            decoration: InputDecoration(
              labelText: widget.fieldLabel,
              border: const OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actionsAlignment: MainAxisAlignment.end,
      actionsPadding: const EdgeInsets.fromLTRB(
        AdSpacing.md,
        0,
        AdSpacing.md,
        AdSpacing.md,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(widget.cancelLabel),
        ),
        AdButton(
          label: widget.confirmLabel,
          expanded: false,
          kind: widget.danger ? AdButtonKind.danger : AdButtonKind.primary,
          onPressed: _controller.text.trim().isEmpty
              ? null
              : () => Navigator.of(context).pop(_controller.text.trim()),
        ),
      ],
    );
  }
}
