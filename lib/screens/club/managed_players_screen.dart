import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/managed_player_declaration.dart';
import 'package:adfoot/screens/add_video.dart';
import 'package:adfoot/services/users/managed_player_repository.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/theme/ad_tokens.dart';
import 'package:adfoot/utils/contact_redaction.dart';
import 'package:adfoot/utils/country_codes.dart';
import 'package:adfoot/utils/football_vocabulary_labels.dart';
import 'package:adfoot/widgets/ad_app_bar.dart';
import 'package:adfoot/widgets/ad_button.dart';
import 'package:adfoot/widgets/ad_dialogs.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/ad_profile_cards.dart';
import 'package:adfoot/widgets/ad_state_panel.dart';
import 'package:adfoot/widgets/country_picker_sheet.dart';

/// Les joueurs qu'une structure (club, académie, centre de formation) gère
/// directement, sans qu'aucun d'eux n'ait de compte Adfoot propre.
///
/// Les faits déclarés ici n'entrent dans la fiche du joueur qu'après examen
/// par Adfoot : c'est l'administration qui remplace la confirmation du
/// titulaire, puisqu'il n'y en a pas. La structure reste responsable, par
/// son accord signé avec Adfoot, d'avoir recueilli l'accord parental pour
/// tout mineur qu'elle déclare.
class ManagedPlayersScreen extends StatefulWidget {
  const ManagedPlayersScreen({
    required this.clubUid,
    this.repository,
    super.key,
  });

  final String clubUid;

  /// Injectable pour les tests ; l'écran construit le sien par défaut.
  final ManagedPlayerRepository? repository;

  @override
  State<ManagedPlayersScreen> createState() => _ManagedPlayersScreenState();
}

