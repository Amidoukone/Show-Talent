import 'package:adfoot/models/video.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parses playback contract and ignores non-MP4 sources', () {
    final video = Video.fromMap({
      'id': 'video-1',
      'videoUrl': 'https://cdn.example.com/video.mp4',
      'thumbnail': 'https://cdn.example.com/thumb.jpg',
      'playback': {
        'version': 1,
        'mode': 'mp4_only',
        'sourceAsset': {
          'url': 'https://cdn.example.com/video.mp4',
          'path': 'videos/video-1.mp4',
          'type': 'mp4',
          'quality': '480p',
          'height': 480,
        },
        'fallback': {
          'url': 'https://cdn.example.com/video.mp4',
          'path': 'videos/video-1.mp4',
          'type': 'mp4',
          'quality': '480p',
          'height': 480,
        },
      },
      'sources': [
        {
          'url': 'https://cdn.example.com/video.webm',
          'type': 'webm',
          'quality': '720p',
          'height': 720,
        },
      ],
    });

    expect(video.videoUrl, 'https://cdn.example.com/video.mp4');
    expect(video.playback?.mode, 'mp4_only');
    expect(video.playback?.sourceAsset?.path, 'videos/video-1.mp4');
    expect(video.sources.map((source) => source.url), [
      'https://cdn.example.com/video.mp4',
    ]);
  });

  test(
    'parses versioned MP4 ladder contracts without losing fallback root',
    () {
      final video = Video.fromMap({
        'id': 'video-3',
        'videoUrl': 'https://cdn.example.com/video-3.mp4',
        'playback': {
          'version': 2,
          'mode': 'multi_rendition_mp4',
          'sources': [
            {
              'url': 'https://cdn.example.com/mp4/video-3/360p.mp4',
              'path': 'mp4/video-3/360p.mp4',
              'type': 'mp4',
              'quality': '360p',
              'height': 360,
              'bitrate': 450000,
            },
            {
              'url': 'https://cdn.example.com/mp4/video-3/480p.mp4',
              'path': 'mp4/video-3/480p.mp4',
              'type': 'mp4',
              'quality': '480p',
              'height': 480,
              'bitrate': 900000,
            },
            {
              'url': 'https://cdn.example.com/mp4/video-3/720p.mp4',
              'path': 'mp4/video-3/720p.mp4',
              'type': 'mp4',
              'quality': '720p',
              'height': 720,
              'bitrate': 1800000,
            },
          ],
          'fallback': {
            'url': 'https://cdn.example.com/video-3.mp4',
            'path': 'videos/video-3.mp4',
            'type': 'mp4',
            'quality': '480p',
            'height': 480,
            'bitrate': 900000,
          },
        },
      });

      expect(video.videoUrl, 'https://cdn.example.com/video-3.mp4');
      expect(video.playback?.version, 2);
      expect(video.playback?.mode, 'multi_rendition_mp4');
      expect(video.playback?.mp4Sources.map((source) => source.path), [
        'mp4/video-3/360p.mp4',
        'mp4/video-3/480p.mp4',
        'mp4/video-3/720p.mp4',
        'videos/video-3.mp4',
      ]);
      expect(video.sources.map((source) => source.url), [
        'https://cdn.example.com/mp4/video-3/360p.mp4',
        'https://cdn.example.com/mp4/video-3/480p.mp4',
        'https://cdn.example.com/mp4/video-3/720p.mp4',
        'https://cdn.example.com/video-3.mp4',
      ]);
      expect(video.hasMultipleMp4Sources, isTrue);
      expect(
        video.playback?.effectiveModeForSourceType('mp4'),
        'multi_rendition_mp4',
      );
    },
  );

  test('prefers playback fallback over a stale top-level videoUrl', () {
    final video = Video.fromMap({
      'id': 'video-4',
      'videoUrl': 'https://cdn.example.com/videos/video-4.mp4',
      'playback': {
        'version': 2,
        'mode': 'multi_rendition_mp4',
        'sources': [
          {
            'url': 'https://cdn.example.com/mp4/video-4/360p.mp4',
            'path': 'mp4/video-4/360p.mp4',
            'type': 'mp4',
            'quality': '360p',
            'height': 360,
          },
          {
            'url': 'https://cdn.example.com/mp4/video-4/480p.mp4',
            'path': 'mp4/video-4/480p.mp4',
            'type': 'mp4',
            'quality': '480p',
            'height': 480,
          },
        ],
        'fallback': {
          'url': 'https://cdn.example.com/mp4/video-4/480p.mp4',
          'path': 'mp4/video-4/480p.mp4',
          'type': 'mp4',
          'quality': '480p',
          'height': 480,
        },
      },
    });

    expect(video.videoUrl, 'https://cdn.example.com/mp4/video-4/480p.mp4');
    expect(video.effectiveUrl, 'https://cdn.example.com/mp4/video-4/480p.mp4');
  });

  test('parses legacy playable URL and thumbnail aliases', () {
    final video = Video.fromMap({
      'id': 'video-legacy',
      'downloadUrl': 'https://cdn.example.com/videos/legacy.mp4',
      'thumbnail_url': 'https://cdn.example.com/thumbs/legacy.jpg',
    });

    expect(video.videoUrl, 'https://cdn.example.com/videos/legacy.mp4');
    expect(video.effectiveUrl, 'https://cdn.example.com/videos/legacy.mp4');
    expect(video.thumbnailUrl, 'https://cdn.example.com/thumbs/legacy.jpg');
  });

  test('does not infer primary playback URL from non-MP4 fields', () {
    final video = Video.fromMap({
      'id': 'video-4b',
      'videoUrl': 'https://cdn.example.com/videos/video-4b.webm',
      'playback': {
        'version': 2,
        'mode': 'mp4_only',
        'sourceAsset': {
          'url': 'https://cdn.example.com/videos/video-4b.webm',
          'path': 'videos/video-4b.webm',
          'type': 'webm',
        },
        'fallback': {
          'url': 'https://cdn.example.com/videos/video-4b.webm',
          'path': 'videos/video-4b.webm',
          'type': 'webm',
        },
        'sources': [
          {
            'url': 'https://cdn.example.com/mp4/video-4b/480p.mp4',
            'path': 'mp4/video-4b/480p.mp4',
            'type': 'mp4',
            'quality': '480p',
            'height': 480,
          },
        ],
      },
    });

    expect(video.videoUrl, 'https://cdn.example.com/mp4/video-4b/480p.mp4');
    expect(video.sources.map((source) => source.url), [
      'https://cdn.example.com/mp4/video-4b/480p.mp4',
    ]);
  });

  test('parses canonical single-rendition MP4 contracts', () {
    final video = Video.fromMap({
      'id': 'video-5',
      'videoUrl': 'https://cdn.example.com/videos/video-5.mp4',
      'playback': {
        'version': 2,
        'mode': 'mp4_only',
        'sources': [
          {
            'url': 'https://cdn.example.com/videos/video-5.mp4',
            'path': 'videos/video-5.mp4',
            'type': 'mp4',
            'quality': '480p',
            'height': 480,
            'bitrate': 900000,
          },
        ],
        'sourceAsset': {
          'url': 'https://cdn.example.com/videos/video-5.mp4',
          'path': 'videos/video-5.mp4',
          'type': 'mp4',
          'quality': '480p',
          'height': 480,
          'bitrate': 900000,
        },
        'fallback': {
          'url': 'https://cdn.example.com/videos/video-5.mp4',
          'path': 'videos/video-5.mp4',
          'type': 'mp4',
          'quality': '480p',
          'height': 480,
          'bitrate': 900000,
        },
      },
      'sources': [
        {
          'url': 'https://cdn.example.com/videos/video-5.mp4',
          'path': 'videos/video-5.mp4',
          'type': 'mp4',
          'quality': '480p',
          'height': 480,
          'bitrate': 900000,
        },
      ],
    });

    expect(video.videoUrl, 'https://cdn.example.com/videos/video-5.mp4');
    expect(video.playback?.mode, 'mp4_only');
    expect(video.hasMultipleMp4Sources, isFalse);
    expect(video.playback?.mp4Sources.map((source) => source.path), [
      'videos/video-5.mp4',
    ]);
    expect(video.playback?.effectiveModeForSourceType('mp4'), 'mp4_only');
  });

  group('lifecycle mirrors what the admin backend writes', () {
    Video build(Map<String, dynamic> overrides) => Video.fromMap({
      'id': 'v1',
      'videoUrl': 'https://cdn.example.com/video.mp4',
      'uid': 'author-1',
      ...overrides,
    });

    test('a freshly uploaded video is processing, then under review', () {
      expect(
        build({'status': 'processing', 'optimized': false}).lifecycle,
        VideoLifecycle.processing,
      );
      // optimizeMp4Video lands on under_review, not ready.
      expect(
        build({'status': 'under_review', 'optimized': true}).lifecycle,
        VideoLifecycle.underReview,
      );
    });

    test('only an admin approval makes a video live and playable', () {
      final approved = build({
        'status': 'ready',
        'optimized': true,
        'moderationStatus': 'approved',
      });
      expect(approved.lifecycle, VideoLifecycle.live);
      expect(approved.isPlayable, isTrue);
    });

    test('hidden and removed read as a decision, not as a pending wait', () {
      // adminSetVideoStatus leaves optimized: true on these, so the earlier
      // "optimized means under review" fallback reported them as awaiting an
      // approval that was never coming.
      for (final status in const ['hidden', 'removed']) {
        final video = build({'status': status, 'optimized': true});
        expect(
          video.lifecycle,
          VideoLifecycle.moderated,
          reason: 'status=$status',
        );
        expect(video.isPlayable, isFalse);
      }

      expect(
        build({
          'status': 'under_review',
          'optimized': true,
          'moderationStatus': 'hidden',
        }).lifecycle,
        VideoLifecycle.moderated,
      );
    });

    test('a rejection and a broken encode are both terminal failures', () {
      expect(
        build({
          'status': 'under_review',
          'optimized': true,
          'moderationStatus': 'rejected',
        }).lifecycle,
        VideoLifecycle.failed,
      );
      expect(
        build({'status': 'error', 'optimized': false}).lifecycle,
        VideoLifecycle.failed,
      );
    });

    // Recette staging, 2026-11-25 : un club deposant une video sur un joueur
    // qui la refuse laissait le document sur "processing" (jamais atteint
    // l'optimiseur) ou "under_review" (atteint, puis refuse) pour toujours --
    // affiche au joueur comme une video illisible "en cours de traitement",
    // alors que la decision est deja prise et definitive.
    test(
      'un joueur qui refuse une video de son club voit un etat terminal, '
      'pas "en cours de traitement"',
      () {
        final neverOptimized = build({
          'playerUid': 'player-1',
          'status': 'processing',
          'optimized': false,
          'playerConsentRequired': true,
          'playerConsentDecision': 'refused',
        });
        expect(neverOptimized.lifecycle, VideoLifecycle.consentRefused);
        expect(neverOptimized.isPlayable, isFalse);

        final optimizedThenRefused = build({
          'playerUid': 'player-1',
          'status': 'under_review',
          'optimized': true,
          'playerConsentRequired': true,
          'playerConsentDecision': 'refused',
        });
        expect(optimizedThenRefused.lifecycle, VideoLifecycle.consentRefused);
      },
    );

    test('a pending (not yet answered) club video stays a normal processing/review read', () {
      expect(
        build({
          'playerUid': 'player-1',
          'status': 'processing',
          'optimized': false,
          'playerConsentRequired': true,
        }).lifecycle,
        VideoLifecycle.processing,
      );
    });
  });
}
