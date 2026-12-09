import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:get/get.dart';

class ContactContextType {
  ContactContextType._();

  static const String none = 'none';
  static const String profile = 'profile';
  static const String event = 'event';
  static const String participants = 'participants';
  static const String discovery = 'discovery';
  static const String offer = 'offer';
}

class ContactReasonCode {
  ContactReasonCode._();

  static const String opportunity = 'opportunity';
  static const String trial = 'trial';
  static const String application = 'application';
  static const String followUp = 'follow_up';
  static const String information = 'information';
}

class ContactIntakeStatus {
  ContactIntakeStatus._();

  static const String newRequest = 'new';
}

class AgencyFollowUpStatus {
  AgencyFollowUpStatus._();

  static const String newLead = 'new';
  static const String reviewing = 'reviewing';
  static const String inProgress = 'in_progress';
  static const String qualified = 'qualified';
  static const String closed = 'closed';

  static const List<String> values = <String>[
    newLead,
    reviewing,
    inProgress,
    qualified,
    closed,
  ];
}

class ContactContext {
  const ContactContext({
    required this.type,
    this.id,
    this.title,
    this.sourceLabel,
  });

  final String type;
  final String? id;
  final String? title;
  final String? sourceLabel;

  factory ContactContext.profile({required String profileUid, String? title}) {
    return ContactContext(
      type: ContactContextType.profile,
      id: profileUid.trim(),
      title: title?.trim(),
      sourceLabel: labelForType(ContactContextType.profile),
    );
  }

  factory ContactContext.event({
    required String eventId,
    String? title,
    String? sourceLabel,
  }) {
    return ContactContext(
      type: ContactContextType.event,
      id: eventId.trim(),
      title: title?.trim(),
      sourceLabel: sourceLabel?.trim().isNotEmpty == true
          ? sourceLabel!.trim()
          : labelForType(ContactContextType.event),
    );
  }

  factory ContactContext.offer({
    required String offerId,
    String? title,
    String? sourceLabel,
  }) {
    return ContactContext(
      type: ContactContextType.offer,
      id: offerId.trim(),
      title: title?.trim(),
      sourceLabel: sourceLabel?.trim().isNotEmpty == true
          ? sourceLabel!.trim()
          : labelForType(ContactContextType.offer),
    );
  }

  factory ContactContext.discovery({String? title}) {
    return ContactContext(
      type: ContactContextType.discovery,
      title: title?.trim(),
      sourceLabel: labelForType(ContactContextType.discovery),
    );
  }

  Map<String, dynamic> toMap() {
    return <String, dynamic>{
      'type': normalizedType,
      if (normalizedId != null) 'id': normalizedId,
      if (normalizedTitle != null) 'title': normalizedTitle,
      if (normalizedSourceLabel != null) 'sourceLabel': normalizedSourceLabel,
    };
  }

  String get normalizedType {
    switch (type.trim().toLowerCase()) {
      case ContactContextType.profile:
        return ContactContextType.profile;
      case ContactContextType.event:
        return ContactContextType.event;
      case ContactContextType.participants:
        return ContactContextType.participants;
      case ContactContextType.discovery:
        return ContactContextType.discovery;
      case ContactContextType.offer:
        return ContactContextType.offer;
      default:
        return ContactContextType.none;
    }
  }

  String? get normalizedId {
    final value = id?.trim();
    return value == null || value.isEmpty ? null : value;
  }

  String? get normalizedTitle {
    final value = title?.trim();
    return value == null || value.isEmpty ? null : value;
  }

  String? get normalizedSourceLabel {
    final value = sourceLabel?.trim();
    return value == null || value.isEmpty ? null : value;
  }

  String get displayLabel {
    return labelForType(normalizedType);
  }

  static String labelForType(String? type) {
    switch (type?.trim().toLowerCase()) {
      case ContactContextType.profile:
        return 'contactContextProfileLabel'.tr;
      case ContactContextType.event:
        return 'contactContextEventLabel'.tr;
      case ContactContextType.participants:
        return 'contactContextParticipantsLabel'.tr;
      case ContactContextType.discovery:
        return 'contactContextDiscoveryLabel'.tr;
      case ContactContextType.offer:
        return 'contactContextOfferLabel'.tr;
      default:
        return 'contactContextDefaultLabel'.tr;
    }
  }
}

