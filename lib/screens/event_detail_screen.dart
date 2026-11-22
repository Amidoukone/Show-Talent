import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/widgets/ad_avatar.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:intl/intl.dart';

import 'package:adfoot/controller/event_controller.dart';
import 'package:adfoot/controller/chat_controller.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/models/contact_intake.dart';

import 'package:adfoot/models/event.dart';
import 'package:adfoot/models/user.dart';

import 'package:adfoot/screens/event_form_screen.dart';
import 'package:adfoot/screens/profile_screen.dart';
import 'package:adfoot/screens/chat_screen.dart';
import 'package:adfoot/services/messaging_policy_service.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/theme/ad_tokens.dart';
import 'package:adfoot/widgets/ad_app_bar.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/ad_owner_tag.dart';
import 'package:adfoot/widgets/contact_intake_sheet.dart';
import 'package:adfoot/utils/football_vocabulary_labels.dart';

class EventDetailsScreen extends StatelessWidget {
  final Event event;

  const EventDetailsScreen({super.key, required this.event});

  Event _resolveEvent(EventController controller) {
    for (final candidate in controller.events) {
      if (candidate.id == event.id) {
        return candidate;
      }
    }
    return event;
  }

  @override
  Widget build(BuildContext context) {
    return GetBuilder<EventController>(
      builder: (eventController) {
        final currentEvent = _resolveEvent(eventController);
        final AppUser? currentUser = Get.find<UserController>().user;
        final bool isOrganisateur =
            currentUser != null &&
            currentEvent.organisateur.uid == currentUser.uid;
        final cs = Theme.of(context).colorScheme;
        final flyerUrl = (currentEvent.flyerUrl ?? '').trim();
        final l10n = AppLocalizations.of(context)!;

        return Scaffold(
          backgroundColor: cs.surface,
          appBar: AdAppBar(
            title: l10n.eventDetailsTitle,
            subtitle: l10n.eventDetailsSubtitle,
            showBottomDivider: true,
            actions: isOrganisateur
                ? [
                    IconButton(
                      icon: const Icon(Icons.edit),
                      tooltip: l10n.offreEditAction,
                      onPressed: () async {
                        final updated = await Get.to(
                          () => EventFormScreen(event: currentEvent),
                        );
                        if (updated != null) {
                          await Get.find<EventController>().fetchEvents();
                          Get.back(result: updated);
                        }
                      },
                    ),
                  ]
                : null,
          ),
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // La carte de la liste montre l'affiche, la fiche ne la
                // montrait pas -- alors que c'est ici qu'on decide de
                // participer. Meme traitement que dans la liste : 16/9, et un
                // lien casse s'efface au lieu de laisser un cadre vide.
                if (flyerUrl.isNotEmpty) ...[
                  _buildFlyer(flyerUrl),
                  const SizedBox(height: 18),
                ],
                _buildHeader(context, l10n, currentEvent, isOrganisateur),
                const SizedBox(height: 18),
                _buildEventDetails(context, l10n, currentEvent),
                const SizedBox(height: 22),
                _buildParticipantsSection(
                  context,
                  l10n,
                  currentEvent,
                  isOrganisateur,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  // =========================================================
  // 🧑 HEADER ORGANISATEUR
  // =========================================================

  Widget _buildFlyer(String url) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(AdRadius.lg),
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: Image.network(
          url,
          fit: BoxFit.cover,
          // `errorBuilder` est l'ecouteur d'erreur que `NetworkImage` n'a pas :
          // sans lui, une affiche supprimee remonte en FlutterError et
          // AppBootstrap la compterait comme un incident.
          errorBuilder: (context, error, stack) => const SizedBox.shrink(),
        ),
      ),
    );
  }

  Widget _buildHeader(
    BuildContext context,
    AppLocalizations l10n,
    Event currentEvent,
    bool isOrganisateur,
  ) {
    if (isOrganisateur) {
      return Row(
        children: [
          AdOwnerTag(label: l10n.eventOwnerTag),
          const Spacer(),
          _StatusBadge(status: currentEvent.statut),
        ],
      );
    }

    final cs = Theme.of(context).colorScheme;
    final hasPhoto = currentEvent.organisateur.photoProfil.trim().startsWith(
      'http',
    );

    return Row(
      children: [
        GestureDetector(
          onTap: () => Get.to(
            () => ProfileScreen(
              uid: currentEvent.organisateur.uid,
              isReadOnly: true,
            ),
          ),
          child: AdAvatar(
            radius: 26,
            backgroundColor: AdColors.surfaceCardAlt,
            photoUrl: hasPhoto ? currentEvent.organisateur.photoProfil : '',
            fallback: const Icon(Icons.person, color: Colors.white70),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                currentEvent.organisateur.nom.isNotEmpty
                    ? currentEvent.organisateur.nom
                    : l10n.eventOrganizerFallbackLabel,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                currentEvent.organisateur.role,
                style: const TextStyle(
                  color: AdColors.onSurfaceMuted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
        _StatusBadge(status: currentEvent.statut),
      ],
    );
  }

  // =========================================================
  // 📄 DÉTAILS ÉVÉNEMENT
  // =========================================================

  Widget _buildEventDetails(
    BuildContext context,
    AppLocalizations l10n,
    Event currentEvent,
  ) {
    final cs = Theme.of(context).colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          currentEvent.titre,
          style: TextStyle(
            fontSize: 26,
            fontWeight: FontWeight.w900,
            color: cs.onSurface,
            height: 1.1,
          ),
        ),
        const SizedBox(height: 14),
        _buildDetailRow(
          context: context,
          icon: Icons.calendar_today,
          label: l10n.eventDatesLabel,
          value: l10n.eventDateRangeFromToLabel(
            DateFormat('dd MMM yyyy').format(currentEvent.dateDebut),
            DateFormat('dd MMM yyyy').format(currentEvent.dateFin),
          ),
        ),
        const SizedBox(height: 12),
        _buildDetailRow(
          context: context,
          icon: Icons.place_outlined,
          label: l10n.offreLocationLabel,
          value: currentEvent.lieu,
        ),
        // Le vocabulaire footballistique, affiche en libelles et jamais en
        // codes : c'est ce que le joueur lit pour decider s'il se deplace.
        // Absent des anciens evenements, donc chaque ligne est conditionnelle
        // plutot que rendue vide.
        if (currentEvent.positionCodes.isNotEmpty) ...[
          const SizedBox(height: 12),
          _buildDetailRow(
            context: context,
            icon: Icons.sports_soccer_outlined,
            label: l10n.eventPositionsLabel,
            value: currentEvent.positionCodes
                .map((position) => position.label(l10n))
                .join(' · '),
          ),
        ],
        if (currentEvent.ageCategories.isNotEmpty) ...[
          const SizedBox(height: 12),
          _buildDetailRow(
            context: context,
            icon: Icons.cake_outlined,
            label: l10n.offreCategoriesLabel,
            value: currentEvent.ageCategories
                .map((category) => category.label(l10n))
                .join(' · '),
          ),
        ],
        if (currentEvent.clubLevel != null) ...[
          const SizedBox(height: 12),
          _buildDetailRow(
            context: context,
            icon: Icons.leaderboard_outlined,
            label: l10n.offreLevelLabel,
            value: currentEvent.clubLevel!.label(l10n),
          ),
        ],
        const SizedBox(height: 12),
        // « Visibilité : Privé » etait la formulation la plus trompeuse des
        // trois : elle nommait une garantie. Le champ ne decrit que le mode de
        // recrutement des participants ; la fiche est lisible par tout compte
        // actif, quel que soit son etat.
        _buildDetailRow(
          context: context,
          icon: Icons.how_to_reg_outlined,
          label: l10n.eventRegistrationLabel,
          value: currentEvent.estPublic
              ? l10n.eventRegistrationOpenToAllLabel
              : l10n.eventBySelectionLabel,
        ),
        if (currentEvent.capaciteMax != null) ...[
          const SizedBox(height: 12),
          _buildDetailRow(
            context: context,
            icon: Icons.groups,
            label: l10n.eventCapacityLabel,
            value: l10n.eventCapacityValueLabel(
              currentEvent.participants.length,
              currentEvent.capaciteMax!,
            ),
          ),
        ],
        // Le pendant de la tuile « Vues » de la fiche d'offre. Le compteur est
        // ecrit depuis `61e2e54` et ne s'affichait que sur la carte de la
        // liste : l'organisateur qui ouvrait son propre evenement pour en
        // suivre l'audience n'y trouvait rien.
        const SizedBox(height: 12),
        _buildDetailRow(
          context: context,
          icon: Icons.remove_red_eye_outlined,
          label: l10n.offreViewsLabel,
          value: '${currentEvent.views ?? 0}',
        ),
        if (currentEvent.tags != null && currentEvent.tags!.isNotEmpty) ...[
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: currentEvent.tags!
                .map(
                  (tag) => Chip(
                    label: Text(
                      tag,
                      style: TextStyle(
                        color: cs.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    backgroundColor: AdColors.surfaceCard,
                    side: const BorderSide(color: AdColors.divider),
                  ),
                )
                .toList(),
          ),
        ],
        const SizedBox(height: 20),
        Text(
          l10n.offreDescriptionLabel,
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: cs.onSurface,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          currentEvent.description,
          style: TextStyle(fontSize: 15.5, height: 1.55, color: cs.onSurface),
        ),
      ],
    );
  }

  // =========================================================
  // 👥 PARTICIPANTS
  // =========================================================

  Widget _buildParticipantsSection(
    BuildContext context,
    AppLocalizations l10n,
    Event currentEvent,
    bool isOrganisateur,
  ) {
    final cs = Theme.of(context).colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.eventParticipantsTitle,
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: cs.onSurface,
          ),
        ),
        const SizedBox(height: 8),
        if (currentEvent.participants.isEmpty)
          Text(
            l10n.eventNoParticipantsMessage,
            style: const TextStyle(color: AdColors.onSurfaceMuted),
          )
        else
          Column(
            children: currentEvent.participants.take(3).map((p) {
              final hasPhoto = p.photoProfil.trim().startsWith('http');
              return ListTile(
                contentPadding: EdgeInsets.zero,
                leading: AdAvatar(
                  backgroundColor: AdColors.surfaceCardAlt,
                  photoUrl: hasPhoto ? p.photoProfil : '',
                  fallback: const Icon(Icons.person, color: Colors.white70),
                ),
                title: Text(
                  p.nom,
                  style: TextStyle(
                    color: cs.onSurface,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                subtitle: const Text('', style: TextStyle(height: 0)),
                trailing: IconButton(
                  icon: Icon(Icons.chat_bubble_outline, color: cs.primary),
                  onPressed: () => _openChatWith(
                    p,
                    context: ContactContext.event(
                      eventId: currentEvent.id,
                      title: currentEvent.titre,
                      sourceLabel: ContactContext.labelForType(
                        ContactContextType.participants,
                      ),
                    ),
                  ),
                ),
                onTap: () =>
                    Get.to(() => ProfileScreen(uid: p.uid, isReadOnly: true)),
              );
            }).toList(),
          ),
        if (currentEvent.participants.length > 3)
          TextButton(
            onPressed: () => _showParticipants(
              currentEvent.participants,
              contactContext: ContactContext.event(
                eventId: currentEvent.id,
                title: currentEvent.titre,
                sourceLabel: ContactContext.labelForType(
                  ContactContextType.participants,
                ),
              ),
            ),
            child: Text(l10n.eventViewAllParticipantsButton),
          )
        else if (isOrganisateur && currentEvent.participants.isEmpty)
          TextButton(
            onPressed: () => _showParticipants(
              currentEvent.participants,
              contactContext: ContactContext.event(
                eventId: currentEvent.id,
                title: currentEvent.titre,
                sourceLabel: ContactContext.labelForType(
                  ContactContextType.participants,
                ),
              ),
            ),
            child: Text(l10n.eventManageParticipantsButton),
          ),
      ],
    );
  }

  // =========================================================
  // 🔽 MODAL PARTICIPANTS (TRI + CHAT)
  // =========================================================

  void _showParticipants(
    List<AppUser> participants, {
    required ContactContext contactContext,
  }) {
    showModalBottomSheet(
      context: Get.context!,
      backgroundColor: AdColors.surfaceAlt,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => _ParticipantsModal(
        participants: participants,
        contactContext: contactContext,
      ),
    );
  }

  // =========================================================
  // 🧩 HELPERS
  // =========================================================

  Widget _buildDetailRow({
    required BuildContext context,
    required IconData icon,
    required String label,
    required String value,
  }) {
    final cs = Theme.of(context).colorScheme;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: AdColors.onSurfaceMuted),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w800,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                value,
                style: const TextStyle(
                  fontSize: 15.5,
                  color: AdColors.onSurfaceMuted,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  void _openChatWith(AppUser other, {required ContactContext context}) async {
    final l10n = AppLocalizations.of(Get.context!)!;
    final chat = Get.find<ChatController>();

    final current = Get.find<UserController>().user;
    if (current == null) return;
    if (current.uid == other.uid) {
      await Get.to(() => ProfileScreen(uid: current.uid, isReadOnly: false));
      return;
    }

    if (!current.allowMessages || !other.allowMessages) {
      AdFeedback.warning(
        l10n.profileMessagingDisabledTitle,
        !current.allowMessages
            ? l10n.profileMessagingDisabledSenderMessage
            : l10n.profileMessagingDisabledRecipientMessage,
      );
      return;
    }

    try {
      final existingConversationId = await chat.findExistingConversationId(
        currentUserId: current.uid,
        otherUserId: other.uid,
      );

      if (existingConversationId != null && existingConversationId.isNotEmpty) {
        Get.to(
          () => ChatScreen(
            conversationId: existingConversationId,
            otherUser: other,
          ),
        );
        return;
      }

      final policy = await MessagingPolicyService().fetch();
      if (!policy.canRequestProfileContact(
        other.uid,
        senderUid: current.uid,
        targetIsMinor: other.isMinorProfile,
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
          otherUser: other,
          context: context,
        ),
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
      );

      if (draft == null) {
        return;
      }

      final result = await chat.startGuidedConversation(
        currentUser: current,
        otherUser: other,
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

      if (other.isMinorProfile) return;

      Get.to(
        () =>
            ChatScreen(conversationId: result.conversationId, otherUser: other),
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
}
// =========================================================
// 🎨 BADGE STATUT
// =========================================================

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.status});
  final String status;

  String _labelFor(AppLocalizations l10n, String normalized) {
    switch (normalized) {
      case 'ouvert':
        return l10n.eventStatusOpenLabel;
      case 'ferme':
        return l10n.eventStatusClosedLabel;
      case 'archive':
        return l10n.eventStatusArchivedLabel;
      case 'brouillon':
        return l10n.eventStatusDraftLabel;
      default:
        return normalized;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final normalized = Event.normalizeStatus(status);

    Color bg;
    Color fg;

    switch (normalized) {
      case 'ouvert':
        bg = cs.primary.withValues(alpha: 0.15);
        fg = cs.primary;
        break;
      case 'ferme':
        bg = AdColors.error.withValues(alpha: 0.15);
        fg = AdColors.error;
        break;
      case 'archive':
        bg = AdColors.onSurfaceMuted.withValues(alpha: 0.15);
        fg = AdColors.onSurfaceMuted;
        break;
      case 'brouillon':
        bg = AdColors.warning.withValues(alpha: 0.18);
        fg = AdColors.warning;
        break;
      default:
        bg = cs.secondary.withValues(alpha: 0.15);
        fg = cs.secondary;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AdRadius.pill),
        border: Border.all(color: fg.withValues(alpha: 0.3)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: fg, shape: BoxShape.circle),
          ),
          const SizedBox(width: 6),
          Text(
            _labelFor(l10n, normalized),
            style: TextStyle(
              fontWeight: FontWeight.w800,
              fontSize: 12,
              color: fg,
            ),
          ),
        ],
      ),
    );
  }
}