class _ManagedPlayersScreenState extends State<ManagedPlayersScreen> {
  late ManagedPlayerRepository _repository;
  late Stream<List<ManagedPlayerDeclaration>> _declarations;
  final _archiving = <String>{};

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ?? ManagedPlayerRepository();
    _declarations = _repository.watchDeclarations(_clubUid);
  }

  @override
  void didUpdateWidget(ManagedPlayersScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository ||
        oldWidget.clubUid != widget.clubUid) {
      _repository = widget.repository ?? ManagedPlayerRepository();
      _declarations = _repository.watchDeclarations(_clubUid);
    }
  }

  String get _clubUid => widget.clubUid;

  /// Les déclarations arrivent de la plus récente à la plus ancienne.
  /// Une correction conserve la dernière fiche approuvée jusqu'à la décision.
  List<({ManagedPlayerDeclaration latest, ManagedPlayerDeclaration? approved})>
  _roster(List<ManagedPlayerDeclaration> declarations) {
    final latest = <String, ManagedPlayerDeclaration>{};
    final approved = <String, ManagedPlayerDeclaration>{};
    final archived = <String>{};
    for (final declaration in declarations) {
      final uid = declaration.managedPlayerUid;
      if (uid.isEmpty) continue;
      if (declaration.archived) archived.add(uid);
      latest.putIfAbsent(uid, () => declaration);
      if (declaration.status == ManagedPlayerDeclarationStatus.approved) {
        approved.putIfAbsent(uid, () => declaration);
      }
    }
    return [
      for (final entry in latest.entries)
        if (!archived.contains(entry.key) &&
            entry.value.status != ManagedPlayerDeclarationStatus.withdrawn)
          (latest: entry.value, approved: approved[entry.key]),
    ];
  }

  Future<void> _openForm({ManagedPlayerDeclaration? toCorrect}) async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _ManagedPlayerFormScreen(
          repository: _repository,
          existing: toCorrect,
        ),
      ),
    );
  }

  /// Ouvre le depot video sur un joueur gere deja approuve.
  ///
  /// Reserve aux declarations approuvees, parce que le serveur les exige
  /// (hasSubmittedProfileForReview) : deposer une video avant que la fiche
  /// ne soit validee ferait echouer l'appel apres le choix du fichier, soit
  /// au pire moment. Aucun consentement a attendre ensuite -- ce joueur n'a
  /// personne pour le donner, et la structure en est l'unique titulaire.
  Future<void> _addVideo(ManagedPlayerDeclaration declaration) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            AddVideo(declaredPlayerUid: declaration.managedPlayerUid),
      ),
    );
  }

  Future<void> _archive(
    AppLocalizations l10n,
    ManagedPlayerDeclaration declaration,
  ) async {
    final confirmed = await AdDialogs.confirm(
      context: context,
      title: l10n.managedPlayersArchiveConfirmTitle,
      message: l10n.managedPlayersArchiveConfirmMessage,
      confirmLabel: l10n.managedPlayersArchiveConfirmAction,
      danger: true,
    );
    if (!confirmed ||
        !mounted ||
        declaration.clubUid != _clubUid ||
        _archiving.contains(declaration.managedPlayerUid)) {
      return;
    }

    setState(() => _archiving.add(declaration.managedPlayerUid));
    try {
      final response = await _repository.archivePlayer(
        playerUid: declaration.managedPlayerUid,
      );
      if (!mounted || declaration.clubUid != _clubUid) return;
      if (response.success) {
        AdFeedback.success(
          l10n.managedPlayersArchiveSuccessTitle,
          response.message,
        );
      } else {
        AdFeedback.error(
          l10n.managedPlayersActionFailedTitle,
          response.message,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _archiving.remove(declaration.managedPlayerUid));
      }
    }
  }

  String _statusLabel(
    AppLocalizations l10n,
    ManagedPlayerDeclaration declaration,
    bool hasApproval,
  ) {
    if (declaration.needsCompletion) return l10n.managedPlayerIncomplete;
    switch (declaration.status) {
      case ManagedPlayerDeclarationStatus.pendingReview:
        return hasApproval
            ? l10n.managedPlayerCorrectionPending
            : l10n.managedPlayersStatusPending;
      case ManagedPlayerDeclarationStatus.approved:
        return l10n.managedPlayersStatusApproved;
      case ManagedPlayerDeclarationStatus.rejected:
        return hasApproval
            ? l10n.managedPlayerCorrectionRejected
            : l10n.managedPlayersStatusRejected;
      case ManagedPlayerDeclarationStatus.withdrawn:
      case ManagedPlayerDeclarationStatus.unknown:
        return '';
    }
  }

  Color _statusColor(ManagedPlayerDeclaration declaration) {
    if (declaration.needsCompletion) return AdColors.warning;
    switch (declaration.status) {
      case ManagedPlayerDeclarationStatus.pendingReview:
        return AdColors.warning;
      case ManagedPlayerDeclarationStatus.approved:
        return AdColors.success;
      case ManagedPlayerDeclarationStatus.rejected:
        return AdColors.error;
      case ManagedPlayerDeclarationStatus.withdrawn:
      case ManagedPlayerDeclarationStatus.unknown:
        return AdColors.onSurfaceMuted;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return Scaffold(
      appBar: AdAppBar(
        title: l10n.managedPlayersTitle,
        showBottomDivider: true,
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _openForm(),
        icon: const Icon(Icons.person_add_outlined),
        label: Text(l10n.managedPlayersAddAction),
      ),
      body: SafeArea(
        child: StreamBuilder<List<ManagedPlayerDeclaration>>(
          key: ValueKey(_clubUid),
          stream: _declarations,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return AdStatePanel(
                icon: Icons.error_outline,
                title: l10n.managedPlayersLoadErrorTitle,
                message: l10n.managedPlayersLoadErrorMessage,
                action: TextButton(
                  onPressed: () => setState(() {
                    _declarations = _repository.watchDeclarations(_clubUid);
                  }),
                  child: Text(l10n.commonRetry),
                ),
              );
            }
            if (!snapshot.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            final players = _roster(snapshot.data!);
            if (players.isEmpty) {
              return AdStatePanel(
                icon: Icons.groups_outlined,
                title: l10n.managedPlayersEmptyTitle,
                message: l10n.managedPlayersEmptyMessage,
              );
            }
            return ListView.builder(
              padding: const EdgeInsets.fromLTRB(
                AdSpacing.md,
                AdSpacing.md,
                AdSpacing.md,
                AdSpacing.xl * 2,
              ),
              itemCount: players.length,
              itemBuilder: (context, index) {
                final declaration = players[index].latest;
                final approved = players[index].approved;
                final facts = declaration.declaredFacts;
                final summary = [
                  ...facts.nationalities.map((code) => countryLabel(code)),
                  if (facts.strongFoot != null) facts.strongFoot!.label(l10n),
                  if (facts.currentClubLevel != null)
                    facts.currentClubLevel!.label(l10n),
                  if (facts.heightCm != null) '${facts.heightCm} cm',
                  if (facts.weightKg != null) '${facts.weightKg} kg',
                ];
                final busy = _archiving.contains(declaration.managedPlayerUid);
                return Card(
                  margin: const EdgeInsets.only(bottom: AdSpacing.sm),
                  color: AdColors.surfaceCard,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AdRadius.lg),
                    side: const BorderSide(color: AdColors.divider),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(AdSpacing.md),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                [
                                  declaration.managedPlayerNom ?? '—',
                                  if (declaration
                                      .declaredFacts
                                      .positionCodes
                                      .isNotEmpty)
                                    declaration.declaredFacts.positionCodes
                                        .map((position) => position.label(l10n))
                                        .join(' · '),
                                ].join('\n'),
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            Flexible(
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: AdSpacing.sm,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: _statusColor(declaration)
                                      .withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(
                                    AdRadius.sm,
                                  ),
                                ),
                                child: Text(
                                  _statusLabel(
                                    l10n,
                                    declaration,
                                    approved != null,
                                  ),
                                  style: TextStyle(
                                    color: _statusColor(declaration),
                                    fontWeight: FontWeight.w600,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (summary.isNotEmpty) Text(summary.join(' · ')),
                        if (declaration.needsCompletion)
                          Text(
                            [
                              if (facts.positionCodes.isEmpty)
                                l10n.managedPlayerMissingPosition,
                              if (facts.nationalities.isEmpty)
                                l10n.managedPlayerMissingNationality,
                            ].join(' · '),
                            style: const TextStyle(color: AdColors.warning),
                          )
                        else if (approved == null &&
                            declaration.status ==
                                ManagedPlayerDeclarationStatus.pendingReview)
                          Text(l10n.managedPlayerWaitingVideo)
                        else if (approved?.mediaAllowed == false)
                          Text(l10n.managedPlayerNoMediaConsent),
                        if (declaration.status ==
                                ManagedPlayerDeclarationStatus.rejected &&
                            declaration.rejectionReason != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            declaration.rejectionReason!,
                            style: const TextStyle(
                              color: AdColors.onSurfaceMuted,
                              fontSize: 13,
                            ),
                          ),
                        ],

                        const SizedBox(height: AdSpacing.sm),
                        Wrap(
                          spacing: AdSpacing.sm,
                          children: [
                            if (approved != null && approved.mediaAllowed)
                              TextButton.icon(
                                onPressed: busy
                                    ? null
                                    : () => _addVideo(declaration),
                                icon: const Icon(
                                  Icons.video_call_outlined,
                                  size: 18,
                                ),
                                label: Text(l10n.clubSquadAddVideoAction),
                              ),
                            TextButton(
                              onPressed: busy
                                  ? null
                                  : () => _openForm(toCorrect: declaration),
                              child: Text(
                                declaration.needsCompletion
                                    ? l10n.managedPlayerCompleteAction
                                    : l10n.managedPlayersCorrectAction,
                              ),
                            ),
                            TextButton(
                              onPressed: busy
                                  ? null
                                  : () => _archive(l10n, declaration),
                              style: TextButton.styleFrom(
                                foregroundColor: AdColors.error,
                              ),
                              child: Text(l10n.managedPlayersArchiveAction),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

/// Déclare un nouveau joueur géré, ou corrige le profil sportif d'un
/// joueur déjà déclaré.
///
/// Même gabarit de saisie que [ClubPlayerDeclarationScreen] pour la partie
/// faits sportifs : poste, nationalités, pied fort, gabarit. Aucune adresse
/// e-mail ici -- ce joueur n'aura jamais de compte.
class _ManagedPlayerFormScreen extends StatefulWidget {
  const _ManagedPlayerFormScreen({required this.repository, this.existing});

  final ManagedPlayerRepository repository;
  final ManagedPlayerDeclaration? existing;

  @override
  State<_ManagedPlayerFormScreen> createState() =>
      _ManagedPlayerFormScreenState();
}

class _ManagedPlayerFormScreenState extends State<_ManagedPlayerFormScreen> {
  bool _showErrors = false;
  ClubLevel? _level;
  final _nameController = TextEditingController();
  // Keep the key until this form closes, including after a network timeout.
  late final String _requestId = const Uuid().v4();
  final _heightController = TextEditingController();
  final _weightController = TextEditingController();

  final List<FootballPosition> _positions = <FootballPosition>[];
  final List<String> _nationalities = <String>[];
  StrongFoot? _strongFoot;
  DateTime? _birthDate;
  bool _busy = false;
  bool _unconfirmed = false;

  bool get _isCorrection => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    if (existing != null) {
      _nameController.text = existing.managedPlayerNom ?? '';
      _positions.addAll(existing.declaredFacts.positionCodes);
      _nationalities.addAll(existing.declaredFacts.nationalities);
      _strongFoot = existing.declaredFacts.strongFoot;
      _level = existing.declaredFacts.currentClubLevel;
      if (existing.declaredFacts.heightCm != null) {
        _heightController.text = existing.declaredFacts.heightCm.toString();
      }
      if (existing.declaredFacts.weightKg != null) {
        _weightController.text = existing.declaredFacts.weightKg.toString();
      }
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _heightController.dispose();
    _weightController.dispose();
    super.dispose();
  }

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

  Future<void> _pickBirthDate(AppLocalizations l10n) async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _birthDate ?? DateTime(now.year - 15, now.month, now.day),
      firstDate: DateTime(now.year - 60),
      lastDate: DateTime(now.year - 13, now.month, now.day),
      helpText: l10n.managedPlayerFormBirthDateLabel,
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
      if (_level != null) 'currentClubLevel': _level!.code,
      if (_strongFoot != null) 'strongFoot': _strongFoot!.code,
      if (_intOrNull(_heightController.text) != null)
        'heightCm': _intOrNull(_heightController.text),
      if (_intOrNull(_weightController.text) != null)
        'weightKg': _intOrNull(_weightController.text),
    };
  }

  List<String> _errors(AppLocalizations l10n) {
    final name = _nameController.text.trim();
    bool invalidSize(String raw, int min, int max) {
      if (raw.trim().isEmpty) return false;
      final value = _intOrNull(raw);
      return value == null || value < min || value > max;
    }

    return [
      if (!_isCorrection && name.isEmpty) l10n.managedPlayerFormNameRequired,
      if (!_isCorrection && containsContactDetails(name))
        l10n.editProfileContactDetailsValidator,
      if (!_isCorrection && _birthDate == null)
        l10n.managedPlayerFormBirthDateRequired,
      if (_positions.isEmpty) l10n.managedPlayerMissingPosition,
      if (_nationalities.isEmpty) l10n.managedPlayerMissingNationality,
      if (invalidSize(_heightController.text, 120, 230))
        l10n.managedPlayerHeightError,
      if (invalidSize(_weightController.text, 30, 150))
        l10n.managedPlayerWeightError,
    ];
  }

  Future<void> _submit(AppLocalizations l10n) async {
    if (_busy) return;
    if (_errors(l10n).isNotEmpty) {
      setState(() => _showErrors = true);
      return;
    }
    final existing = widget.existing;
    setState(() => _busy = true);
    try {
      final response = existing == null
          ? await widget.repository.declarePlayer(
              requestId: _requestId,
              nom: _nameController.text,
              birthDate: _birthDate!,
              declaredFacts: _declaredFacts(),
            )
          : await widget.repository.submitCorrection(
              requestId: _requestId,
              playerUid: existing.managedPlayerUid,
              replacesDeclarationId:
                  existing.status ==
                      ManagedPlayerDeclarationStatus.pendingReview
                  ? existing.id
                  : null,
              declaredFacts: _declaredFacts(),
            );
      if (!mounted) return;
      if (response.success) {
        AdFeedback.success(
          l10n.managedPlayerFormSuccessTitle,
          response.message,
        );
        Navigator.of(context).pop(true);
      } else {
        setState(() => _unconfirmed = response.retriable);
        if (!_unconfirmed) {
          AdFeedback.error(l10n.managedPlayerFormFailedTitle, response.message);
        }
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
        title: _isCorrection
            ? l10n.managedPlayerFormTitleCorrect
            : l10n.managedPlayerFormTitleNew,
        showBottomDivider: true,
      ),
      body: SafeArea(
        child: Form(
          onChanged: () {
            if (_showErrors) setState(() {});
          },
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_isCorrection)
                Text(
                  _nameController.text,
                  style: Theme.of(context).textTheme.titleMedium,
                )
              else
                AdSectionCard(
                  title: l10n.managedPlayerFormIdentitySectionTitle,
                  subtitle: l10n.managedPlayerFormIdentitySectionSubtitle,
                  icon: Icons.person_outline,
                  child: Column(
                    children: [
                      TextFormField(
                        controller: _nameController,
                        decoration: InputDecoration(
                          labelText: l10n.managedPlayerFormNameLabel,
                          border: const OutlineInputBorder(),
                        ),
                        maxLength: 120,
                        enabled: !_busy,
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        onPressed: _busy ? null : () => _pickBirthDate(l10n),
                        icon: const Icon(Icons.cake_outlined),
                        label: Text(
                          birthDate == null
                              ? l10n.managedPlayerFormBirthDateLabel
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
                            l10n.managedPlayerFormMinorNotice,
                            style: const TextStyle(
                              color: AdColors.onSurfaceMuted,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              const SizedBox(height: 16),
              AdSectionCard(
                title: l10n.managedPlayerFormFootballSectionTitle,
                subtitle: l10n.managedPlayerFormFootballSectionSubtitle,
                icon: Icons.sports_soccer,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.advancedFormPositionsRequiredLabel,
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
                      l10n.advancedFormNationalitiesRequiredLabel,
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
                    DropdownButtonFormField<ClubLevel>(
                      isExpanded: true,
                      initialValue: _level,
                      decoration: InputDecoration(
                        labelText: l10n.advancedFormClubLevelFieldLabel,
                        border: const OutlineInputBorder(),
                      ),
                      items: [
                        for (final level in ClubLevel.values)
                          DropdownMenuItem(
                            value: level,
                            child: Text(
                              level.label(l10n),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: _busy
                          ? null
                          : (value) => setState(() => _level = value),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<StrongFoot>(
                      isExpanded: true,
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
                              labelText: l10n.advancedFormHeightFieldLabel,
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
                              labelText: l10n.advancedFormWeightFieldLabel,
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
              if (_showErrors)
                for (final error in _errors(l10n))
                  Text(
                    '• $error',
                    style: const TextStyle(color: AdColors.error),
                  ),
              if (_unconfirmed)
                Semantics(
                  liveRegion: true,
                  child: Text(
                    l10n.managedPlayerSubmissionUnconfirmed,
                    style: const TextStyle(color: AdColors.warning),
                  ),
                ),
              AdButton(
                label: _isCorrection
                    ? l10n.managedPlayerFormCorrectAction
                    : l10n.managedPlayerFormSubmitAction,
                loading: _busy,
                onPressed: _busy ? null : () => _submit(l10n),
              ),
              const SizedBox(height: 8),
              Text(
                l10n.managedPlayerFormSubmitNotice,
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
