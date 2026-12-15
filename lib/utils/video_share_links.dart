import '../config/app_environment.dart';

/// The two shapes a shared video link can arrive in.
///
///  * `https://adfoot.org/v/<id>` -- what gets sent in a message, what a
///    crawler renders a preview for, and what the OS hands to the app when
///    the domain is verified (Android App Links / iOS Universal Links).
///  * `adfoot://v/<id>` -- the same destination addressed by scheme instead
///    of by domain. Only `videoSharePage` emits it, and only to escape an
///    in-app browser: see [AppEnvironmentConfig.appLinkScheme] for why the
///    https form cannot do that job on its own.
///
/// Both are parsed here so the app never has to care which one the OS
/// delivered.
class VideoShareLinks {
  VideoShareLinks._();

  static final RegExp _validVideoId = RegExp(r'^[A-Za-z0-9_-]{6,80}$');

  /// The host segment of an `adfoot://v/<id>` link.
  ///
  /// A scheme URI has no domain, so this is just a fixed first segment that
  /// mirrors the `/v/` path prefix of the https form.
  static const String appLinkVideoHost = 'v';

  static Uri? buildVideoUri(String videoId) {
    final normalizedId = normalizeVideoId(videoId);
    if (normalizedId == null) {
      return null;
    }

    final base = AppEnvironmentConfig.videoShareBaseUri;
    final baseSegments = base.pathSegments
        .where((segment) => segment.trim().isNotEmpty)
        .toList(growable: false);

    return base.replace(
      pathSegments: <String>[...baseSegments, 'v', normalizedId],
      queryParameters: null,
      fragment: null,
    );
  }

  static String? buildVideoUrl(String videoId) =>
      buildVideoUri(videoId)?.toString();

  /// The scheme form of [buildVideoUri], for tests and for any caller that
  /// needs to show what this build answers to.
  static Uri? buildAppVideoUri(String videoId) {
    final normalizedId = normalizeVideoId(videoId);
    if (normalizedId == null) {
      return null;
    }

    return Uri(
      scheme: AppEnvironmentConfig.appLinkScheme,
      host: appLinkVideoHost,
      pathSegments: <String>[normalizedId],
    );
  }

  static String? extractVideoId(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme == AppEnvironmentConfig.appLinkScheme) {
      return _extractFromAppLink(uri);
    }
    if (scheme != 'https') {
      return null;
    }

    final host = uri.host.toLowerCase();
    if (!AppEnvironmentConfig.videoShareAllowedHosts.contains(host)) {
      return null;
    }

    final segments = uri.pathSegments;
    if (segments.length < 2 || segments.first != 'v') {
      return null;
    }

    return normalizeVideoId(segments[1]);
  }

  /// `adfoot://v/<id>`.
  ///
  /// `Uri.parse` puts `v` in `host` and the id in the path, but a sender that
  /// writes `adfoot:/v/<id>` (one slash) leaves the host empty and both parts
  /// in the path. Accept either rather than fail on a punctuation detail of a
  /// link the app itself is the only consumer of.
  static String? _extractFromAppLink(Uri uri) {
    final segments = uri.pathSegments
        .where((segment) => segment.trim().isNotEmpty)
        .toList(growable: false);
    final host = uri.host.toLowerCase();

    if (host == appLinkVideoHost) {
      return segments.isEmpty ? null : normalizeVideoId(segments.first);
    }

    if (host.isEmpty &&
        segments.length >= 2 &&
        segments.first.toLowerCase() == appLinkVideoHost) {
      return normalizeVideoId(segments[1]);
    }

    return null;
  }

  static String? normalizeVideoId(String rawVideoId) {
    final normalized = rawVideoId.trim();
    if (normalized.isEmpty || !_validVideoId.hasMatch(normalized)) {
      return null;
    }
    return normalized;
  }
}