class GuidedContactDraft {
  const GuidedContactDraft({
    required this.context,
    required this.reasonCode,
    required this.introMessage,
  });

  final ContactContext context;
  final String reasonCode;
  final String introMessage;
}

class ContactIntake {
  const ContactIntake({
    required this.id,
    required this.requesterUid,
    required this.targetUid,
    required this.requesterRole,
    required this.targetRole,
    required this.contextType,
    required this.contactReason,
    required this.introMessage,
    required this.status,
    required this.agencyFollowUpStatus,
    this.agencyFollowUpNote,
    this.agencyLastUpdatedByUid,
    this.agencyLastUpdatedAt,
    this.conversationId,
    this.contextId,
    this.contextTitle,
    this.requesterSnapshot,
    this.targetSnapshot,
    this.createdAt,
    this.updatedAt,
    this.latestParticipantFeedbackStatus,
    this.latestParticipantFeedbackNote,
    this.latestParticipantFeedbackByUid,
    this.latestParticipantFeedbackByRole,
    this.latestParticipantFeedbackAt,
    this.suggestedAgencyFollowUpStatus,
  });

  final String id;
  final String requesterUid;
  final String targetUid;
  final String requesterRole;
  final String targetRole;
  final String contextType;
  final String contactReason;
  final String introMessage;
  final String status;
  final String agencyFollowUpStatus;
  final String? agencyFollowUpNote;
  final String? agencyLastUpdatedByUid;
  final DateTime? agencyLastUpdatedAt;
  final String? conversationId;
  final String? contextId;
  final String? contextTitle;
  final Map<String, dynamic>? requesterSnapshot;
  final Map<String, dynamic>? targetSnapshot;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  // Written by the submitContactIntakeFeedback callable (participant-facing,
  // not admin) directly onto this document — see
  // functions/src/admin_contact_intake_actions.ts. Mirrored onto the linked
  // conversation too (see Conversation in message_converstion.dart), but a
  // caller reading contact_intakes/{id} directly needs it here as well.
  final String? latestParticipantFeedbackStatus;
  final String? latestParticipantFeedbackNote;
  final String? latestParticipantFeedbackByUid;
  final String? latestParticipantFeedbackByRole;
  final DateTime? latestParticipantFeedbackAt;
  final String? suggestedAgencyFollowUpStatus;

  Map<String, dynamic> toMap() {
    return <String, dynamic>{
      'id': id,
      'requesterUid': requesterUid,
      'targetUid': targetUid,
      'requesterRole': requesterRole,
      'targetRole': targetRole,
      'contextType': ContactContext(type: contextType).normalizedType,
      'contactReason': normalizeReasonCode(contactReason),
      'introMessage': introMessage.trim(),
      'status': normalizeStatus(status),
      'agencyFollowUpStatus': normalizeAgencyFollowUpStatus(
        agencyFollowUpStatus,
      ),
      if (agencyFollowUpNote?.trim().isNotEmpty == true)
        'agencyFollowUpNote': agencyFollowUpNote!.trim(),
      if (agencyLastUpdatedByUid?.trim().isNotEmpty == true)
        'agencyLastUpdatedByUid': agencyLastUpdatedByUid!.trim(),
      if (agencyLastUpdatedAt != null)
        'agencyLastUpdatedAt': Timestamp.fromDate(agencyLastUpdatedAt!),
      if (conversationId?.trim().isNotEmpty == true)
        'conversationId': conversationId!.trim(),
      if (contextId?.trim().isNotEmpty == true) 'contextId': contextId!.trim(),
      if (contextTitle?.trim().isNotEmpty == true)
        'contextTitle': contextTitle!.trim(),
      if (requesterSnapshot != null) 'requesterSnapshot': requesterSnapshot,
      if (targetSnapshot != null) 'targetSnapshot': targetSnapshot,
      if (createdAt != null) 'createdAt': Timestamp.fromDate(createdAt!),
      if (updatedAt != null) 'updatedAt': Timestamp.fromDate(updatedAt!),
      if (latestParticipantFeedbackStatus?.trim().isNotEmpty == true)
        'latestParticipantFeedbackStatus': latestParticipantFeedbackStatus!
            .trim(),
      if (latestParticipantFeedbackNote?.trim().isNotEmpty == true)
        'latestParticipantFeedbackNote': latestParticipantFeedbackNote!.trim(),
      if (latestParticipantFeedbackByUid?.trim().isNotEmpty == true)
        'latestParticipantFeedbackByUid': latestParticipantFeedbackByUid!
            .trim(),
      if (latestParticipantFeedbackByRole?.trim().isNotEmpty == true)
        'latestParticipantFeedbackByRole': latestParticipantFeedbackByRole!
            .trim(),
      if (latestParticipantFeedbackAt != null)
        'latestParticipantFeedbackAt': Timestamp.fromDate(
          latestParticipantFeedbackAt!,
        ),
      if (suggestedAgencyFollowUpStatus?.trim().isNotEmpty == true)
        'suggestedAgencyFollowUpStatus': suggestedAgencyFollowUpStatus!.trim(),
    };
  }

