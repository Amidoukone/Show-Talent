import 'package:flutter/material.dart';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/utils/contact_redaction.dart';
import 'package:adfoot/utils/country_codes.dart';
import 'package:adfoot/utils/football_vocabulary_labels.dart';
import 'package:adfoot/widgets/ad_app_bar.dart';
import 'package:adfoot/widgets/ad_button.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/ad_profile_cards.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/widgets/club_player_picker_sheet.dart';
import 'package:adfoot/widgets/country_picker_sheet.dart';

/// Un club déclare un joueur de son effectif.
///
/// Pensé pour la saisie répétée : peu de champs, ceux que le club connaît par
/// cœur, et aucun qu'il devrait aller chercher. Ce qu'il saisit ici ne touche
/// pas la fiche du joueur, il entre dans une zone de quarantaine jusqu'à ce
/// que l'intéressé relise et confirme.
///
/// C'est ce qui fait passer la charge de vérification du nombre de joueurs au
/// nombre de clubs : le club saisit une fois, le joueur confirme, et Adfoot
/// n'intervient pas.
class ClubPlayerDeclarationScreen extends StatefulWidget {
  const ClubPlayerDeclarationScreen({this.repository, super.key});

  /// Injectable pour les tests ; l'écran construit le sien par défaut.
  final ClubLinkRepository? repository;

  @override
  State<ClubPlayerDeclarationScreen> createState() =>
      _ClubPlayerDeclarationScreenState();
}

