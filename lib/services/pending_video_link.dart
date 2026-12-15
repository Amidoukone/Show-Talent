/// The video a tapped share link asked for, held across a sign-in.
///
/// A shared link is almost always opened by someone who is *not* the sender:
/// a recruiter, a coach, a parent. On their phone the app is as likely to be
/// signed out as signed in, so the request has to survive whatever the
/// session gate decides to show first.
///
/// One leg of that was already handled: `LoginScreen` captures `videoId` from
/// its own route arguments and hands it back through
/// `_postLoginRouteArguments` when the user signs in on that screen. What it
/// cannot cover is everything that happens *around* that screen, because the
/// arguments live on a `State` that any navigation disposes:
///
///  * the recipient taps "Créer un compte" and registers instead of signing
///    in -- the sign-up route never carried the arguments;
///  * the session resolves to email verification first, and the navigation to
///    `main` afterwards comes from `idTokenChanges` with no arguments at all;
///  * anything replaces the login route before the user gets to it -- the
///    splash re-resolving a session, an access check firing -- and the
///    captured arguments go with the disposed `State`.
///
/// In each of those the app simply opened on the generic feed, showing some
/// other player's video, with nothing to say a link had been dropped.
///
/// Holding the request here instead of only in the route arguments lets it
/// outlive every navigation in between and be replayed the moment a real
/// session lands on `main`. It composes with the login screen's own path
/// rather than replacing it: whichever arrives first is consumed, and the
/// other finds nothing left to replay.
///
/// Static on purpose: the sequence spans several screens and two controllers,
/// and the whole point is that nothing in that chain needs to carry it.
class PendingVideoLink {
  const PendingVideoLink._();

  /// How long a pending request stays worth replaying.
  ///
  /// The app can sit in the background for days with the handler still
  /// armed. Opening a video someone tapped last Tuesday, in the middle of an
  /// unrelated session, would read as the app doing something random. Signing
  /// in after tapping a link is a matter of a minute or two.
  static const Duration _ttl = Duration(minutes: 15);

  static String? _videoId;
  static DateTime? _armedAt;

  static void arm(String videoId) {
    final normalized = videoId.trim();
    if (normalized.isEmpty) return;
    _videoId = normalized;
    _armedAt = DateTime.now();
  }

  static void clear() {
    _videoId = null;
    _armedAt = null;
  }

  static bool get isArmed => _peek() != null;

  /// The route arguments for the pending video, consuming the request.
  ///
  /// Returns null when nothing is pending or when the request has expired, so
  /// a caller can merge the result unconditionally.
  static Map<String, dynamic>? consumeRouteArguments() {
    final videoId = _peek();
    if (videoId == null) {
      clear();
      return null;
    }

    clear();
    return buildRouteArguments(videoId);
  }

  /// The arguments `HomeScreen` reads for a focused video.
  ///
  /// Shared with `EmailLinkHandler` so the direct path and the replayed one
  /// cannot drift apart.
  static Map<String, dynamic> buildRouteArguments(String videoId) {
    return <String, dynamic>{
      'tab': 0,
      'refresh': true,
      'videoId': videoId,
      'autoplay': true,
      'source': 'video_share_link',
    };
  }

  static String? _peek() {
    final videoId = _videoId;
    final armedAt = _armedAt;
    if (videoId == null || armedAt == null) return null;
    if (DateTime.now().difference(armedAt) > _ttl) return null;
    return videoId;
  }
}