  factory ContactIntake.fromMap(
    Map<String, dynamic> map, {
    String? fallbackId,
  }) {
    final rawId = map['id']?.toString().trim() ?? '';
    final resolvedId = rawId.isNotEmpty ? rawId : (fallbackId ?? '');

    return ContactIntake(
      id: resolvedId,
      requesterUid: map['requesterUid']?.toString() ?? '',
      targetUid: map['targetUid']?.toString() ?? '',
      requesterRole: map['requesterRole']?.toString() ?? '',
      targetRole: map['targetRole']?.toString() ?? '',
      contextType: ContactContext(
        type: map['contextType']?.toString() ?? '',
      ).normalizedType,
      contactReason: normalizeReasonCode(map['contactReason']?.toString()),
      introMessage: map['introMessage']?.toString() ?? '',
      status: normalizeStatus(map['status']?.toString()),
      agencyFollowUpStatus: normalizeAgencyFollowUpStatus(
        map['agencyFollowUpStatus']?.toString(),
      ),
      agencyFollowUpNote: _normalizeNullableString(map['agencyFollowUpNote']),
      agencyLastUpdatedByUid: _normalizeNullableString(
        map['agencyLastUpdatedByUid'],
      ),
      agencyLastUpdatedAt: _parseNullableDate(map['agencyLastUpdatedAt']),
      conversationId: _normalizeNullableString(map['conversationId']),
      contextId: _normalizeNullableString(map['contextId']),
      contextTitle: _normalizeNullableString(map['contextTitle']),
      requesterSnapshot: _normalizeMap(map['requesterSnapshot']),
      targetSnapshot: _normalizeMap(map['targetSnapshot']),
      createdAt: _parseNullableDate(map['createdAt']),
      updatedAt: _parseNullableDate(map['updatedAt']),
      latestParticipantFeedbackStatus: _normalizeNullableString(
        map['latestParticipantFeedbackStatus'],
      ),
      latestParticipantFeedbackNote: _normalizeNullableString(
        map['latestParticipantFeedbackNote'],
      ),
      latestParticipantFeedbackByUid: _normalizeNullableString(
        map['latestParticipantFeedbackByUid'],
      ),
      latestParticipantFeedbackByRole: _normalizeNullableString(
        map['latestParticipantFeedbackByRole'],
      ),
      latestParticipantFeedbackAt: _parseNullableDate(
        map['latestParticipantFeedbackAt'],
      ),
      suggestedAgencyFollowUpStatus: _normalizeNullableString(
        map['suggestedAgencyFollowUpStatus'],
      ),
    );
  }

  static String normalizeReasonCode(String? value) {
    final normalized = value?.trim().toLowerCase();
    switch (normalized) {
      case ContactReasonCode.opportunity:
        return ContactReasonCode.opportunity;
      case ContactReasonCode.trial:
        return ContactReasonCode.trial;
      case ContactReasonCode.application:
        return ContactReasonCode.application;
      case ContactReasonCode.followUp:
        return ContactReasonCode.followUp;
      default:
        return ContactReasonCode.information;
    }
  }