class _ClubPlayerDeclarationScreenState
    extends State<ClubPlayerDeclarationScreen> {
  final _formKey = GlobalKey<FormState>();
  final _emailController = TextEditingController();
  final _nameController = TextEditingController();
  final _heightController = TextEditingController();
  final _weightController = TextEditingController();

  late final ClubLinkRepository _repository;

  /// Laquelle des deux entrees prevues le club utilise.
  ///
  /// Une adresse deja connue est refusee par `enrollClubPlayer`, et c'est
  /// voulu : `provisionAccountCore` mettrait a jour le compte existant, donc
  /// un club pourrait renommer le compte d'un joueur deja inscrit et lui
  /// declencher un e-mail de reinitialisation. Le second mode passe par
  /// `proposeClubLink`, qui ne touche pas au compte. En production tous les
  /// comptes ont ete crees par l'administration, donc c'est le mode le plus
  /// courant, et il n'avait aucun ecran.
  bool _existingAccount = false;
  AppUser? _pickedPlayer;

  final List<FootballPosition> _positions = <FootballPosition>[];
  final List<String> _nationalities = <String>[];
  StrongFoot? _strongFoot;
  DateTime? _birthDate;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ?? ClubLinkRepository();
  }

  @override
  void dispose() {
    _emailController.dispose();
    _nameController.dispose();
    _heightController.dispose();
    _weightController.dispose();
    super.dispose();
  }

  /// Si le joueur declare est mineur a la date de saisie.
  ///
  /// Sert a avertir, pas a refuser : le compte d'un mineur se cree, mais sa
  /// fiche reste invisible jusqu'a ce qu'Adfoot enregistre le consentement du
  /// representant legal. Le dire ici evite au club de croire qu'il a termine.
  bool get _declaringMinor {
    final birthDate = _birthDate;
    if (birthDate == null) return false;
    final now = DateTime.now();
    var age = now.year - birthDate.year;
    if (now.month < birthDate.month ||
        (now.month == birthDate.month && now.day < birthDate.day)) {
      age--;
    }
    return age < 18;
  }

  Future<void> _pickExistingPlayer() async {
    final picked = await showClubPlayerPicker(context);
    if (picked == null || !mounted) return;
    setState(() => _pickedPlayer = picked);
  }

  Future<void> _pickBirthDate(AppLocalizations l10n) async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _birthDate ?? DateTime(now.year - 18, now.month, now.day),
      firstDate: DateTime(now.year - 60),
      lastDate: DateTime(now.year - 13, now.month, now.day),
      helpText: l10n.clubDeclareBirthDateLabel,
    );
    if (picked == null || !mounted) return;
    setState(() => _birthDate = picked);
  }

  void _togglePosition(FootballPosition position) {
    setState(() {
      if (_positions.contains(position)) {
        _positions.remove(position);
      } else if (_positions.length < FootballPosition.maxPerPlayer) {
        _positions.add(position);
      }
    });
  }

  Future<void> _addNationality() async {
    if (_nationalities.length >= 3) return;
    final code = await showCountryPicker(context, excluded: _nationalities);
    if (code == null || !mounted) return;
    setState(() => _nationalities.add(code));
  }

  int? _intOrNull(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    return int.tryParse(trimmed);
  }

  Map<String, dynamic> _declaredFacts() {
    return <String, dynamic>{
      if (_positions.isNotEmpty)
        'positionCodes': _positions
            .map((position) => position.code)
            .toList(growable: false),
      if (_nationalities.isNotEmpty) 'nationalities': _nationalities,
      if (_strongFoot != null) 'strongFoot': _strongFoot!.code,
      if (_intOrNull(_heightController.text) != null)
        'heightCm': _intOrNull(_heightController.text),
      if (_intOrNull(_weightController.text) != null)
        'weightKg': _intOrNull(_weightController.text),
    };
  }

  Future<void> _submit(AppLocalizations l10n) async {
    // Un joueur deja inscrit ne passe pas par le formulaire d'identite : son
    // compte existe, et rien de ce que le club saisirait sur son nom ou sa
    // date de naissance ne doit l'ecraser.
    if (_existingAccount) {
      final player = _pickedPlayer;
      if (player == null) {
        AdFeedback.error(
          l10n.clubDeclareFailedTitle,
          l10n.clubDeclarePlayerRequired,
        );
        return;
      }
      setState(() => _busy = true);
      try {
        final response = await _repository.proposePlayer(
          playerUid: player.uid,
          declaredFacts: _declaredFacts(),
        );
        if (!mounted) return;
        if (response.success) {
          AdFeedback.success(l10n.clubDeclareSuccessTitle, response.message);
          Navigator.of(context).pop(true);
          return;
        }
        AdFeedback.error(l10n.clubDeclareFailedTitle, response.message);
      } catch (_) {
        if (mounted) {
          AdFeedback.error(
            l10n.clubDeclareFailedTitle,
            l10n.clubActionUnavailable,
          );
        }
      } finally {
        if (mounted) setState(() => _busy = false);
      }
      return;
    }

    if (!(_formKey.currentState?.validate() ?? false)) return;
    final birthDate = _birthDate;
    if (birthDate == null) {
      AdFeedback.error(
        l10n.clubDeclareFailedTitle,
        l10n.clubDeclareBirthDateRequired,
      );
      return;
    }

    setState(() => _busy = true);
    try {
      final response = await _repository.enrollPlayer(
        email: _emailController.text,
        displayName: _nameController.text,
        birthDate: birthDate,
        declaredFacts: _declaredFacts(),
      );
      if (!mounted) return;
      if (response.success) {
        AdFeedback.success(l10n.clubDeclareSuccessTitle, response.message);
        Navigator.of(context).pop(true);
        return;
      }
      AdFeedback.error(l10n.clubDeclareFailedTitle, response.message);
    } catch (_) {
      if (mounted) {
        AdFeedback.error(
          l10n.clubDeclareFailedTitle,
          l10n.clubActionUnavailable,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final birthDate = _birthDate;

    return Scaffold(
      appBar: AdAppBar(
        title: l10n.clubDeclareTitle,
        showBottomDivider: true,
      ),
      body: SafeArea(
        child: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              AdSectionCard(
                title: l10n.clubDeclareIdentitySectionTitle,
                subtitle: l10n.clubDeclareIdentitySectionSubtitle,
                icon: Icons.person_outline,
                child: Column(
                  children: [
                    // Les deux entrees prevues, cote a cote. Le club sait
                    // lequel de ses joueurs a deja un compte ; le serveur,
                    // lui, refuse de le lui dire a partir d'une adresse.
                    SegmentedButton<bool>(
                      segments: [
                        ButtonSegment<bool>(
                          value: false,
                          icon: const Icon(Icons.mail_outline),
                          label: Text(l10n.clubDeclareModeNewAccount),
                        ),
                        ButtonSegment<bool>(
                          value: true,
                          icon: const Icon(Icons.person_search_outlined),
                          label: Text(l10n.clubDeclareModeExistingAccount),
                        ),
                      ],
                      selected: <bool>{_existingAccount},
                      onSelectionChanged: _busy
                          ? null
                          : (selection) => setState(
                              () => _existingAccount = selection.first,
                            ),
                    ),
                    const SizedBox(height: 12),
                    if (_existingAccount) ...[
                      Text(
                        l10n.clubDeclareModeHint,
                        style: const TextStyle(
                          color: AdColors.onSurfaceMuted,
                          fontSize: 13,
                        ),
                      ),
                      const SizedBox(height: 12),
                      InputDecorator(
                        decoration: InputDecoration(
                          labelText: l10n.clubDeclarePickPlayerSearchLabel,
                          border: const OutlineInputBorder(),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                _pickedPlayer?.nom ??
                                    l10n.advancedFormNotProvidedLabel,
                                style: TextStyle(
                                  color: _pickedPlayer == null
                                      ? AdColors.onSurfaceMuted
                                      : AdColors.onSurface,
                                  fontWeight: _pickedPlayer == null
                                      ? FontWeight.w400
                                      : FontWeight.w700,
                                ),
                              ),
                            ),
                            TextButton(
                              onPressed: _busy ? null : _pickExistingPlayer,
                              child: Text(
                                _pickedPlayer == null
                                    ? l10n.clubDeclarePickPlayerAction
                                    : l10n.clubDeclarePickPlayerChange,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (!_existingAccount) ...[
                      TextFormField(
                        controller: _nameController,
                        decoration: InputDecoration(
                          labelText: l10n.clubDeclareNameLabel,
                          border: const OutlineInputBorder(),
                        ),
                        validator: (value) {
                          final text = (value ?? '').trim();
                          if (text.isEmpty) {
                            return l10n.clubDeclareNameRequired;
                          }
                          // Le nom part dans la fiche publique du joueur, donc
                          // il passe le meme controle que les champs libres du
                          // profil : un numero glisse ici serait expurge cote
                          // serveur, en silence.
                          if (containsContactDetails(text)) {
                            return l10n.editProfileContactDetailsValidator;
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        controller: _emailController,
                        keyboardType: TextInputType.emailAddress,
                        decoration: InputDecoration(
                          labelText: l10n.clubDeclareEmailLabel,
                          helperText: l10n.clubDeclareEmailHelper,
                          helperMaxLines: 3,
                          border: const OutlineInputBorder(),
                        ),
                        validator: (value) {
                          final text = (value ?? '').trim();
                          if (text.isEmpty) {
                            return l10n.clubDeclareEmailRequired;
                          }
                          if (!text.contains('@') || !text.contains('.')) {
                            return l10n.loginEmailInvalid;
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        onPressed: _busy ? null : () => _pickBirthDate(l10n),
                        icon: const Icon(Icons.cake_outlined),
                        label: Text(
                          birthDate == null
                              ? l10n.clubDeclareBirthDateLabel
                              : '${birthDate.day}/${birthDate.month}/${birthDate.year}',
                        ),
                      ),
                      if (_declaringMinor) ...[
                        const SizedBox(height: 12),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: AdColors.surfaceCardAlt,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: AdColors.warning.withValues(alpha: 0.4),
                            ),
                          ),
                          child: Text(
                            l10n.clubDeclareMinorNotice,
                            style: const TextStyle(
                              color: AdColors.onSurfaceMuted,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 16),
              AdSectionCard(
                title: l10n.clubDeclareFootballSectionTitle,
                subtitle: l10n.clubDeclareFootballSectionSubtitle,
                icon: Icons.sports_soccer,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.profilePositionsLabel,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: FootballPosition.values.map((position) {
                        return FilterChip(
                          label: Text(position.label(l10n)),
                          selected: _positions.contains(position),
                          onSelected: _busy
                              ? null
                              : (_) => _togglePosition(position),
                        );
                      }).toList(),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      l10n.profileNationalitiesLabel,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        ..._nationalities.map(
                          (code) => InputChip(
                            label: Text(countryLabel(code)),
                            onDeleted: _busy
                                ? null
                                : () => setState(
                                    () => _nationalities.remove(code),
                                  ),
                          ),
                        ),
                        if (_nationalities.length < 3)
                          ActionChip(
                            avatar: const Icon(Icons.add, size: 18),
                            label: Text(l10n.clubLinkAddNationality),
                            onPressed: _busy ? null : _addNationality,
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    DropdownButtonFormField<StrongFoot>(
                      initialValue: _strongFoot,
                      decoration: InputDecoration(
                        labelText: l10n.profileStrongFootLabel,
                        border: const OutlineInputBorder(),
                      ),
                      items: StrongFoot.values
                          .map(
                            (foot) => DropdownMenuItem<StrongFoot>(
                              value: foot,
                              child: Text(foot.label(l10n)),
                            ),
                          )
                          .toList(),
                      onChanged: _busy
                          ? null
                          : (value) => setState(() => _strongFoot = value),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: TextFormField(
                            controller: _heightController,
                            keyboardType: TextInputType.number,
                            decoration: InputDecoration(
                              labelText: l10n.profileHeightLabel,
                              border: const OutlineInputBorder(),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: TextFormField(
                            controller: _weightController,
                            keyboardType: TextInputType.number,
                            decoration: InputDecoration(
                              labelText: l10n.profileWeightLabel,
                              border: const OutlineInputBorder(),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              AdButton(
                label: l10n.clubDeclareSubmitAction,
                loading: _busy,
                onPressed: _busy ? null : () => _submit(l10n),
              ),
              const SizedBox(height: 8),
              Text(
                l10n.clubDeclareSubmitNotice,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: AdColors.onSurfaceMuted,
                  fontSize: 13,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
