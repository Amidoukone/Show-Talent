import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Event release quality guardrails', () {
    test('event form awaits controller result before system feedback', () {
      final form = File(
        'lib/screens/event_form_screen.dart',
      ).readAsStringSync();
      // The literal wording moved into the ARB template (l10n.eventForm*).
      final arbFr = File('lib/l10n/app_fr.arb').readAsStringSync();

      expect(form, contains('Future<void> _handleSubmit() async'));
      expect(form, contains('await eventController.updateEvent'));
      expect(form, contains('await eventController.createEvent'));
      expect(form, contains('if (!response.success)'));
      expect(form, contains('AdFeedback.error('));
      expect(form, isNot(contains('AdFeedback.success(')));
      expect(form, contains('class EventFormResult'));
      expect(form, contains('PopScope<void>'));
      expect(form, contains('_handleBackNavigation()'));
      expect(form, contains('AdDialogs.confirm('));
      expect(form, contains('bool get _submitLocked'));
      expect(form, contains('bool get _hasUnsavedChanges'));
      expect(form, contains('id: _draftEventId'));
      // Le message rendu vient toujours du controleur ; il porte en plus la
      // suite du sort de l'affiche, qui peut echouer seule.
      expect(
        form,
        contains(
          r"_completeSubmit(l10n, '"
          r"$"
          r"{response.message}"
          r"$"
          r"flyerNote')",
        ),
      );
      expect(form, contains('_buildFormSection('));
      expect(
        form,
        contains('constraints: const BoxConstraints(maxWidth: 720)'),
      );
      expect(form, contains('width: double.infinity'));
      expect(form, contains('_setStartDate'));
      expect(form, contains('_setEndDate'));
      expect(form, contains('child: Text(l10n.eventStatusClosedLabel)'));
      expect(arbFr, contains('"eventStatusClosedLabel": "Fermé"'));
      expect(form, contains('child: Text(l10n.eventStatusArchivedLabel)'));
      expect(arbFr, contains('"eventStatusArchivedLabel": "Archivé"'));
      expect(form, contains('l10n.eventFormPublishAction'));
      expect(
        arbFr,
        contains('"eventFormPublishAction": "Publier l’événement"'),
      );
      expect(form, contains('maxLength: _maxTitleLength'));
      expect(form, contains('maxLength: _maxDescriptionLength'));
      // Date formatting follows the active locale rather than being pinned
      // to French, so the app stays coherent now that English is reachable
      // (see [[project_adfoot_i18n_ios_effort]]).
      expect(form, isNot(contains("locale: const Locale('fr', 'FR')")));
      expect(form, isNot(contains("DateFormat('dd MMM yyyy', 'fr_FR')")));
      expect(form, contains('Localizations.localeOf(context).toString()'));
      expect(form, isNot(contains('streamingController')));
      expect(form, isNot(contains('flyerController')));
      expect(form, isNot(contains('Lien streaming')));
      expect(form, isNot(contains('Lien visuel')));
      expect(form, contains('streamingUrl: null'));
      // La creation n'ecrit pas d'affiche : la regle de stockage lit le
      // document pour savoir qui televerse, donc le document doit exister
      // avant son image. L'affiche est attachee juste apres, par
      // `_applyFlyerChange`.
      expect(form, contains('flyerUrl: null'));
      expect(form, contains('_applyFlyerChange(l10n, _draftEventId)'));

      // L'edition, elle, doit reconduire l'affiche existante. Sans cette
      // ligne le formulaire envoyait null a chaque fois et `updateEvent`
      // supprimait le champ : editer un evenement effacait son affiche, sans
      // que rien ne le dise.
      expect(form, contains('flyerUrl: _visibleFlyerUrl'));
      expect(form, contains('_applyFlyerChange(l10n, widget.event!.id)'));
    });

    // Le vocabulaire footballistique remplace le champ « Tags / Categories ».
    // Ces gardes tiennent les deux moities : le texte libre ne revient pas, et
    // le poste reste obligatoire.
    test('le formulaire code le profil recherche au lieu de le taper', () {
      final form = File(
        'lib/screens/event_form_screen.dart',
      ).readAsStringSync();
      // The literal wording moved into the ARB template (l10n.eventForm*).
      final arbFr = File('lib/l10n/app_fr.arb').readAsStringSync();

      // Le poste est obligatoire, par un `FormField` et non par un test dans
      // `_handleSubmit` : il est valide par le meme `validate()` que le titre,
      // et l'erreur se pose sous les puces au lieu d'un message general.
      expect(form, contains('FormField<List<FootballPosition>>('));
      expect(form, contains('validator: (value) =>'));
      expect(form, contains('_validatePositions(l10n, value)'));
      expect(form, contains('state.didChange(_positionCodes)'));
      expect(form, contains('String? _validatePositions('));
      expect(form, contains('l10n.eventFormPositionsRequiredLabel'));
      expect(
        arbFr,
        contains('"eventFormPositionsRequiredLabel": "Postes concernés *"'),
      );

      // Ce que le formulaire envoie vient de son propre etat, pas de
      // l'evenement d'origine : sinon editer ne changerait jamais le
      // vocabulaire.
      expect(form, contains('positionCodes: _positionCodes'));
      expect(form, contains('ageCategories: _ageCategories'));
      expect(form, contains('clubLevel: _clubLevel'));

      // Le garde de sortie couvre le vocabulaire, sans quoi cocher un poste
      // puis revenir en arriere fermerait le formulaire sans un mot.
      expect(form, contains('_initialPositionCodes'));
      expect(form, contains('_initialAgeCategories'));
      expect(form, contains('_clubLevel != _initialClubLevel'));
      expect(form, contains('static bool _sameSelection<T>('));

      // Le champ de texte libre ne revient pas : deux facons d'ecrire « U19 »
      // dont une seule est cherchable, c'est la confusion que le vocabulaire
      // code existe pour clore.
      expect(form, isNot(contains('tagsController')));
      expect(form, isNot(contains('Tags / Catégories')));
    });

    test('la liste sert le poste au serveur et le reste sur la page', () {
      final screen = File(
        'lib/screens/event_list_screen.dart',
      ).readAsStringSync();

      expect(screen, contains('eventController.setPositionFilter('));
      expect(screen, contains('void _setPositionFilter(FootballPosition?'));

      // Les deux autres criteres se posent la ou vivent deja les filtres de
      // cet ecran : un index composite n'accepte qu'un champ tableau.
      expect(
        screen,
        contains('event.ageCategories.contains(_selectedCategory)'),
      );
      expect(screen, contains('event.clubLevel == _selectedLevel'));

      // Reinitialiser doit repartir jusqu'au serveur, sinon le fil reste
      // filtre par un poste que plus aucun menu n'affiche.
      expect(
        screen,
        contains(
          'eventController.setPositionFilter(const <FootballPosition>[])',
        ),
      );

      // Un fil vide sous filtre serveur reste un fil filtre : la barre doit
      // rester a l'ecran, sinon on ne peut plus revenir en arriere.
      expect(
        screen,
        contains('final hasServerFilter = _selectedPosition != null;'),
      );
      expect(screen, contains('if (allEvents.isEmpty && !hasServerFilter)'));
    });

    test(
      'event list reacts to action responses for register/unregister/delete',
      () {
        final screen = File(
          'lib/screens/event_list_screen.dart',
        ).readAsStringSync();
        // The literal wording moved into the ARB template (l10n.event*).
        final arbFr = File('lib/l10n/app_fr.arb').readAsStringSync();

        expect(screen, contains('await _runEventAction('));
        expect(screen, contains('eventController.registerToEvent('));
        expect(screen, contains('eventController.unregisterFromEvent('));
        expect(screen, contains('eventController.deleteEvent('));
        expect(screen, contains('Event.normalizeStatus'));
        expect(screen, contains('void _showResponse('));
        expect(screen, contains('required String successTitle'));
        expect(screen, contains('if (response.success)'));
        expect(
          screen,
          contains("import 'package:adfoot/widgets/ad_system_notice.dart';"),
        );
        expect(screen, contains('AdSystemNotice('));
        expect(screen, contains('_pendingEventActions'));
        expect(screen, contains('_isEventActionPending('));
        expect(screen, contains('_isOpenForRegistration(Event event)'));
        expect(screen, isNot(contains('_buildEventsOverview(')));
        expect(screen, contains('_onlyMine'));
        expect(screen, contains('eventController.hasMoreEvents'));
        expect(screen, contains('eventController.isLoadingMore'));
        expect(screen, contains('_buildLoadMoreFooter()'));
        expect(screen, contains('eventController.loadMoreEvents()'));
        expect(screen, contains('event.organisateur.nom.toLowerCase()'));
        expect(screen, contains('l10n.eventCreateAction'));
        expect(arbFr, contains('"eventCreateAction": "Créer un événement"'));
        expect(screen, contains('hintText: l10n.eventSearchHint'));
        expect(
          arbFr,
          contains('"eventSearchHint": "Rechercher un événement..."'),
        );
        expect(
          screen,
          contains('constraints: const BoxConstraints(maxWidth: 760)'),
        );
        expect(screen, contains('MaterialTapTargetSize.shrinkWrap'));
        expect(screen, contains('VisualDensity.compact'));
        expect(screen, contains('labelPadding: const EdgeInsets.symmetric'));
        expect(screen, isNot(contains('class _EventMetric')));
        expect(screen, contains('return Wrap('));
        expect(screen, contains('filteredOut: true'));
        expect(screen, contains('_resetFilters()'));
        expect(screen, contains('_openEditEventForm(event)'));
        expect(screen, contains('final isFull = _isFull(event);'));
        expect(screen, contains('l10n.eventRegisterButton'));
        expect(arbFr, contains('"eventRegisterButton": "S’inscrire"'));
        expect(screen, isNot(contains('AdFeedback.success(')));
        expect(screen, isNot(contains("const Text('Details')")));
        expect(
          screen,
          contains('..sort((a, b) => b.createdAt.compareTo(a.createdAt))'),
        );
        expect(screen, contains('streamingUrl: null'));
        // Le menu de statut reconduit une affiche existante. Il reconstruit un
        // Event complet pour `updateEvent`, qui supprime le champ quand il
        // vaut null : un `flyerUrl: null` ici effacerait l'affiche a chaque
        // changement de statut, comme le formulaire le faisait avant 61e2e54.
        expect(screen, contains('flyerUrl: event.flyerUrl'));
        expect(screen, contains('viewedBy: event.viewedBy'));
        expect(screen, isNot(contains('flyerUrl: null')));
      },
    );

    test(
      'event controller and repository keep explicit failures and transactions',
      () {
        final controller = File(
          'lib/controller/event_controller.dart',
        ).readAsStringSync();
        final repository = File(
          'lib/services/events/event_repository.dart',
        ).readAsStringSync();

        expect(controller, contains('Future<ActionResponse> createEvent'));
        expect(controller, contains('Future<ActionResponse> updateEvent'));
        expect(controller, contains('Future<ActionResponse> deleteEvent'));
        expect(controller, contains('Future<ActionResponse> registerToEvent'));
        expect(
          controller,
          contains('Future<ActionResponse> unregisterFromEvent'),
        );
        expect(controller, contains('_assertPublisherAuthorized'));
        expect(controller, contains('sendEventFanout'));
        expect(controller, contains('_setLocalEventParticipantState'));
        expect(controller, contains('_restoreLocalEventParticipants'));
        expect(controller, contains('_findLocalEvent'));
        expect(controller, contains('previousParticipants'));
        expect(controller, contains("e.code == 'already_registered'"));
        expect(controller, contains("e.code == 'not_registered'"));

        expect(repository, contains('class EventRepositoryException'));
        expect(repository, contains('class EventFeedCursor'));
        expect(repository, contains('class EventQueryFilter'));
        expect(repository, contains('Stream<EventLiveBatch> watchEvents'));
        expect(repository, contains('Future<EventFeedPage> fetchEventsPage'));
        expect(repository, contains(".orderBy('createdAt', descending: true)"));
        expect(repository, contains('.limit(limit)'));
        expect(repository, contains('startAfterDocument'));
        expect(repository, contains("'statut'"));
        expect(repository, contains("'dateFin'"));
        expect(repository, contains('OpportunityParticipation.update('));
        expect(File('lib/services/opportunity_participation.dart').readAsStringSync(),
            contains('runTransaction<bool>'));
        expect(repository, contains('capacity_reached'));
        expect(repository, contains('already_registered'));
        expect(repository, contains('not_registered'));
        expect(repository, contains('event_closed'));
        expect(
          repository,
          contains("payload['streamingUrl'] = FieldValue.delete()"),
        );
        expect(
          repository,
          contains("payload['flyerUrl'] = FieldValue.delete()"),
        );
        expect(repository, contains("payload['tags'] = FieldValue.delete()"));
        expect(
          repository,
          contains("payload['capaciteMax'] = FieldValue.delete()"),
        );
        // Le pendant de `_serverOwnedOfferFields`. Meme raison d'etre epingle :
        // le comportement est teste ailleurs, la liste est gardee ici pour
        // qu'elle ne reparte pas dans la charge utile par recopie de `toMap`.
        expect(repository, contains('_serverOwnedEventFields'));
        expect(repository, contains("'participants',"));
        expect(repository, contains("'views',"));
        expect(repository, contains("'viewedBy',"));
        expect(controller, contains('StreamSubscription<EventLiveBatch>'));
        expect(controller, contains('Future<void> loadMoreEvents()'));
        expect(controller, contains('_lastCursor'));
        expect(controller, contains('_eventPageSize'));
        expect(controller, contains('_replaceLocalEvent(event)'));
        // Le pendant du remplacement local des offres : `participants`
        // etant `final`, la fusion passe par une reconstruction.
        expect(controller, contains('participants: previous.participants'));
        expect(controller, contains('views: previous.views'));
        expect(controller, contains('viewedBy: previous.viewedBy'));
        expect(controller, contains('_removeLocalEvent(eventId)'));
        expect(controller, contains('fetchEventsPage('));
      },
    );

    test('event indexes support ordered and filtered production queries', () {
      final indexes = File('firestore.indexes.json').readAsStringSync();

      expect(indexes, contains('"collectionGroup": "events"'));
      expect(indexes, contains('"fieldPath": "statut"'));
      expect(indexes, contains('"fieldPath": "dateFin"'));
      expect(indexes, contains('"fieldPath": "createdAt"'));
      expect(indexes, contains('"order": "DESCENDING"'));
    });

    // Le miroir exact de la garde des offres, et pour la meme raison : une
    // forme de requete sans index ne leve pas. Firestore repond
    // `failed-precondition`, le depot l'attrape comme n'importe quel echec, et
    // l'onglet parait simplement vide -- sans que le joueur qui filtre par
    // poste puisse distinguer « aucune detection » de « index absent ».
    test('l index qui sert le filtre par poste des evenements est declare', () {
      final raw = File('firestore.indexes.json').readAsStringSync();
      final parsed = jsonDecode(raw) as Map<String, dynamic>;
      final indexes = (parsed['indexes'] as List).cast<Map<String, dynamic>>();

      final matching = indexes.where((index) {
        if (index['collectionGroup'] != 'events') return false;
        final fields = (index['fields'] as List).cast<Map<String, dynamic>>();
        if (fields.length != 2) return false;
        return fields.first['fieldPath'] == 'positionCodes' &&
            fields.first['arrayConfig'] == 'CONTAINS' &&
            fields.last['fieldPath'] == 'createdAt' &&
            fields.last['order'] == 'DESCENDING';
      });

      expect(
        matching,
        hasLength(1),
        reason: 'sans lui, filtrer par poste rend un onglet vide sans erreur',
      );
    });

    test('le depot des evenements ne filtre au serveur qu un champ tableau', () {
      final repository = File(
        'lib/services/events/event_repository.dart',
      ).readAsStringSync();

      expect(
        repository,
        contains('arrayContainsAny: filter.positionCodesForQuery'),
      );
      // `ageCategories` est un second champ tableau : Firestore n'en accepte
      // qu'un par index composite, et le mettre ici ferait echouer la requete.
      expect(
        repository,
        isNot(contains("arrayContainsAny: filter.categories")),
      );
      expect(repository, isNot(contains("'ageCategories',")));
    });

    test(
      'event details stay in-app and tolerate transient missing session',
      () {
        final details = File(
          'lib/screens/event_detail_screen.dart',
        ).readAsStringSync();
        // The literal wording moved into the ARB template (l10n.event*).
        final arbFr = File('lib/l10n/app_fr.arb').readAsStringSync();

        expect(details, contains('final AppUser? currentUser'));
        expect(details, contains('currentUser != null &&'));
        expect(
          details,
          contains('await Get.find<EventController>().fetchEvents();'),
        );
        expect(details, contains('Get.back(result: updated);'));
        expect(details, contains('current.uid == other.uid'));
        expect(details, contains('l10n.eventNoParticipantsMessage'));
        expect(
          arbFr,
          contains(
            '"eventNoParticipantsMessage": "Aucun participant pour le moment."',
          ),
        );
        expect(details, isNot(contains('Get.find<UserController>().user!')));
        expect(details, isNot(contains('Get.offAllNamed(AppRoutes.main')));
      },
    );

    // 61e2e54 a livre l'affiche et le compteur de vues, et ne les a cables que
    // sur la carte de la liste. La fiche est pourtant l'ecran ou l'on decide de
    // participer, et celui que l'organisateur ouvre pour suivre son audience :
    // les deux y manquaient sans que rien ne le signale.
    test('the event sheet shows the flyer and the view count', () {
      final details = File(
        'lib/screens/event_detail_screen.dart',
      ).readAsStringSync();

      expect(details, contains("(currentEvent.flyerUrl ?? '').trim()"));
      expect(details, contains('Widget _buildFlyer(String url)'));
      expect(details, contains('aspectRatio: 16 / 9'));

      // `Image.network` est admis la ou `NetworkImage` ne l'est pas, mais
      // seulement parce qu'il porte un `errorBuilder` : sans lui, une affiche
      // supprimee remonte en FlutterError et serait comptée comme un incident.
      expect(details, contains('errorBuilder:'));

      expect(details, contains('label: l10n.offreViewsLabel'));
      expect(details, contains(r"value: '${currentEvent.views ?? 0}'"));
    });
  });
}
