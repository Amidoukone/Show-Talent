import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/controller/block_controller.dart';
import 'package:adfoot/controller/chat_controller.dart';
import 'package:adfoot/widgets/ad_avatar.dart';
import 'package:adfoot/config/app_routes.dart';
import 'package:adfoot/controller/offre_controller.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/models/action_response.dart';
import 'package:adfoot/models/contact_intake.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/offre.dart';
import 'package:adfoot/utils/football_vocabulary_labels.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/screens/chat_screen.dart';
import 'package:adfoot/screens/offres_form.dart';
import 'package:adfoot/screens/profile_screen.dart';
import 'package:adfoot/services/messaging_policy_service.dart';
import 'package:adfoot/services/route_intent.dart';
import 'package:adfoot/utils/account_role_policy.dart';
import 'package:adfoot/widgets/ad_app_bar.dart';
import 'package:adfoot/widgets/ad_button.dart';
import 'package:adfoot/widgets/ad_dialogs.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/ad_owner_tag.dart';
import 'package:adfoot/widgets/ad_opportunity_status_badge.dart';
import 'package:adfoot/widgets/ad_state_panel.dart';
import 'package:adfoot/widgets/ad_system_notice.dart';
import 'package:adfoot/widgets/contact_intake_sheet.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:intl/intl.dart';

// Palette
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/theme/ad_tokens.dart';

part 'offre_screen_widgets.dart';

class OffreScreen extends StatefulWidget {
  const OffreScreen({super.key, this.showAppBar = true});

  /// False when a host already provides the chrome.
  ///
  /// This screen is one of two tabs inside `OpportunitiesScreen`, which owns
  /// the title and the tab bar; keeping its own app bar there would stack two
  /// headers on top of each other. Default true, so nothing changes for a
  /// caller that shows it on its own.
  final bool showAppBar;

  @override
  State<OffreScreen> createState() => _OffreScreenState();
}

class _OffreScreenState extends State<OffreScreen> {
  final OffreController offreController = Get.find<OffreController>();
  final UserController userController = Get.find<UserController>();
  final ChatController chatController = Get.find<ChatController>();

  final TextEditingController _searchController = TextEditingController();

  String _selectedStatus = 'tous';
  final String _selectedRole = 'tous';
  String _sort = 'recentes';
  bool _onlyMine = false;
  bool _onlyExpiringSoon = false;

  /// Le poste demande, ou null pour « tous ».
  ///
  /// Le seul des trois criteres footballistiques qui parte au serveur, via
  /// `OffreController.setPositionFilter`. Les deux autres se posent sur la
  /// page deja chargee : Firestore n'accepte qu'un seul champ tableau par
  /// index composite, et `ageCategories` en est un second.
  FootballPosition? _selectedPosition;

  /// La categorie d'age demandee, filtree sur la page.
  AgeCategory? _selectedCategory;

  /// Le niveau de structure demande, filtre sur la page.
  ClubLevel? _selectedLevel;

  /// Anti-spam: only one view counted per offer per session.
  final Set<String> _viewedOffres = <String>{};
  final Set<String> _pendingOfferActions = <String>{};
  AdSystemNoticeData? _systemNotice;
  bool _hasCapturedRouteNotice = false;
  static const int _expiringSoonDays = 7;

  String _normalizeStatus(String rawStatus) {
    final value = rawStatus.trim().toLowerCase();
    switch (value) {
      case 'ouverte':
        return 'ouverte';
      case 'fermee':
      case 'fermée':
        return 'fermee';
      case 'archivee':
      case 'archivée':
        return 'archivee';
      case 'brouillon':
        return 'brouillon';
      default:
        return value;
    }
  }

