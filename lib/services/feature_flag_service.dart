import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:adfoot/services/app_logger.dart';

class FeatureFlagConfig {
  final bool adaptiveEnabled;
  final int rolloutPercent;

  const FeatureFlagConfig({
    this.adaptiveEnabled = false,
    this.rolloutPercent = 0,
  });

  factory FeatureFlagConfig.fromData(Map<String, dynamic> data) {
    final rawPercent = data['rolloutPercent'];
    return FeatureFlagConfig(
      adaptiveEnabled: data['adaptiveEnabled'] == true,
      rolloutPercent: rawPercent is num
          ? rawPercent.round().clamp(0, 100).toInt()
          : 0,
    );
  }

  bool isAdaptiveEnabledForUser(String? uid) {
    if (!adaptiveEnabled) {
      return false;
    }
    return _isUserInRollout(uid, rolloutPercent);
  }

  bool _isUserInRollout(String? uid, int percent) {
    final safePercent = percent.clamp(0, 100);
    if (safePercent <= 0) {
      return false;
    }
    if (safePercent >= 100) {
      return true;
    }
    final bucket = (uid ?? 'anonymous').hashCode.abs() % 100;
    return bucket < safePercent;
  }
}

class FeatureFlagService {
  FeatureFlagService._internal() : _load = _readStreaming, _now = DateTime.now;
  @visibleForTesting
  FeatureFlagService.forTesting(this._load, this._now);
  static final FeatureFlagService _instance = FeatureFlagService._internal();
  factory FeatureFlagService() => _instance;

  // Résolu à l'usage, comme dans les autres services de la chaîne vidéo : ce
  // singleton est construit depuis `VideoController.onInit`, et un champ
  // initialisé lèverait avant même que la première question sur un drapeau
  // soit posée.
  final Future<Map<String, dynamic>> Function() _load;
  final DateTime Function() _now;
  Future<FeatureFlagConfig>? _pending;

  static Future<Map<String, dynamic>> _readStreaming() async {
    final doc = await FirebaseFirestore.instance
        .collection('config')
        .doc('streaming')
        .get();
    return doc.data() ?? {};
  }

  FeatureFlagConfig _cached = const FeatureFlagConfig();
  DateTime? _refreshAt;

  FeatureFlagConfig get cached => _cached;

  Future<FeatureFlagConfig> fetchConfig() {
    final refreshAt = _refreshAt;
    if (refreshAt != null && _now().isBefore(refreshAt)) {
      return Future.value(_cached);
    }
    return _pending ??= _refresh().whenComplete(() => _pending = null);
  }

  Future<FeatureFlagConfig> _refresh() async {
    try {
      final data = await _load().timeout(const Duration(seconds: 5));
      _cached = FeatureFlagConfig.fromData(data);
      _refreshAt = _now().add(const Duration(minutes: 5));
    } catch (error) {
      _refreshAt = _now().add(const Duration(seconds: 30));
      AppLogger.warning(
        'Streaming configuration unavailable (${error.runtimeType})',
        source: 'video/streaming_config',
      );
    }

    return _cached;
  }

  bool isEnabledForUser(String? uid) {
    return _cached.isAdaptiveEnabledForUser(uid);
  }

  bool isAdaptiveEnabledForUser(String? uid) {
    return _cached.isAdaptiveEnabledForUser(uid);
  }
}