// =========================================================
// 👥 MODAL PARTICIPANTS AVEC TRI
// =========================================================

class _ParticipantsModal extends StatefulWidget {
  final List<AppUser> participants;
  final ContactContext contactContext;

  const _ParticipantsModal({
    required this.participants,
    required this.contactContext,
  });

  @override
  State<_ParticipantsModal> createState() => _ParticipantsModalState();
}

class _ParticipantsModalState extends State<_ParticipantsModal> {
  String sort = 'nom';

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;

    final sorted = [...widget.participants];
    if (sort == 'role') {
      sorted.sort((a, b) => a.role.compareTo(b.role));
    } else {
      sorted.sort((a, b) => a.nom.compareTo(b.nom));
    }

    return SafeArea(
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    l10n.eventParticipantsTitle,
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w900,
                      color: cs.onSurface,
                    ),
                  ),
                  DropdownButton<String>(
                    value: sort,
                    underline: const SizedBox.shrink(),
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
              const SizedBox(height: 8),
              const Divider(color: AdColors.divider),
              if (sorted.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Center(
                    child: Text(
                      l10n.eventNoParticipantsMessage,
                      style: const TextStyle(color: AdColors.onSurfaceMuted),
                    ),
                  ),
                )
              else
                ...sorted.map((p) {
                  final hasPhoto = p.photoProfil.trim().startsWith('http');

                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: AdAvatar(
                      backgroundColor: AdColors.surfaceCardAlt,
                      photoUrl: hasPhoto ? p.photoProfil : '',
                      fallback: const Icon(Icons.person, color: Colors.white70),
                    ),
                    title: Text(
                      p.nom,
                      style: TextStyle(
                        color: cs.onSurface,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    subtitle: Text(
                      p.role,
                      style: const TextStyle(color: AdColors.onSurfaceMuted),
                    ),
                    onTap: () => Get.to(
                      () => ProfileScreen(uid: p.uid, isReadOnly: true),
                    ),
                    trailing: IconButton(
                      icon: Icon(Icons.chat_bubble_outline, color: cs.primary),
                      onPressed: () async {
                        final chat = Get.find<ChatController>();

                        final current = Get.find<UserController>().user;
                        if (current == null) return;
                        if (current.uid == p.uid) {
                          await Get.to(
                            () => ProfileScreen(
                              uid: current.uid,
                              isReadOnly: false,
                            ),
                          );
                          return;
                        }

                        if (!current.allowMessages || !p.allowMessages) {
                          AdFeedback.warning(
                            l10n.profileMessagingDisabledTitle,
                            !current.allowMessages
                                ? l10n.profileMessagingDisabledSenderMessage
                                : l10n.profileMessagingDisabledRecipientMessage,
                          );
                          return;
                        }

                        try {
                          final existingConversationId = await chat
                              .findExistingConversationId(
                                currentUserId: current.uid,
                                otherUserId: p.uid,
                              );

                          if (existingConversationId != null &&
                              existingConversationId.isNotEmpty) {
                            Get.to(
                              () => ChatScreen(
                                conversationId: existingConversationId,
                                otherUser: p,
                              ),
                            );
                            return;
                          }

                          final draft =
                              await Get.bottomSheet<GuidedContactDraft>(
                                ContactIntakeSheet(
                                  currentUser: current,
                                  otherUser: p,
                                  context: widget.contactContext,
                                ),
                                isScrollControlled: true,
                                backgroundColor: Colors.transparent,
                              );

                          if (draft == null) {
                            return;
                          }

                          final result = await chat.startGuidedConversation(
                            currentUser: current,
                            otherUser: p,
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

                          if (p.isMinorProfile) return;

                          Get.to(
                            () => ChatScreen(
                              conversationId: result.conversationId,
                              otherUser: p,
                            ),
                          );
                        } on ChatFlowException catch (error) {
                          AdFeedback.error(
                            l10n.profileActionErrorTitle,
                            error.message,
                          );
                        } catch (_) {
                          AdFeedback.error(
                            l10n.profileActionErrorTitle,
                            l10n.selectUserStartConversationFailedMessage,
                          );
                        }
                      },
                    ),
                  );
                }),
            ],
          ),
        ),
      ),
    );
  }
}
