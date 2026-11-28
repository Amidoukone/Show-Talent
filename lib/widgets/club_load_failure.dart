import 'package:flutter/material.dart';
import 'package:adfoot/l10n/generated/app_localizations.dart';

class ClubLoadFailure extends StatelessWidget {
  const ClubLoadFailure({required this.onRetry, super.key});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(l10n.clubLoadUnavailable, textAlign: TextAlign.center),
          TextButton(onPressed: onRetry, child: Text(l10n.commonRetry)),
        ],
      ),
    );
  }
}