  static String normalizeStatus(String? value) {
    final normalized = value?.trim().toLowerCase();
    return normalized == ContactIntakeStatus.newRequest
        ? ContactIntakeStatus.newRequest
        : ContactIntakeStatus.newRequest;
  }

  static String normalizeAgencyFollowUpStatus(String? value) {
    switch (value?.trim().toLowerCase()) {
      case AgencyFollowUpStatus.reviewing:
        return AgencyFollowUpStatus.reviewing;
      case AgencyFollowUpStatus.inProgress:
        return AgencyFollowUpStatus.inProgress;
      case AgencyFollowUpStatus.qualified:
        return AgencyFollowUpStatus.qualified;
      case AgencyFollowUpStatus.closed:
        return AgencyFollowUpStatus.closed;
      case AgencyFollowUpStatus.newLead:
      default:
        return AgencyFollowUpStatus.newLead;
    }
  }

  static String reasonLabel(String code) {
    switch (normalizeReasonCode(code)) {
      case ContactReasonCode.opportunity:
        return 'contactReasonOpportunityLabel'.tr;
      case ContactReasonCode.trial:
        return 'contactReasonTrialLabel'.tr;
      case ContactReasonCode.application:
        return 'contactReasonApplicationLabel'.tr;
      case ContactReasonCode.followUp:
        return 'contactReasonFollowUpLabel'.tr;
      default:
        return 'contactReasonInformationLabel'.tr;
    }
  }

  static String agencyFollowUpLabel(String code) {
    switch (normalizeAgencyFollowUpStatus(code)) {
      case AgencyFollowUpStatus.reviewing:
        return 'agencyFollowUpReviewingLabel'.tr;
      case AgencyFollowUpStatus.inProgress:
        return 'agencyFollowUpInProgressLabel'.tr;
      case AgencyFollowUpStatus.qualified:
        return 'agencyFollowUpQualifiedLabel'.tr;
      case AgencyFollowUpStatus.closed:
        return 'agencyFollowUpClosedLabel'.tr;
      case AgencyFollowUpStatus.newLead:
      default:
        return 'agencyFollowUpNewLeadLabel'.tr;
    }
  }

  static Map<String, dynamic>? _normalizeMap(dynamic value) {
    if (value is Map) {
      return Map<String, dynamic>.from(value);
    }
    return null;
  }

  static String? _normalizeNullableString(dynamic value) {
    final normalized = value?.toString().trim();
    return normalized == null || normalized.isEmpty ? null : normalized;
  }

  static DateTime? _parseNullableDate(dynamic value) {
    if (value == null) {
      return null;
    }

    if (value is Timestamp) {
      return value.toDate();
    }

    if (value is DateTime) {
      return value;
    }

    if (value is int) {
      return DateTime.fromMillisecondsSinceEpoch(value);
    }

    if (value is String) {
      return DateTime.tryParse(value);
    }

    return null;
  }
}

class GuidedConversationStartResult {
  const GuidedConversationStartResult({
    required this.conversationId,
    required this.conversationCreated,
    this.contactIntake,
    this.firstMessageId,
    this.firstMessageBody,
    this.conversationPartnerUid,
  });

  final String conversationId;
  final bool conversationCreated;
  final ContactIntake? contactIntake;
  final String? firstMessageId;
  final String? firstMessageBody;

  /// Qui est vraiment a l'autre bout de [conversationId], quand ce n'est
  /// pas le destinataire vise par la demande. `null` dans le cas ordinaire
  /// -- l'appelant retombe alors sur l'uid du destinataire vise. Non nul
  /// quand la demande a ete routee vers Adfoot Support : la conversation
  /// ouverte est celle avec le support, pas avec la cible reelle, et ni la
  /// notification du premier message ni une navigation vers l'ecran de
  /// discussion ne doivent se faire comme si elle l'etait.
  final String? conversationPartnerUid;

  bool get createdIntake => contactIntake != null;
}
