import 'package:flutter/material.dart';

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
  const ManagedPlayersScreen({this.clubUid, this.repository, super.key});

  /// uid de la structure connectée ; résolu depuis la session si omis.
  final String? clubUid;

  /// Injectable pour les tests ; l'écran construit le sien par défaut.
  final ManagedPlayerRepository? repository;

  @override
  State<ManagedPlayersScreen> createState() => _ManagedPlayersScreenState();
}

class _ManagedPlayersScreenState extends State<ManagedPlayersScreen> {
  late final ManagedPlayerRepository _repository;
  String _busyPlayerUid = '';

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ?? ManagedPlayerRepository();
  }

  String get _clubUid => widget.clubUid ?? '';

  /// Une ligne par joueur : la plus récente de ses déclarations, puisque
  /// [ManagedPlayerRepository.watchDeclarations] en porte une par
  /// correction, jamais une réécriture.
  List<ManagedPlayerDeclaration> _latestPerPlayer(
    List<ManagedPlayerDeclaration> declarations,
  ) {
    final byPlayer = <String, ManagedPlayerDeclaration>{};
    for (final declaration in declarations) {
      final existing = byPlayer[declaration.managedPlayerUid];
      if (existing == null ||
          (declaration.declaredAt != null &&
              (existing.declaredAt == null ||
                  declaration.declaredAt!.isAfter(existing.declaredAt!)))) {
        byPlayer[declaration.managedPlayerUid] = declaration;
      }
    }
    return byPlayer.values.toList(growable: false);
  }

  Future<void> _openForm({ManagedPlayerDeclaration? toCorrect}) async {
    final submitted = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _ManagedPlayerFormScreen(
          repository: _repository,
          existing: toCorrect,
        ),
      ),
    );
    if (submitted == true && mounted) setState(() {});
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
        builder: (_) => AddVideo(declaredPlayerUid: declaration.managedPlayerUid),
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
    if (!confirmed || !mounted) return;

    setState(() => _busyPlayerUid = declaration.managedPlayerUid);
    try {
      final response = await _repository.archivePlayer(
        playerUid: declaration.managedPlayerUid,
      );
      if (!mounted) return;
      if (response.success) {
        AdFeedback.success(l10n.managedPlayersArchiveSuccessTitle, response.message);
      } else {
        AdFeedback.error(l10n.managedPlayersActionFailedTitle, response.message);
      }
    } finally {
      if (mounted) setState(() => _busyPlayerUid = '');
    }
  }

  String _statusLabel(AppLocalizations l10n, ManagedPlayerDeclaration declaration) {
    // L'archivage prime sur le statut d'examen : "Valide" resterait vrai
    // historiquement, mais ne decrit plus l'etat courant du joueur une
    // fois sa gestion terminee.
    if (declaration.archived) return l10n.managedPlayersStatusArchived;
    switch (declaration.status) {
      case ManagedPlayerDeclarationStatus.pendingReview:
        return l10n.managedPlayersStatusPending;
      case ManagedPlayerDeclarationStatus.approved:
        return l10n.managedPlayersStatusApproved;
      case ManagedPlayerDeclarationStatus.rejected:
        return l10n.managedPlayersStatusRejected;
      case ManagedPlayerDeclarationStatus.withdrawn:
      case ManagedPlayerDeclarationStatus.unknown:
        return '';
    }
  }

  Color _statusColor(ManagedPlayerDeclaration declaration) {
    if (declaration.archived) return AdColors.onSurfaceMuted;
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
      appBar: AdAppBar(title: l10n.managedPlayersTitle, showBottomDivider: true),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _openForm(),
        icon: const Icon(Icons.person_add_outlined),
        label: Text(l10n.managedPlayersAddAction),
      ),
      body: SafeArea(
        child: StreamBuilder<List<ManagedPlayerDeclaration>>(
          stream: _repository.watchDeclarations(_clubUid),
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return AdStatePanel(
                icon: Icons.error_outline,
                title: l10n.managedPlayersLoadErrorTitle,
                message: l10n.managedPlayersLoadErrorMessage,
              );
            }
            if (!snapshot.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            final players = _latestPerPlayer(snapshot.data!)
              ..sort((a, b) {
                final left = a.declaredAt;
                final right = b.declaredAt;
                if (left == null || right == null) return 0;
                return right.compareTo(left);
              });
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
                final declaration = players[index];
                final busy = _busyPlayerUid == declaration.managedPlayerUid;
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
                                declaration.managedPlayerNom ?? '—',
                                style: const TextStyle(fontWeight: FontWeight.w700),
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: AdSpacing.sm,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: _statusColor(declaration).withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(AdRadius.sm),
                              ),
                              child: Text(
                                _statusLabel(l10n, declaration),
                                style: TextStyle(
                                  color: _statusColor(declaration),
                                  fontWeight: FontWeight.w600,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (declaration.status == ManagedPlayerDeclarationStatus.rejected &&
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
                        if (!declaration.archived) ...[
                          const SizedBox(height: AdSpacing.sm),
                          Wrap(
                            spacing: AdSpacing.sm,
                            children: [
                              if (declaration.status ==
                                  ManagedPlayerDeclarationStatus.approved)
                                TextButton.icon(
                                  onPressed: busy ? null : () => _addVideo(declaration),
                                  icon: const Icon(Icons.video_call_outlined, size: 18),
                                  label: Text(l10n.clubSquadAddVideoAction),
                                ),
                              TextButton(
                                onPressed: busy
                                    ? null
                                    : () => _openForm(toCorrect: declaration),
                                child: Text(l10n.managedPlayersCorrectAction),
                              ),
                              TextButton(
                                onPressed: busy ? null : () => _archive(l10n, declaration),
                                style: TextButton.styleFrom(foregroundColor: AdColors.error),
                                child: Text(l10n.managedPlayersArchiveAction),
                              ),
                            ],
                          ),
                        ],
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
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _heightController = TextEditingController();
  final _weightController = TextEditingController();

  final List<FootballPosition> _positions = <FootballPosition>[];
  final List<String> _nationalities = <String>[];
  StrongFoot? _strongFoot;
  DateTime? _birthDate;
  bool _busy = false;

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
        'positionCodes': _positions.map((position) => position.code).toList(growable: false),
      if (_nationalities.isNotEmpty) 'nationalities': _nationalities,
      if (_strongFoot != null) 'strongFoot': _strongFoot!.code,
      if (_intOrNull(_heightController.text) != null)
        'heightCm': _intOrNull(_heightController.text),
      if (_intOrNull(_weightController.text) != null)
        'weightKg': _intOrNull(_weightController.text),
    };
  }

  Future<void> _submit(AppLocalizations l10n) async {
    final existing = widget.existing;
    if (existing != null) {
      setState(() => _busy = true);
      try {
        final response = await widget.repository.submitCorrection(
          playerUid: existing.managedPlayerUid,
          declaredFacts: _declaredFacts(),
        );
        if (!mounted) return;
        if (response.success) {
          AdFeedback.success(l10n.managedPlayerFormSuccessTitle, response.message);
          Navigator.of(context).pop(true);
          return;
        }
        AdFeedback.error(l10n.managedPlayerFormFailedTitle, response.message);
      } finally {
        if (mounted) setState(() => _busy = false);
      }
      return;
    }

    if (!(_formKey.currentState?.validate() ?? false)) return;
    final birthDate = _birthDate;
    if (birthDate == null) {
      AdFeedback.error(
        l10n.managedPlayerFormFailedTitle,
        l10n.managedPlayerFormBirthDateRequired,
      );
      return;
    }

    setState(() => _busy = true);
    try {
      final response = await widget.repository.declarePlayer(
        nom: _nameController.text,
        birthDate: birthDate,
        declaredFacts: _declaredFacts(),
      );
      if (!mounted) return;
      if (response.success) {
        AdFeedback.success(l10n.managedPlayerFormSuccessTitle, response.message);
        Navigator.of(context).pop(true);
        return;
      }
      AdFeedback.error(l10n.managedPlayerFormFailedTitle, response.message);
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
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (!_isCorrection)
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
                        validator: (value) {
                          final text = (value ?? '').trim();
                          if (text.isEmpty) {
                            return l10n.managedPlayerFormNameRequired;
                          }
                          if (containsContactDetails(text)) {
                            return l10n.editProfileContactDetailsValidator;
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
              if (!_isCorrection) const SizedBox(height: 16),
              AdSectionCard(
                title: l10n.managedPlayerFormFootballSectionTitle,
                subtitle: l10n.managedPlayerFormFootballSectionSubtitle,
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
                          onSelected: _busy ? null : (_) => _togglePosition(position),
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
                                : () => setState(() => _nationalities.remove(code)),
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
                      onChanged: _busy ? null : (value) => setState(() => _strongFoot = value),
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
