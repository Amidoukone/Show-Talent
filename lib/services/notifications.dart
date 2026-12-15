// lib/services/notifications.dart
import 'dart:async';
import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'notification_route.dart';
import 'users/user_repository.dart';
import 'web_messaging_helper.dart';
import 'package:adfoot/services/app_logger.dart';

class NotificationService {
  NotificationService._();

  static final FlutterLocalNotificationsPlugin _local =
      FlutterLocalNotificationsPlugin();

  static const AndroidNotificationChannel _channel = AndroidNotificationChannel(
    'high_importance_channel',
    'High Importance Notifications',
    description: 'Canal pour les notifications importantes',
    importance: Importance.max,
  );

  static StreamSubscription<String>? _tokenRefreshSub;
  static StreamSubscription<RemoteMessage>? _openedAppSub;

  static final StreamController<NotificationRoute> _routeTaps =
      StreamController<NotificationRoute>.broadcast();

  static NotificationRoute? _pendingRoute;

  /// Taps that happened while the app was already running.
  ///
  /// Broadcast so the UI can subscribe without the service ever reaching into
  /// navigation itself — keeping screen imports out of `lib/services`.
  static Stream<NotificationRoute> get routeTaps => _routeTaps.stream;

  /// Init notifs locales (à appeler au démarrage)
  static Future<void> initLocal() async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      await FirebaseMessaging.instance
          .setForegroundNotificationPresentationOptions(
            alert: true,
            badge: true,
            sound: true,
          );
    }
    const androidSettings = AndroidInitializationSettings(
      '@mipmap/ic_launcher',
    );
    // iOS/macOS étaient absents de cette initialisation, donc le plugin
    // n'était jamais initialisé sur ces plateformes : un appui sur une
    // notification affichée localement n'atteignait pas
    // `_handleLocalNotificationResponse`, et la route encodée dans le payload
    // était perdue.
    //
    // Les trois permissions sont à `false` : elles sont demandées une seule
    // fois, par `askPermissionAndUpdateToken` via FirebaseMessaging, après une
    // action de l'utilisateur. Les redemander ici déclencherait une seconde
    // invite système au démarrage — ou, pire, consommerait l'unique invite
    // qu'iOS accorde, avant que l'utilisateur sache de quoi il s'agit.
    const darwinSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    const initSettings = InitializationSettings(
      android: androidSettings,
      iOS: darwinSettings,
      macOS: darwinSettings,
    );
    await _local.initialize(
      settings: initSettings,
      onDidReceiveNotificationResponse: _handleLocalNotificationResponse,
    );

    await _local
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(_channel);
  }

  /// Écoute les messages en premier plan (affiche une notif locale)
  static void listenForeground() {
    FirebaseMessaging.onMessage.listen((msg) {
      final notif = msg.notification;
      final android = notif?.android;
      if (notif != null && android != null) {
        _local.show(
          id: notif.hashCode,
          title: notif.title,
          body: notif.body,
          notificationDetails: NotificationDetails(
            android: AndroidNotificationDetails(
              _channel.id,
              _channel.name,
              channelDescription: _channel.description,
              icon: '@mipmap/ic_launcher',
            ),
          ),
          // Without this the locally re-rendered notification is a dead end:
          // FCM's own `data` never reaches the tap handler, so a notification
          // that arrives while the app is open — the common case for a
          // moderation decision the author is waiting on — could not be
          // routed anywhere.
          payload: _encodePayload(msg.data),
        );
      }
    });
  }

  /// Routes taps on notifications delivered by the system (app backgrounded or
  /// killed), and replays the one that launched the app.
  ///
  /// Called during bootstrap, i.e. before `runApp`, so a cold-start tap cannot
  /// navigate yet. It is parked in [_pendingRoute] and handed to the UI by
  /// [takePendingRoute] once a screen exists to navigate from.
  static Future<void> listenNotificationTaps() async {
    await _openedAppSub?.cancel();
    _openedAppSub = FirebaseMessaging.onMessageOpenedApp.listen(
      (msg) => _dispatch(resolveNotificationRoute(msg.data)),
      // Une notification touchee qui n'ouvre rien est le pire des deux mondes :
      // l'utilisateur a agi, l'application a paru l'ignorer, et il n'a rien
      // d'autre a raconter que « ca n'a rien fait ».
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.warning(
          'NotificationService onMessageOpenedApp error: $error',
          source: 'NotificationService.listenNotificationTaps',
          error: error,
          stackTrace: stackTrace,
        );
      },
    );

    try {
      final initial = await FirebaseMessaging.instance.getInitialMessage();
      if (initial != null) {
        _dispatch(resolveNotificationRoute(initial.data));
      }
    } catch (error, stackTrace) {
      AppLogger.warning(
        'NotificationService getInitialMessage error: $error',
        source: 'NotificationService.listenNotificationTaps',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Keeps the token stored server-side in step with the one FCM is actually
  /// using.
  ///
  /// FCM rotates registration tokens on its own — after a restore onto a new
  /// phone, a "clear data", a reinstall, or long inactivity. Persisting only
  /// at sign-in (AuthController._updateFcmToken) leaves the backend holding a
  /// token that is already dead, and every later notification is dropped by
  /// FCM without a single visible error: the author of an approved video
  /// simply never hears about it. This is the only signal we get that the
  /// token changed.
  static Future<void> listenTokenRefresh() async {
    await _tokenRefreshSub?.cancel();
    _tokenRefreshSub = FirebaseMessaging.instance.onTokenRefresh.listen(
      (token) async {
        final user = FirebaseAuth.instance.currentUser;
        if (user == null) {
          // Signed out: nowhere to attach the token. The next sign-in
          // re-reads and persists whatever the current token is.
          return;
        }
        try {
          await UserRepository().saveFcmToken(user.uid, token);
        } catch (error, stackTrace) {
          // Le commentaire ci-dessus dit pourquoi ce listener existe : c'est
          // le seul signal que le jeton a change. S'il echoue ici, le backend
          // garde un jeton mort et l'utilisateur cesse de recevoir la moindre
          // notification -- sans erreur nulle part, et sans rien a signaler
          // sinon un silence.
          AppLogger.warning(
            'NotificationService token refresh save: $error',
            source: 'NotificationService.listenTokenRefresh',
            error: error,
            stackTrace: stackTrace,
          );
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.warning(
          'NotificationService onTokenRefresh error: $error',
          source: 'NotificationService.listenTokenRefresh',
          error: error,
          stackTrace: stackTrace,
        );
      },
    );
  }

  /// Consumes the route captured before any screen was mounted, if any.
  ///
  /// Single-shot on purpose: a cold-start tap must open its destination once,
  /// not again on every rebuild or every return to the shell.
  static NotificationRoute? takePendingRoute() {
    final route = _pendingRoute;
    _pendingRoute = null;
    return route;
  }

  /// Demande la permission (mobile & web) — à appeler après action utilisateur.
  /// Si accordée, récupère le token FCM et le confie au backend.
  ///
  /// Retourne `true` uniquement quand un token a effectivement été transmis,
  /// pour que l'appelant n'ait pas à le redemander derrière.
  static Future<bool> askPermissionAndUpdateToken({User? currentUser}) async {
    // 1) Demande de permission (mobile/web)
    final settings = await FirebaseMessaging.instance.requestPermission(
      alert: true,
      badge: true,
      sound: true,
    );

    // Un refus n'est pas une panne, et il ne doit pas être signalé comme
    // telle. Sans autorisation, iOS n'enregistre jamais l'appareil auprès
    // d'APNs, donc aucun jeton n'existera : chasser quand même le jeton
    // dépensait 12 s d'attente APNs puis quatre essais espacés, pour finir
    // sur « aucun token FCM obtenu » — un message qui pointe vers le réseau
    // ou le backend alors que la cause est un choix de l'utilisateur, qu'iOS
    // ne redemandera plus et qui ne se reprend que dans Réglages.
    //
    // Les deux états sont distingués parce qu'ils ne se réparent pas au même
    // endroit : `denied` se règle dans les réglages du système, un jeton
    // manquant malgré une autorisation accordée est un défaut de l'application.
    //
    // `error` et non `warning` : les warnings sont echantillonnes en
    // production (AppLogger.warningSamplePercent, un reglage qui redescend
    // apres le lancement), et une capacite perdue sur un appareil n'est pas
    // du bruit dont on prend un echantillon.
    // C'est le choix deja fait par UserRepository._retryFcmTokenSave pour
    // exactement la meme raison. Sans cela, l'etat le plus probable de cette
    // panne -- l'utilisateur a refuse une fois, iOS ne redemande jamais -- est
    // invisible cinq fois sur six, et le diagnostic se fait par elimination.
    final status = settings.authorizationStatus;
    if (status == AuthorizationStatus.denied) {
      AppLogger.error(
        'notifications refused on this device; no token will ever be issued '
        'until they are re-enabled in the system settings',
        source: 'notifications/permission_denied',
      );
      return false;
    }

    // 2) Récupère un token robuste (VAPID sur Web)
    final token = await WebMessagingHelper.getTokenWithRetry(retries: 3);

    if (token == null) {
      // Trois tentatives ont echoue : ce compte n'aura aucune notification
      // jusqu'a la prochaine demande, et l'ecran vient pourtant d'annoncer le
      // contraire a l'utilisateur.
      AppLogger.error(
        'notification permission is $status but no FCM token could be '
        'obtained; this device will receive nothing until the token rotates',
        source: 'notifications/token_missing',
      );
      return false;
    }

    // 3) Persiste en base si on a un user
    final user = currentUser ?? FirebaseAuth.instance.currentUser;
    if (user == null) {
      return false;
    }

    return UserRepository().saveFcmToken(user.uid, token);
  }

  /// Clears server-side and/or local FCM registration on sign-out or deletion.
  ///
  /// Best-effort: never throws so sign-out cannot be blocked by network or
  /// platform messaging errors.
  static Future<void> clearCurrentUserToken({bool clearServer = true}) async {
    _pendingRoute = null;
    String? token;
    try {
      token = await FirebaseMessaging.instance
          .getToken()
          .timeout(const Duration(seconds: 3));
    } catch (error) {
      AppLogger.warning(
        'Token lookup failed during sign-out (${error.runtimeType})',
        source: 'notifications/token_lookup',
      );
    }

    // Telling the server which token to detach and deleting the local token
    // are independent of each other -- only the lookup above feeds both.
    await Future.wait<void>([
      if (clearServer)
        UserRepository().clearFcmToken(token: token).catchError((Object error) {
          AppLogger.error(
            'Device detachment unavailable (${error.runtimeType})',
            source: 'notifications/token_detach',
          );
        }),
      if (!kIsWeb)
        FirebaseMessaging.instance
            .deleteToken()
            .timeout(const Duration(seconds: 3))
            .catchError((Object error) {
              AppLogger.error(
                'Local token deletion failed (${error.runtimeType})',
                source: 'notifications/token_delete',
              );
            }),
    ]);
  }

  static String? _encodePayload(Map<String, dynamic> data) {
    if (data.isEmpty) return null;
    try {
      return jsonEncode(
        data.map((key, value) => MapEntry(key, value?.toString())),
      );
    } catch (error) {
      AppLogger.debug('NotificationService payload encode error: $error');
      return null;
    }
  }

  static void _handleLocalNotificationResponse(NotificationResponse response) {
    final payload = response.payload;
    if (payload == null || payload.isEmpty) return;

    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map) {
        _dispatch(
          resolveNotificationRoute(
            decoded.map((key, value) => MapEntry(key.toString(), value)),
          ),
        );
      }
    } catch (error) {
      AppLogger.debug('NotificationService payload decode error: $error');
    }
  }

  static void _dispatch(NotificationRoute route) {
    if (!route.isActionable) return;

    if (_routeTaps.hasListener) {
      _routeTaps.add(route);
      return;
    }

    // No screen is listening yet (cold start, or the shell is being rebuilt).
    // Hold the route rather than dropping it.
    _pendingRoute = route;
  }
}
