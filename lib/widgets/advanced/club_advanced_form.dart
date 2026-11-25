import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../controller/profile_controller.dart';
import '../../l10n/generated/app_localizations.dart';
import '../../models/football_vocabulary.dart';
import '../../models/org_football_profile.dart';
import '../../models/user.dart';
import '../../utils/contact_redaction.dart';
import '../../utils/football_vocabulary_labels.dart';
import '../ad_button.dart';
import '../ad_feedback.dart';

/// Ce qu'un club déclare de lui-même, en listes fermées.
///
/// `structureType` était saisi en toutes lettres et `categories` en CSV : deux
/// champs sur lesquels aucune recherche n'était possible, dans un produit dont
/// c'est la raison d'être.
///
/// Les besoins de recrutement ont disparu de ce formulaire. Ils y étaient
/// saisis en texte (`"CB:high, LB"`) pendant que les offres publiées par le
/// même club portaient déjà la même information, désormais en codes. Deux
/// sources pour un seul fait finissent par se contredire, et c'est l'offre qui
/// est datée, modérée et candidatable — donc c'est elle qui fait foi.
class ClubAdvancedForm extends StatefulWidget {
  final AppUser user;
  final ProfileController profileController;
  final bool autoCloseOnSave;
  final bool showSubmitButton;
  final bool showSectionTitle;
  final VoidCallback? onDirty;

  const ClubAdvancedForm({
    super.key,
    required this.user,
    required this.profileController,
    this.autoCloseOnSave = true,
    this.showSubmitButton = true,
    this.showSectionTitle = true,
    this.onDirty,
  });

  @override
  State<ClubAdvancedForm> createState() => ClubAdvancedFormState();
}

class ClubAdvancedFormState extends State<ClubAdvancedForm> {
  final _formKey = GlobalKey<FormState>();

  late final TextEditingController _federationIdController;
  late List<AgeCategory> _ageCategories;
  ClubLevel? _level;

  bool _saving = false;

  @override
  void initState() {
    super.initState();

    final profile = widget.user.club;
    _federationIdController = TextEditingController(
      text: profile.federationId ?? '',
    );
    _ageCategories = List<AgeCategory>.of(profile.ageCategories);
    _level = profile.level;
  }

  @override
  void dispose() {
    _federationIdController.dispose();
    super.dispose();
  }

  Map<String, dynamic> buildPatch() {
    final raw = ClubFootballProfile(
      level: _level,
      ageCategories: _ageCategories,
      federationId: _federationIdController.text.trim().isEmpty
          ? null
          : _federationIdController.text.trim(),
    ).toPatch();
    final initial = widget.user.club.toPatch();
    final patch = <String, dynamic>{};
    for (final entry in raw.entries) {
      final value = entry.value;
      final isCleared = value == null || (value is List && value.isEmpty);
      if (isCleared) {
        final prev = initial[entry.key];
        final hadValue = prev != null && (prev is! List || prev.isNotEmpty);
        if (hadValue) {
          patch[entry.key] = ProfileController.deleteField;
        }
      } else {
        patch[entry.key] = value;
      }
    }
    return patch;
  }

  bool validate() => _formKey.currentState?.validate() ?? false;

  Future<bool> save({bool showFeedback = true}) async {
    if (_saving) {
      return false;
    }
    if (!validate()) {
      return false;
    }

    final l10n = AppLocalizations.of(context)!;

    setState(() => _saving = true);
    try {
      final patch = buildPatch();

      try {
        await widget.profileController.updateProfilePatch(
          widget.user.uid,
          patch,
        );
      } on ProfileAccessRevokedException {
        if (showFeedback) {
          AdFeedback.error(
            l10n.editProfileSaveDeniedTitle,
            l10n.editProfileSaveDeniedMessage,
          );
        }
        return false;
      } catch (_) {
        if (showFeedback) {
          AdFeedback.error(
            l10n.editProfileSaveFailureFallbackTitle,
            l10n.advancedFormClubSaveFailedMessage,
          );
        }
        return false;
      }

      if (widget.autoCloseOnSave && showFeedback) {
        Get.back();
      }

      if (showFeedback) {
        AdFeedback.success(
          l10n.advancedFormSaveSuccessTitle,
          l10n.advancedFormClubSaveSuccessMessage,
        );
      }

      return true;
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return Form(
      key: _formKey,
      onChanged: widget.onDirty,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.showSectionTitle) ...[
              Text(
                l10n.advancedFormClubTitle,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 12),
            ],

            DropdownButtonFormField<ClubLevel>(
              initialValue: _level,
              decoration: InputDecoration(
                labelText: l10n.profileClubLevelLabel,
              ),
              items: ClubLevel.values
                  .map(
                    (level) => DropdownMenuItem<ClubLevel>(
                      value: level,
                      child: Text(level.label(l10n)),
                    ),
                  )
                  .toList(),
              onChanged: (value) {
                setState(() => _level = value);
                widget.onDirty?.call();
              },
            ),
            const SizedBox(height: 20),

            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                l10n.profileClubCategoriesLabel,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: AgeCategory.values.map((category) {
                final isSelected = _ageCategories.contains(category);
                return FilterChip(
                  selected: isSelected,
                  label: Text(category.label(l10n)),
                  onSelected: (_) {
                    setState(() {
                      if (isSelected) {
                        _ageCategories.remove(category);
                      } else {
                        _ageCategories.add(category);
                      }
                    });
                    widget.onDirty?.call();
                  },
                );
              }).toList(),
            ),
            const SizedBox(height: 20),

            TextFormField(
              controller: _federationIdController,
              decoration: InputDecoration(
                labelText: l10n.advancedFormClubFederationIdLabel,
                helperText: l10n.advancedFormClubFederationIdHelper,
                helperMaxLines: 2,
              ),
              // Ce champ ecrit `clubFederationId`, que la projection expurge
              // sans avertir avant publication (scanDigitRuns: false, comme
              // un numero de licence : sa raison d'etre est de porter des
              // chiffres). Sans ce refus a la saisie, le club voyait son
              // numero d'affiliation disparaitre de sa fiche publique sans
              // un mot.
              validator: (value) =>
                  containsContactDetails(value, scanDigitRuns: false)
                  ? l10n.editProfileContactDetailsValidator
                  : null,
            ),

            if (widget.showSubmitButton) ...[
              const SizedBox(height: 20),
              AdButton(
                leading: Icons.save_rounded,
                loading: _saving,
                label: l10n.advancedFormSaveAction,
                onPressed: _saving ? null : () => save(),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