  @override
  void initState() {
    super.initState();
    final activePositions = offreController.positionFilter;
    if (activePositions.isNotEmpty) {
      _selectedPosition = activePositions.first;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _captureRouteSystemNotice();
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: widget.showAppBar
          ? AdAppBar(
              title: l10n.opportunitiesOffersTab,
              subtitle: l10n.offreSubtitle,
              showBottomDivider: true,
            )
          : null,
      body: Obx(() {
        final currentUser = userController.user;
        final allOffres = offreController.offres;
        final offres = _filteredOffres(allOffres, currentUser);
        final canLoadMoreOffres = offreController.hasMoreOffres;

        // Le poste est le seul filtre servi par la requete : il vide donc
        // `allOffres` lui-meme, et un fil vide cesse de vouloir dire « il n'y
        // a pas d'offre ». Sans cette distinction l'ecran annoncait « aucune
        // offre disponible » -- et, plus grave, retirait la barre de filtres,
        // laissant l'utilisateur devant un fil vide sans aucun moyen de
        // revenir sur le poste qu'il venait de choisir.
        final hasServerFilter = _selectedPosition != null;

        if (offreController.isLoading && allOffres.isEmpty) {
          if (!hasServerFilter) {
            return _buildSkeletons();
          }
          return Column(
            children: [
              _buildSystemNoticeSlot(),
              _buildFilters(currentUser),
              Expanded(child: _buildSkeletons()),
            ],
          );
        }

        if (allOffres.isEmpty && !hasServerFilter) {
          return Column(
            children: [
              _buildSystemNoticeSlot(),
              Expanded(
                child: _buildEmptyState(currentUser, filteredOut: false),
              ),
            ],
          );
        }

        return Column(
          children: [
            _buildSystemNoticeSlot(),
            _buildFilters(currentUser),
            Expanded(
              child: offres.isEmpty
                  ? _buildEmptyState(
                      currentUser,
                      filteredOut: true,
                      canLoadMore: canLoadMoreOffres,
                      isLoadingMore: offreController.isLoadingMore,
                    )
                  : ListView.builder(
                      itemCount: offres.length + (canLoadMoreOffres ? 1 : 0),
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
                      itemBuilder: (context, index) {
                        if (index == offres.length) {
                          return _buildLoadMoreFooter();
                        }

                        final cs = Theme.of(context).colorScheme;
                        final offre = offres[index];

                        // =========================================================
                        // View increment with anti-rebuild protection.
                        // =========================================================
                        if (currentUser != null &&
                            currentUser.uid != offre.recruteur.uid &&
                            !_viewedOffres.contains(offre.id)) {
                          _viewedOffres.add(offre.id);

                          // Fire-and-forget to keep UI responsive.
                          offreController.incrementVues(
                            offre: offre,
                            viewer: currentUser,
                          );
                        }

                        final isOwner = currentUser?.uid == offre.recruteur.uid;
                        final isPostulable =
                            currentUser?.role == 'joueur' &&
                            currentUser?.isMinorProfile != true &&
                            _normalizeStatus(offre.statut) == 'ouverte';

                        return Card(
                          color: AdColors.surfaceCard,
                          clipBehavior: Clip.antiAlias,
                          margin: const EdgeInsets.only(bottom: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(AdRadius.lg),
                            side: BorderSide(color: AdColors.cardHairline),
                          ),
                          elevation: 0,
                          child: InkWell(
                            onTap: () => _showOfferDetails(
                              context,
                              offre,
                              isOwner,
                              isPostulable,
                              currentUser,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(16.0),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.center,
                                    children: [
                                      Expanded(
                                        child: isOwner
                                            ? AdOwnerTag(
                                                label: l10n.offreOwnerTag,
                                              )
                                            : AdCompactIdentityRow(
                                                user: offre.recruteur,
                                              ),
                                      ),
                                      const SizedBox(width: 8),
                                      AdOpportunityStatusBadge.offer(
                                        status: offre.statut,
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    offre.titre,
                                    style: TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.w800,
                                      color: cs.onSurface,
                                      height: 1.18,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    offre.description,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 14,
                                      color: AdColors.onSurfaceMuted,
                                      height: 1.35,
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: [
                                      if (offreController.isLoading)
                                        const Padding(
                                          padding: EdgeInsets.only(bottom: 8),
                                          child: LinearProgressIndicator(
                                            minHeight: 2,
                                          ),
                                        ),
                                      if (offre.positionCodes.isNotEmpty)
                                        _buildChip(
                                          Icons.sports_soccer,
                                          offre.positionCodes
                                              .map((p) => p.label(l10n))
                                              .join(' · '),
                                        ),
                                      if (offre.ageCategories.isNotEmpty)
                                        _buildChip(
                                          Icons.groups_outlined,
                                          offre.ageCategories
                                              .map((c) => c.label(l10n))
                                              .join(' · '),
                                        ),
                                      if (offre.clubLevel != null)
                                        _buildChip(
                                          Icons.star_border,
                                          offre.clubLevel!.label(l10n),
                                        ),
                                      if (offre.localisation?.isNotEmpty ??
                                          false)
                                        _buildChip(
                                          Icons.place_outlined,
                                          offre.localisation!,
                                        ),
                                      if (offre.remuneration?.isNotEmpty ??
                                          false)
                                        _buildChip(
                                          Icons.payments_outlined,
                                          offre.remuneration!,
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 10),
                                  _buildOfferMetaFooterRow(offre),
                                  const SizedBox(height: 10),
                                  _buildActionButtons(
                                    context,
                                    offre,
                                    isOwner,
                                    isPostulable,
                                    currentUser,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        );
      }),
      // Only when this screen stands on its own. Inside `OpportunitiesScreen`
      // the navigation bar's Publier button already creates, and two create
      // buttons fifty pixels apart is worse than the extra tap either saves.
      floatingActionButton: widget.showAppBar ? _buildFloatingButton() : null,
    );
  }

  void _resetFilters() {
    _searchController.clear();
    setState(() {
      _selectedStatus = 'tous';
      _sort = 'recentes';
      _onlyMine = false;
      _onlyExpiringSoon = false;
      _selectedPosition = null;
      _selectedCategory = null;
      _selectedLevel = null;
    });
    // Le poste vit dans la requete, pas dans cet ecran : l'oublier ici
    // laisserait le fil filtre par un poste que plus aucune puce n'affiche.
    offreController.setPositionFilter(const <FootballPosition>[]);
  }

  /// Applique le poste, qui est le seul filtre servi par le serveur.
  void _setPositionFilter(FootballPosition? position) {
    setState(() => _selectedPosition = position);
    offreController.setPositionFilter(
      position == null
          ? const <FootballPosition>[]
          : <FootballPosition>[position],
    );
  }

  void _captureRouteSystemNotice() {
    if (!mounted || _hasCapturedRouteNotice) return;
    _hasCapturedRouteNotice = true;

    // Read once for the whole route, not once per `State`. Inside
    // `OpportunitiesScreen` this screen is disposed and rebuilt every time
    // the user leaves the tab and comes back, while `Get.arguments` keeps the
    // notice for the life of `/main` — so "Offre publiée" was announced again
    // on every visit, long after the offer had been published.
    final args = RouteIntent.readOnce('offer_notice');
    if (args == null) return;

    final message = args['offerSystemNoticeMessage']?.toString().trim();
    if (message == null || message.isEmpty) return;

    final l10n = AppLocalizations.of(context)!;
    final title = args['offerSystemNoticeTitle']?.toString().trim();
    final kind = args['offerSystemNoticeKind']?.toString().trim();
    _showSystemNotice(
      title: title == null || title.isEmpty
          ? l10n.commonActionConfirmedTitle
          : title,
      message: message,
      tone: kind == 'info'
          ? AdSystemNoticeTone.info
          : AdSystemNoticeTone.success,
    );
  }

  Future<void> _openCreateOfferForm() async {
    final result = await Get.to(() => const OffreFormScreen());
    _handleOfferFormResult(result);
  }

  Future<void> _openEditOfferForm(Offre offre) async {
    final result = await Get.to(
      () => const OffreFormScreen(),
      arguments: offre,
    );
    _handleOfferFormResult(result);
  }

  void _handleOfferFormResult(Object? result) {
    if (result == null || !mounted) return;
    final l10n = AppLocalizations.of(context)!;

    if (result is OffreFormResult) {
      _showSystemNotice(
        title: result.title,
        message: result.message,
        tone: result.kind == 'info'
            ? AdSystemNoticeTone.info
            : AdSystemNoticeTone.success,
      );
      return;
    }

    if (result is Map) {
      final message = result['offerSystemNoticeMessage']?.toString().trim();
      if (message == null || message.isEmpty) return;
      final title = result['offerSystemNoticeTitle']?.toString().trim();
      final kind = result['offerSystemNoticeKind']?.toString().trim();
      _showSystemNotice(
        title: title == null || title.isEmpty
            ? l10n.commonActionConfirmedTitle
            : title,
        message: message,
        tone: kind == 'info'
            ? AdSystemNoticeTone.info
            : AdSystemNoticeTone.success,
      );
      return;
    }

    if (result == true) {
      _showSystemNotice(
        title: l10n.offreSavedTitle,
        message: l10n.offreListUpdatedMessage,
      );
    }
  }

  void _showSystemNotice({
    required String title,
    required String message,
    AdSystemNoticeTone tone = AdSystemNoticeTone.success,
  }) {
    final resolvedTitle = title.trim();
    final resolvedMessage = message.trim();
    if (!mounted || resolvedMessage.isEmpty) return;
    final l10n = AppLocalizations.of(context)!;

    setState(() {
      _systemNotice = AdSystemNoticeData(
        title: resolvedTitle.isEmpty
            ? l10n.commonActionConfirmedTitle
            : resolvedTitle,
        message: resolvedMessage,
        tone: tone,
      );
    });
  }

  void _dismissSystemNotice() {
    if (!mounted || _systemNotice == null) return;
    setState(() => _systemNotice = null);
  }

  void _handleActionResponse(
    ActionResponse response, {
    required String successTitle,
  }) {
    if (response.toast == ToastLevel.none) {
      return;
    }

    if (response.success) {
      _showSystemNotice(title: successTitle, message: response.message);
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    if (response.toast == ToastLevel.info) {
      AdFeedback.info(l10n.commonInfoTitle, response.message);
      return;
    }

    AdFeedback.error(l10n.profileActionErrorTitle, response.message);
  }

  bool get _hasActiveFilters {
    return _searchController.text.trim().isNotEmpty ||
        _selectedStatus != 'tous' ||
        _sort != 'recentes' ||
        _onlyMine ||
        _onlyExpiringSoon ||
        _selectedPosition != null ||
        _selectedCategory != null ||
        _selectedLevel != null;
  }

  String _offerActionKey(Offre offre, String action) => '${offre.id}:$action';

  bool _isOfferActionPending(Offre offre, String action) {
    return _pendingOfferActions.contains(_offerActionKey(offre, action));
  }

  Future<ActionResponse?> _runOfferAction({
    required Offre offre,
    required String action,
    required Future<ActionResponse> Function() task,
  }) async {
    final key = _offerActionKey(offre, action);
    if (_pendingOfferActions.contains(key)) {
      return null;
    }

    if (mounted) {
      setState(() => _pendingOfferActions.add(key));
    } else {
      _pendingOfferActions.add(key);
    }

    try {
      return await task();
    } finally {
      if (mounted) {
        setState(() => _pendingOfferActions.remove(key));
      } else {
        _pendingOfferActions.remove(key);
      }
    }
  }

  DateTime _dateOnly(DateTime date) {
    return DateTime(date.year, date.month, date.day);
  }

  int _daysUntilEnd(Offre offre) {
    return _dateOnly(offre.dateFin)
        .difference(_dateOnly(DateTime.now()))
        .inDays;
  }

  bool _isExpired(Offre offre) {
    return _daysUntilEnd(offre) < 0;
  }

  bool _isExpiringSoon(Offre offre) {
    final days = _daysUntilEnd(offre);
    return days >= 0 && days <= _expiringSoonDays;
  }

  bool _isOfferOpenForApplications(Offre offre) {
    return _normalizeStatus(offre.statut) == 'ouverte' && !_isExpired(offre);
  }

  String _expirySummary(Offre offre) {
    final l10n = AppLocalizations.of(context)!;
    final days = _daysUntilEnd(offre);
    if (days < 0) return l10n.offreExpiredLabel;
    if (days == 0) return l10n.offreLastDayLabel;
    if (days == 1) return l10n.offreExpiresTomorrowLabel;
    if (days <= _expiringSoonDays) return l10n.offreExpiresInDaysLabel(days);
    return l10n.offreDaysRemainingLabel(days);
  }

  // =========================================================
  // Filtering / sorting
  // =========================================================
  List<Offre> _filteredOffres(List<Offre> source, AppUser? currentUser) {
    final query = _searchController.text.toLowerCase().trim();
    final blockController = Get.isRegistered<BlockController>()
        ? Get.find<BlockController>()
        : null;
    final blockedUids = blockController?.blockedPairUids;

    List<Offre> filtered = source.where((o) {
      if (blockedUids != null && blockedUids.contains(o.recruteur.uid)) {
        return false;
      }
      final matchesSearch =
          query.isEmpty ||
          o.titre.toLowerCase().contains(query) ||
          o.description.toLowerCase().contains(query) ||
          // Les libelles, pas les codes : personne ne tape « CB » dans une
          // barre de recherche, et un code affiche nulle part ne peut pas
          // etre recherche.
          //
          // Les deux langues, et non celle de l'interface : un recruteur qui
          // bascule en anglais ne doit pas perdre les offres qu'il trouvait
          // la veille en tapant « gardien ».
          o.positionCodes.any((p) => matchesAnyLabel(p.searchLabels, query)) ||
          o.ageCategories.any((c) => matchesAnyLabel(c.searchLabels, query)) ||
          matchesAnyLabel(
            o.clubLevel?.searchLabels ?? const <String>[],
            query,
          ) ||
          (o.localisation ?? '').toLowerCase().contains(query) ||
          (o.remuneration ?? '').toLowerCase().contains(query) ||
          o.recruteur.nom.toLowerCase().contains(query) ||
          o.recruteur.role.toLowerCase().contains(query);

      final matchesStatus = _selectedStatus == 'tous'
          ? true
          : _normalizeStatus(o.statut) == _selectedStatus;

      final matchesRole = _selectedRole == 'tous'
          ? true
          : o.recruteur.role == _selectedRole;

      final matchesMine =
          !_onlyMine ||
          (currentUser != null && o.recruteur.uid == currentUser.uid);

      final matchesExpiring = !_onlyExpiringSoon || _isExpiringSoon(o);

      // La categorie et le niveau se posent ici, pas dans la requete : un
      // index composite n'accepte qu'un seul champ tableau, et le poste
      // occupe deja cette place. Sur une page bornee a quarante documents,
      // le cout est nul.
      final matchesCategory =
          _selectedCategory == null ||
          o.ageCategories.contains(_selectedCategory);

      final matchesLevel =
          _selectedLevel == null || o.clubLevel == _selectedLevel;

      return matchesSearch &&
          matchesStatus &&
          matchesRole &&
          matchesMine &&
          matchesExpiring &&
          matchesCategory &&
          matchesLevel;
    }).toList();

    if (_sort == 'fin') {
      filtered.sort((a, b) => a.dateFin.compareTo(b.dateFin));
    } else {
      filtered.sort((a, b) => b.dateCreation.compareTo(a.dateCreation));
    }

    return filtered;
  }

  // =========================================================
  // UI builders
  // =========================================================
  Widget _buildSkeletons() {
    return ListView.builder(
      itemCount: 3,
      padding: const EdgeInsets.all(12),
      itemBuilder: (_, _) => Card(
        color: AdColors.surfaceCard,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: AdColors.divider),
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(height: 14, width: 120, color: AdColors.surfaceCardAlt),
              const SizedBox(height: 10),
              Container(
                height: 16,
                width: double.infinity,
                color: AdColors.surfaceCardAlt,
              ),
              const SizedBox(height: 8),
              Container(
                height: 16,
                width: double.infinity,
                color: AdColors.surfaceCardAlt,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSystemNoticeSlot() {
    final notice = _systemNotice;

    return AnimatedSwitcher(
      duration: AdMotion.normal,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      child: notice == null
          ? const SizedBox.shrink(key: ValueKey<String>('offer-notice-empty'))
          : Padding(
              key: ValueKey<String>(
                'offer-notice-${notice.title}-${notice.message}',
              ),
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              child: AdSystemNotice(
                notice: notice,
                onDismiss: _dismissSystemNotice,
              ),
            ),
    );
  }

  Widget _buildEmptyState(
    dynamic currentUser, {
    required bool filteredOut,
    bool canLoadMore = false,
    bool isLoadingMore = false,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final isPublisher = isOpportunityPublisherRole(currentUser?.role);
    final shouldLoadMore = filteredOut && canLoadMore;
    final actionLabel = shouldLoadMore
        ? isLoadingMore
              ? l10n.offreLoadingEllipsis
              : l10n.offreLoadMoreButton
        : filteredOut
        ? l10n.offreResetFiltersAction
        : isPublisher
        ? l10n.offreCreateAction
        : l10n.offreExploreVideosAction;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: AdStatePanel(
          icon: Icons.search_off,
          title: filteredOut
              ? l10n.offreNoResultsTitle
              : l10n.offreNoneAvailableTitle,
          message: filteredOut
              ? l10n.offreNoResultsMessage
              : isPublisher
              ? l10n.offreNoneAvailablePublisherMessage
              : l10n.offreNoneAvailableViewerMessage,
          action: AdButton(
            expanded: false,
            label: actionLabel,
            loading: shouldLoadMore && isLoadingMore,
            leading: shouldLoadMore ? Icons.expand_more_rounded : null,
            onPressed: isLoadingMore
                ? null
                : () {
                    if (shouldLoadMore) {
                      offreController.loadMoreOffres();
                      return;
                    }

                    if (filteredOut) {
                      _resetFilters();
                      return;
                    }

                    if (isPublisher) {
                      _openCreateOfferForm();
                      return;
                    }

                    Get.offAllNamed(AppRoutes.main, arguments: {'tab': 0});
                  },
          ),
        ),
      ),
    );
  }

  Widget _buildLoadMoreFooter() {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 18),
      child: Center(
        child: AdButton(
          expanded: false,
          kind: AdButtonKind.outline,
          size: AdButtonSize.compact,
          leading: Icons.expand_more_rounded,
          loading: offreController.isLoadingMore,
          label: offreController.isLoadingMore
              ? l10n.offreLoadingEllipsis
              : l10n.offreLoadMoreButton,
          onPressed: offreController.isLoadingMore
              ? null
              : () {
                  offreController.loadMoreOffres();
                },
        ),
      ),
    );
  }

  /// L'enveloppe commune des menus de la barre de filtres.
  Widget _buildDropdownShell({required Widget child}) {
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: AdColors.surfaceCard,
        borderRadius: BorderRadius.circular(AdRadius.pill),
        border: Border.all(color: AdColors.divider),
      ),
      child: DropdownButtonHideUnderline(child: child),
    );
  }

  /// Un menu « tous, ou une valeur » sur un vocabulaire footballistique.
  ///
  /// Les libelles, jamais les codes : personne ne choisit « LB » dans une
  /// liste, et c'est deja la regle que suit la recherche plein texte.
  Widget _buildFilterDropdown<T extends Object>({
    required T? value,
    required String allLabel,
    required List<T> values,
    required String Function(T value) labelOf,
    required ValueChanged<T?> onChanged,
  }) {
    final cs = Theme.of(context).colorScheme;

    return _buildDropdownShell(
      child: DropdownButton<T?>(
        value: value,
        underline: const SizedBox.shrink(),
        dropdownColor: AdColors.surfaceCard,
        style: TextStyle(color: cs.onSurface, fontWeight: FontWeight.w600),
        items: <DropdownMenuItem<T?>>[
          DropdownMenuItem<T?>(value: null, child: Text(allLabel)),
          for (final entry in values)
            DropdownMenuItem<T?>(value: entry, child: Text(labelOf(entry))),
        ],
        onChanged: onChanged,
      ),
    );
  }

  Widget _buildFilters(AppUser? currentUser) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      decoration: const BoxDecoration(
        color: AdColors.surfaceAlt,
        border: Border(bottom: BorderSide(color: AdColors.divider)),
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            children: [
              TextField(
                controller: _searchController,
                onChanged: (_) => setState(() {}),
                style: TextStyle(color: cs.onSurface),
                decoration: InputDecoration(
                  hintText: l10n.offreSearchHint,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 12,
                  ),
                  prefixIcon: const Icon(Icons.search),
                  prefixIconConstraints: const BoxConstraints(
                    minWidth: 42,
                    minHeight: 42,
                  ),
                  suffixIcon: _searchController.text.trim().isEmpty
                      ? null
                      : IconButton(
                          tooltip: l10n.offreClearSearchTooltip,
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () {
                            _searchController.clear();
                            setState(() {});
                          },
                        ),
                  // Keep theme-driven input styling.
                ),
              ),
              const SizedBox(height: 6),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _FilterChip(
                      label: l10n.offreFilterAllLabel,
                      selected: _selectedStatus == 'tous',
                      onTap: () => setState(() => _selectedStatus = 'tous'),
                    ),
                    _FilterChip(
                      label: l10n.offreFilterOpenLabel,
                      selected: _selectedStatus == 'ouverte',
                      onTap: () => setState(() => _selectedStatus = 'ouverte'),
                    ),
                    _FilterChip(
                      label: l10n.offreFilterClosedLabel,
                      selected: _selectedStatus == 'fermee',
                      onTap: () => setState(() => _selectedStatus = 'fermee'),
                    ),
                    _FilterChip(
                      label: l10n.offreFilterArchivedLabel,
                      selected: _selectedStatus == 'archivee',
                      onTap: () => setState(() => _selectedStatus = 'archivee'),
                    ),
                    if (currentUser != null) ...[
                      const SizedBox(width: 8),
                      _FilterChip(
                        label: l10n.offreFilterMineLabel,
                        selected: _onlyMine,
                        onTap: () => setState(() => _onlyMine = !_onlyMine),
                      ),
                    ],
                    _FilterChip(
                      label: l10n.offreFilterExpiringSoonLabel,
                      selected: _onlyExpiringSoon,
                      onTap: () => setState(
                        () => _onlyExpiringSoon = !_onlyExpiringSoon,
                      ),
                    ),
                    const SizedBox(width: 12),
                    // Poste, categorie et niveau : le vocabulaire que l'offre
                    // porte deja, et que le fil ne savait trier que par une
                    // recherche plein texte sur les libelles affiches.
                    _buildFilterDropdown<FootballPosition>(
                      value: _selectedPosition,
                      allLabel: l10n.offreAllPositionsLabel,
                      values: FootballPosition.values,
                      labelOf: (position) => position.label(l10n),
                      onChanged: _setPositionFilter,
                    ),
                    const SizedBox(width: 8),
                    _buildFilterDropdown<AgeCategory>(
                      value: _selectedCategory,
                      allLabel: l10n.offreAllCategoriesLabel,
                      values: AgeCategory.values,
                      labelOf: (category) => category.label(l10n),
                      onChanged: (value) =>
                          setState(() => _selectedCategory = value),
                    ),
                    const SizedBox(width: 8),
                    _buildFilterDropdown<ClubLevel>(
                      value: _selectedLevel,
                      allLabel: l10n.offreAllLevelsLabel,
                      values: ClubLevel.values,
                      labelOf: (level) => level.label(l10n),
                      onChanged: (value) =>
                          setState(() => _selectedLevel = value),
                    ),
                    const SizedBox(width: 8),
                    _buildDropdownShell(
                      child: DropdownButton<String>(
                        value: _sort,
                        underline: const SizedBox.shrink(),
                        dropdownColor: AdColors.surfaceCard,
                        style: TextStyle(
                          color: cs.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                        items: [
                          DropdownMenuItem(
                            value: 'recentes',
                            child: Text(l10n.offreSortRecentLabel),
                          ),
                          DropdownMenuItem(
                            value: 'fin',
                            child: Text(l10n.offreSortEndingSoonLabel),
                          ),
                        ],
                        onChanged: (v) {
                          if (v != null) setState(() => _sort = v);
                        },
                      ),
                    ),
                    if (_hasActiveFilters)
                      TextButton.icon(
                        onPressed: _resetFilters,
                        icon: const Icon(Icons.close_rounded, size: 18),
                        label: Text(l10n.commonReset),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildChip(IconData icon, String label) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: AdColors.surfaceCardAlt,
        borderRadius: BorderRadius.circular(AdRadius.pill),
        border: Border.all(color: AdColors.divider),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: cs.primary),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: cs.onSurface,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildValidityRow(Offre offre) {
    final l10n = AppLocalizations.of(context)!;
    final expired = _isExpired(offre);
    final expiringSoon = _isExpiringSoon(offre);
    final color = expired
        ? AdColors.error
        : expiringSoon
        ? AdColors.warning
        : AdColors.onSurfaceMuted;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: AdColors.surfaceAlt,
        borderRadius: BorderRadius.circular(AdRadius.md),
        border: Border.all(color: AdColors.divider),
      ),
      child: Row(
        children: [
          Icon(
            expired ? Icons.timer_off_outlined : Icons.event,
            size: 16,
            color: color,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              l10n.offreValidUntilLabel(
                l10n.offreDateSummaryLabel(
                  DateFormat('dd MMM yyyy').format(offre.dateFin),
                  _expirySummary(offre),
                ),
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                color: color,
                fontWeight: expired || expiringSoon ? FontWeight.w700 : null,
                height: 1.25,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDetailTile(IconData icon, String label, String value) {
    return Container(
      constraints: const BoxConstraints(minWidth: 140),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AdColors.surfaceCardAlt,
        borderRadius: BorderRadius.circular(AdRadius.md),
        border: Border.all(color: AdColors.divider),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 18, color: AdColors.brand),
          const SizedBox(width: 8),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AdColors.onSurfaceMuted,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  value,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AdColors.onSurface,
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    height: 1.2,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDetailSectionTitle(String title) {
    return Text(
      title,
      style: const TextStyle(
        color: AdColors.onSurface,
        fontSize: 15,
        fontWeight: FontWeight.w800,
      ),
    );
  }

  bool _isValidPhotoUrl(String? url) {
    if (url == null) return false;
    final t = url.trim();
    return t.isNotEmpty &&
        (t.startsWith('http://') || t.startsWith('https://'));
  }

  /// Replaces the two separate boxed rows (validity + vues/candidatures
  /// stats) that used to stack under the offer chips -- one lean row
  /// instead of two, without dropping any of the information.
  Widget _buildOfferMetaFooterRow(Offre offre) {
    final l10n = AppLocalizations.of(context)!;
    final expired = _isExpired(offre);
    final expiringSoon = _isExpiringSoon(offre);
    final color = expired
        ? AdColors.error
        : expiringSoon
        ? AdColors.warning
        : AdColors.onSurfaceMuted;

    return Row(
      children: [
        Icon(
          expired ? Icons.timer_off_outlined : Icons.event,
          size: 14,
          color: color,
        ),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            l10n.offreDateSummaryLabel(
              DateFormat('dd MMM yyyy').format(offre.dateFin),
              _expirySummary(offre),
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              color: color,
              fontWeight: expired || expiringSoon
                  ? FontWeight.w700
                  : FontWeight.w600,
            ),
          ),
        ),
        const SizedBox(width: 10),
        const Icon(
          Icons.remove_red_eye_outlined,
          size: 14,
          color: AdColors.onSurfaceMuted,
        ),
        const SizedBox(width: 3),
        Text(
          '${offre.vues ?? 0}',
          style: const TextStyle(
            fontSize: 12.5,
            color: AdColors.onSurfaceMuted,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(width: 10),
        const Icon(
          Icons.group_outlined,
          size: 14,
          color: AdColors.onSurfaceMuted,
        ),
        const SizedBox(width: 3),
        Text(
          '${offre.candidats.length}',
          style: const TextStyle(
            fontSize: 12.5,
            color: AdColors.onSurfaceMuted,
            fontWeight: FontWeight.w700,
          ),
        ),
      ],
    );
  }

  Widget _buildActionButtons(
    BuildContext context,
    Offre offre,
    bool isOwner,
    bool isPostulable,
    AppUser? currentUser,
  ) {
    final l10n = AppLocalizations.of(context)!;
    if (isOwner) {
      final normalizedStatus = _normalizeStatus(offre.statut);
      final statusPending = _isOfferActionPending(offre, 'status');
      final deletePending = _isOfferActionPending(offre, 'delete');
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          DropdownButton<String>(
            value: normalizedStatus,
            dropdownColor: AdColors.surfaceCard,
            items: [
              DropdownMenuItem(
                value: 'brouillon',
                child: Text(l10n.offreStatusDraftLabel),
              ),
              DropdownMenuItem(
                value: 'ouverte',
                child: Text(l10n.offreStatusOpenLabel),
              ),
              DropdownMenuItem(
                value: 'fermee',
                child: Text(l10n.offreStatusClosedLabel),
              ),
              DropdownMenuItem(
                value: 'archivee',
                child: Text(l10n.offreStatusArchivedLabel),
              ),
            ],
            onChanged: statusPending
                ? null
                : (v) async {
                    if (v != null) {
                      if (v == normalizedStatus) return;
                      if (currentUser == null) {
                        AdFeedback.error(
                          l10n.profileActionErrorTitle,
                          l10n.commonUserNotFoundMessage,
                        );
                        return;
                      }
                      final response = await _runOfferAction(
                        offre: offre,
                        action: 'status',
                        task: () => offreController.changerStatut(
                          offre,
                          v,
                          currentUser,
                        ),
                      );
                      if (response != null) {
                        _handleActionResponse(
                          response,
                          successTitle: l10n.offreStatusUpdatedTitle,
                        );
                      }
                    }
                  },
          ),
          if (statusPending)
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          AdButton(
            onPressed: () => _showCandidats(context, offre),
            leading: Icons.group,
            label: l10n.offreViewCandidatesButton,
            size: AdButtonSize.compact,
            expanded: false,
          ),
          if (deletePending)
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else
            PopupMenuButton<String>(
              tooltip: l10n.offreMoreActionsTooltip,
              icon: const Icon(
                Icons.more_vert_rounded,
                color: AdColors.onSurfaceMuted,
              ),
              color: AdColors.surfaceCard,
              onSelected: (value) {
                if (value == 'edit') {
                  _openEditOfferForm(offre);
                } else if (value == 'delete') {
                  _confirmDelete(context, offre);
                }
              },
              itemBuilder: (context) => [
                PopupMenuItem(
                  value: 'edit',
                  child: Row(
                    children: [
                      const Icon(Icons.edit_outlined, size: 18),
                      const SizedBox(width: 10),
                      Text(l10n.offreEditAction),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'delete',
                  child: Row(
                    children: [
                      const Icon(
                        Icons.delete_outline_rounded,
                        size: 18,
                        color: AdColors.error,
                      ),
                      const SizedBox(width: 10),
                      Text(
                        l10n.settingsDeleteAction,
                        style: const TextStyle(color: AdColors.error),
                      ),
                    ],
                  ),
                ),
              ],
            ),
        ],
      );
    }

    if (isPostulable) {
      final bool inscrit = offre.candidats.any(
        (c) => c.uid == currentUser?.uid,
      );
      final expired = _isExpired(offre);
      final candidatePending = _isOfferActionPending(offre, 'candidate');
      final canSubmitCandidateAction =
          !candidatePending && (inscrit || _isOfferOpenForApplications(offre));

      return Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          AdButton(
            onPressed: canSubmitCandidateAction
                ? () async {
                    if (currentUser == null) {
                      AdFeedback.error(
                        l10n.profileActionErrorTitle,
                        l10n.commonUserNotFoundMessage,
                      );
                      return;
                    }

                    final response = await _runOfferAction(
                      offre: offre,
                      action: 'candidate',
                      task: () => inscrit
                          ? offreController.seDesinscrireOffre(
                              currentUser,
                              offre,
                            )
                          : offreController.postulerOffre(currentUser, offre),
                    );

                    if (response != null) {
                      _handleActionResponse(
                        response,
                        successTitle: inscrit
                            ? l10n.offreApplicationWithdrawnTitle
                            : l10n.offreApplicationSentTitle,
                      );
                    }
                  }
                : null,
            loading: candidatePending,
            leading: inscrit
                ? Icons.person_remove_outlined
                : Icons.send_outlined,
            label: inscrit
                ? l10n.offreUnsubscribeButton
                : expired
                ? l10n.offreExpiredButtonLabel
                : l10n.offreApplyButton,
            kind: inscrit ? AdButtonKind.outline : AdButtonKind.primary,
            size: AdButtonSize.compact,
            expanded: false,
          ),
          AdButton(
            onPressed: () => _openOfferChat(offre.recruteur, offre),
            leading: Icons.chat_bubble_outline,
            label: l10n.offreContactButton,
            kind: AdButtonKind.tonal,
            size: AdButtonSize.compact,
            expanded: false,
          ),
        ],
      );
    }

    if (currentUser != null && currentUser.uid != offre.recruteur.uid) {
      return AdButton(
        onPressed: () => _openOfferChat(offre.recruteur, offre),
        leading: Icons.chat_bubble_outline,
        label: l10n.offreContactButton,
        kind: AdButtonKind.tonal,
        size: AdButtonSize.compact,
        expanded: false,
      );
    }

    return const SizedBox.shrink();
  }

  Widget _buildFloatingButton() {
    final currentUser = userController.user;
    if (isOpportunityPublisherRole(currentUser?.role)) {
      return FloatingActionButton(
        onPressed: () {
          _openCreateOfferForm();
        },
        backgroundColor: AdColors.brand,
        foregroundColor: AdColors.brandOn,
        child: const Icon(Icons.add),
      );
    }
    return const SizedBox.shrink();
  }

  Future<void> _confirmDelete(BuildContext context, Offre offre) async {
    if (_isOfferActionPending(offre, 'delete')) return;
    final l10n = AppLocalizations.of(context)!;

    final confirmed = await AdDialogs.confirm(
      context: context,
      title: l10n.offreConfirmDeleteTitle,
      message: l10n.offreConfirmDeleteMessage,
      confirmLabel: l10n.settingsDeleteAction,
      cancelLabel: l10n.commonCancel,
      danger: true,
    );
    if (!confirmed) return;

    final currentUser = userController.user;
    if (currentUser == null) {
      AdFeedback.error(
        l10n.profileActionErrorTitle,
        l10n.commonUserNotFoundMessage,
      );
      return;
    }

    final response = await _runOfferAction(
      offre: offre,
      action: 'delete',
      task: () => offreController.supprimerOffre(offre.id, currentUser, offre),
    );
    if (response == null) return;

    if (response.success) {
      if (Get.isBottomSheetOpen ?? false) {
        Get.back();
      }
      _showSystemNotice(
        title: l10n.offreDeletedTitle,
        message: response.message.trim().isEmpty
            ? l10n.offreDeletedMessage
            : response.message,
      );
    } else if (response.toast == ToastLevel.none) {
      return;
    } else {
      AdFeedback.error(l10n.profileActionErrorTitle, response.message);
    }
  }

  Future<void> _openOfferChat(
    AppUser otherUser,
    Offre offre, {
    String sourceLabel = '',
  }) async {
    final l10n = AppLocalizations.of(context)!;
    final resolvedSourceLabel = sourceLabel.isEmpty
        ? ContactContext.labelForType(ContactContextType.offer)
        : sourceLabel;
    final current = userController.user;
    if (current == null) {
      AdFeedback.error(
        l10n.profileActionErrorTitle,
        l10n.commonUserNotFoundMessage,
      );
      return;
    }

    if (current.uid == otherUser.uid) {
      await Get.to(() => ProfileScreen(uid: current.uid, isReadOnly: false));
      return;
    }

    if (!current.allowMessages || !otherUser.allowMessages) {
      AdFeedback.warning(
        l10n.profileMessagingDisabledTitle,
        !current.allowMessages
            ? l10n.profileMessagingDisabledSenderMessage
            : l10n.profileMessagingDisabledRecipientMessage,
      );
      return;
    }

    try {
      final existingConversationId = await chatController
          .findExistingConversationId(
            currentUserId: current.uid,
            otherUserId: otherUser.uid,
          );

      if (existingConversationId != null && existingConversationId.isNotEmpty) {
        await Get.to(
          () => ChatScreen(
            conversationId: existingConversationId,
            otherUser: otherUser,
          ),
        );
        return;
      }

      final policy = await MessagingPolicyService().fetch();
      if (!policy.canRequestProfileContact(
        otherUser.uid,
        senderUid: current.uid,
        targetIsMinor: otherUser.isMinorProfile,
        senderIsVerifiedRecruiter: current.isVerifiedRecruiter,
      )) {
        AdFeedback.info(
          l10n.messagingMediatedTitle,
          l10n.messagingMediatedMessage,
        );
        return;
      }

      final draft = await Get.bottomSheet<GuidedContactDraft>(
        ContactIntakeSheet(
          currentUser: current,
          otherUser: otherUser,
          context: ContactContext.offer(
            offerId: offre.id,
            title: offre.titre,
            sourceLabel: resolvedSourceLabel,
          ),
        ),
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
      );

      if (draft == null) {
        return;
      }

      final result = await chatController.startGuidedConversation(
        currentUser: current,
        otherUser: otherUser,
        context: draft.context,
        contactReason: draft.reasonCode,
        introMessage: draft.introMessage,
      );

      if (result.createdIntake) {
        AdFeedback.info(
          l10n.offreContactRecordedTitle,
          l10n.offreContactRecordedMessage,
        );
      }

      if (otherUser.isMinorProfile) return;

      // Mediated: the conversation opened is with Adfoot Support, not with
      // `otherUser` -- the "contact recorded" feedback above already told
      // the requester their request was taken into account.
      final partnerUid = result.conversationPartnerUid;
      if (partnerUid != null && partnerUid != otherUser.uid) return;

      final conversationId = result.conversationId.trim();
      if (conversationId.isEmpty) {
        AdFeedback.error(
          l10n.profileActionErrorTitle,
          l10n.selectUserConversationUnavailableMessage,
        );
        return;
      }

      await Get.to(
        () => ChatScreen(conversationId: conversationId, otherUser: otherUser),
      );
    } on ChatFlowException catch (error) {
      AdFeedback.error(l10n.profileActionErrorTitle, error.message);
    } catch (_) {
      AdFeedback.error(
        l10n.profileActionErrorTitle,
        l10n.selectUserStartConversationFailedMessage,
      );
    }
  }

  void _showOfferDetails(
    BuildContext context,
    Offre offre,
    bool isOwner,
    bool isPostulable,
    AppUser? currentUser,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final validPhoto = _isValidPhotoUrl(offre.recruteur.photoProfil);
    final maxHeight = MediaQuery.of(context).size.height * 0.88;

    Get.bottomSheet(
      SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Material(
            color: AdColors.surfaceAlt,
            clipBehavior: Clip.antiAlias,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.vertical(
                top: Radius.circular(AdRadius.xl),
              ),
              side: BorderSide(color: AdColors.divider),
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 42,
                      height: 4,
                      decoration: BoxDecoration(
                        color: AdColors.onSurfaceMuted.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(AdRadius.pill),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (isOwner)
                    Row(
                      children: [
                        AdOwnerTag(label: l10n.offreOwnerTag),
                        const Spacer(),
                        AdOpportunityStatusBadge.offer(status: offre.statut),
                      ],
                    )
                  else
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        GestureDetector(
                          onTap: () {
                            Get.back();
                            Get.to(
                              () => ProfileScreen(
                                uid: offre.recruteur.uid,
                                isReadOnly: true,
                              ),
                            );
                          },
                          child: AdAvatar(
                            radius: 24,
                            backgroundColor: AdColors.surfaceCardAlt,
                            photoUrl: validPhoto
                                ? offre.recruteur.photoProfil
                                : '',
                            fallback: const Icon(
                              Icons.person,
                              color: Colors.white70,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                offre.recruteur.nom,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: AdColors.onSurface,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                offre.recruteur.role,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: AdColors.onSurfaceMuted,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        AdOpportunityStatusBadge.offer(status: offre.statut),
                      ],
                    ),
                  const SizedBox(height: 18),
                  Text(
                    offre.titre,
                    style: const TextStyle(
                      color: AdColors.onSurface,
                      fontSize: 21,
                      fontWeight: FontWeight.w900,
                      height: 1.15,
                    ),
                  ),
                  const SizedBox(height: 10),
                  _buildValidityRow(offre),
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (offre.positionCodes.isNotEmpty)
                        _buildDetailTile(
                          Icons.sports_soccer,
                          offre.positionCodes.length > 1
                              ? l10n.offrePositionsLabelPlural
                              : l10n.offrePositionsLabelSingular,
                          offre.positionCodes
                              .map((p) => p.label(l10n))
                              .join(' · '),
                        ),
                      if (offre.ageCategories.isNotEmpty)
                        _buildDetailTile(
                          Icons.groups_outlined,
                          l10n.offreCategoriesLabel,
                          offre.ageCategories
                              .map((c) => c.label(l10n))
                              .join(' · '),
                        ),
                      if (offre.clubLevel != null)
                        _buildDetailTile(
                          Icons.leaderboard_outlined,
                          l10n.offreLevelLabel,
                          offre.clubLevel!.label(l10n),
                        ),
                      if (offre.localisation?.isNotEmpty ?? false)
                        _buildDetailTile(
                          Icons.place_outlined,
                          l10n.offreLocationLabel,
                          offre.localisation!,
                        ),
                      if (offre.remuneration?.isNotEmpty ?? false)
                        _buildDetailTile(
                          Icons.payments_outlined,
                          l10n.offreCompensationLabel,
                          offre.remuneration!,
                        ),
                      _buildDetailTile(
                        Icons.event_available_outlined,
                        l10n.offreStartDateLabel,
                        DateFormat('dd MMM yyyy').format(offre.dateDebut),
                      ),
                      _buildDetailTile(
                        Icons.group_outlined,
                        l10n.offreApplicationsLabel,
                        '${offre.candidats.length}',
                      ),
                      _buildDetailTile(
                        Icons.remove_red_eye_outlined,
                        l10n.offreViewsLabel,
                        '${offre.vues ?? 0}',
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  _buildDetailSectionTitle(l10n.offreDescriptionLabel),
                  const SizedBox(height: 8),
                  Text(
                    offre.description,
                    style: const TextStyle(
                      color: AdColors.onSurfaceMuted,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 20),
                  const Divider(color: AdColors.divider, height: 1),
                  const SizedBox(height: 16),
                  _buildDetailSectionTitle(l10n.offreActionsLabel),
                  const SizedBox(height: 10),
                  _buildActionButtons(
                    context,
                    offre,
                    isOwner,
                    isPostulable,
                    currentUser,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
    );
  }

  void _showCandidats(BuildContext context, Offre offre) {
    final l10n = AppLocalizations.of(context)!;
    String sort = 'nom';

    Get.bottomSheet(
      StatefulBuilder(
        builder: (context, setState) {
          final sorted = [...offre.candidats];
          if (sort == 'role') {
            sorted.sort((a, b) => a.role.compareTo(b.role));
          } else {
            sorted.sort((a, b) => a.nom.compareTo(b.nom));
          }

          return Material(
            color: AdColors.surfaceAlt,
            clipBehavior: Clip.antiAlias,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.vertical(
                top: Radius.circular(AdRadius.xl),
              ),
              side: BorderSide(color: AdColors.divider),
            ),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        l10n.offreCandidatesListTitle,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      DropdownButton<String>(
                        value: sort,
                        dropdownColor: AdColors.surfaceCard,
                        items: [
                          DropdownMenuItem(
                            value: 'nom',
                            child: Text(l10n.offreSortByNameLabel),
                          ),
                          DropdownMenuItem(
                            value: 'role',
                            child: Text(l10n.offreSortByRoleLabel),
                          ),
                        ],
                        onChanged: (v) => setState(() => sort = v ?? 'nom'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (sorted.isEmpty)
                    Text(l10n.offreNoCandidatesMessage)
                  else
                    ListView.separated(
                      shrinkWrap: true,
                      itemCount: sorted.length,
                      separatorBuilder: (_, _) => const Divider(height: 12),
                      itemBuilder: (_, i) {
                        final candidat = sorted[i];
                        final valid = _isValidPhotoUrl(candidat.photoProfil);

                        return ListTile(
                          tileColor: Colors.transparent,
                          contentPadding: EdgeInsets.zero,
                          leading: AdAvatar(
                            backgroundColor: AdColors.surfaceCardAlt,
                            photoUrl: valid ? candidat.photoProfil : '',
                            fallback: const Icon(Icons.person),
                          ),
                          title: Text(
                            candidat.nom,
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                          subtitle: Text(
                            candidat.role,
                            style: const TextStyle(
                              color: AdColors.onSurfaceMuted,
                            ),
                          ),
                          onTap: () => Get.to(
                            () => ProfileScreen(
                              uid: candidat.uid,
                              isReadOnly: true,
                            ),
                          ),
                          trailing: IconButton(
                            icon: const Icon(Icons.chat_bubble_outline),
                            onPressed: () => _openOfferChat(
                              candidat,
                              offre,
                              sourceLabel: 'offreCandidatesSourceLabel'.tr,
                            ),
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
          );
        },
      ),
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
    );
  }
}
