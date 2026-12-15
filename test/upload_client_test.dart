import 'dart:io';

import 'package:adfoot/services/videos/data/upload_client.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

typedef PutHandler = Future<Response<dynamic>> Function(
  String path, {
  Object? data,
  Options? options,
  CancelToken? cancelToken,
});

class TestUploadHttpClient implements UploadHttpClient {
  TestUploadHttpClient(this._handler);

  final PutHandler _handler;

  @override
  Future<Response<dynamic>> put(
    String path, {
    Object? data,
    Options? options,
    CancelToken? cancelToken,
  }) {
    return _handler(
      path,
      data: data,
      options: options,
      cancelToken: cancelToken,
    );
  }
}

class RefreshingUploadClient extends UploadClient {
  RefreshingUploadClient({
    required UploadHttpClient httpClient,
    required this.refreshedSession,
    required Future<String> Function() cachePathProvider,
    String? Function()? currentUserUid,
  }) : super(
         currentUserUid: currentUserUid ?? () => 'test-owner',
         httpClient: httpClient,
         cachePathProvider: cachePathProvider,
         videoRetryDelay: Duration.zero,
         maxChunkRetries: 2,
       );

  final UploadSessionState refreshedSession;
  int refreshCalls = 0;
  final List<String> refreshedSessionIds = <String>[];

  @override
  Future<UploadSessionState> refreshSession(UploadSessionState session) async {
    refreshCalls += 1;
    refreshedSessionIds.add(session.sessionId);
    return refreshedSession;
  }
}

Response<dynamic> buildResponse(
  int statusCode, {
  Map<String, List<String>> headers = const {},
}) {
  return Response<dynamic>(
    requestOptions: RequestOptions(path: 'https://upload.example.com'),
    statusCode: statusCode,
    headers: Headers.fromMap(headers),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = Directory('test/.tmp/upload_client');
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
    await tempDir.create(recursive: true);
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<File> createFile(String name, List<int> bytes) async {
    final file = File('${tempDir.path}/$name');
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  UploadSessionState buildSession() {
    return UploadSessionState(
      ownerUid: 'test-owner',
      sessionId: 'session-1',
      uploadUrl: 'https://upload.example.com/video',
      expiresAt: DateTime.now().add(const Duration(minutes: 10)),
      videoPath: 'videos/session-1.mp4',
      thumbnailPath: 'thumbnails/session-1.jpg',
      localFilePath: '${tempDir.path}/video.mp4',
    );
  }

  ThumbnailUploadTicket buildTicket() {
    return ThumbnailUploadTicket(
      uploadUrl: 'https://upload.example.com/thumb',
      thumbnailPath: 'thumbnails/session-1.jpg',
      expiresAt: DateTime.now().add(const Duration(minutes: 10)),
      expectedSize: 4,
      expectedHash: 'hash',
      contentType: 'image/jpeg',
    );
  }

  // A session that was claimed but never negotiated: the id is reserved on
  // disk before createUploadSession is called, so a timed-out or lost response
  // leaves something to resume from instead of an orphaned videos/{id} doc
  // stuck at status "processing".
  UploadSessionState buildReservedSession() {
    return UploadSessionState(
      ownerUid: 'test-owner',
      sessionId: 'reserved-session',
      uploadUrl: '',
      expiresAt: DateTime.fromMillisecondsSinceEpoch(0),
      videoPath: '',
      thumbnailPath: '',
      localFilePath: '${tempDir.path}/video.mp4',
    );
  }

  group('an interrupted session is resumed, never duplicated', () {
    test('a partial write preserves the last complete checkpoint', () async {
      final path = '${tempDir.path}/checkpoint.json';
      UploadClient client() =>
          UploadClient(cachePathProvider: () async => path);
      final writer = client();
      await writer.persistSession(buildSession());
      await writer.persistSession(buildSession().copyWith(uploadedBytes: 2));
      await File('$path.pending').writeAsString('{"sessionId":');
      expect((await client().loadPersistedSession())?.uploadedBytes, 2);
      await writer.clearPersistedSession();
      expect(await File('$path.pending').exists(), isFalse);
      expect(await client().loadPersistedSession(), isNull);
    });

    test('cancellation wins over an outstanding checkpoint write', () async {
      final path = '${tempDir.path}/cancel.json';
      final writer = UploadClient(cachePathProvider: () async => path);
      await Future.wait([
        writer.persistSession(buildSession()),
        writer.clearPersistedSession(),
      ]);
      expect(await File(path).exists(), isFalse);
      expect(await File('$path.pending').exists(), isFalse);
    });

    test('signing out never reuses a prior signed upload URL', () async {
      String? currentUid = 'test-owner';
      final client = RefreshingUploadClient(
        currentUserUid: () => currentUid,
        httpClient: TestUploadHttpClient(
          (path, {data, options, cancelToken}) async => buildResponse(200),
        ),
        refreshedSession: buildSession(),
        cachePathProvider: () async => '${tempDir.path}/signout.json',
      );
      await client.persistSession(buildSession());
      currentUid = null;
      await expectLater(
        client.ensureSession(
          localFilePath: '${tempDir.path}/video.mp4',
          fileSizeBytes: 4,
        ),
        throwsA(isA<UploadClientException>()),
      );
      expect(client.refreshCalls, 0);
    });

    test('a reserved session is renegotiated under the same id', () async {
      final client = RefreshingUploadClient(
        httpClient: TestUploadHttpClient(
          (path, {data, options, cancelToken}) async => buildResponse(200),
        ),
        refreshedSession: buildSession(),
        cachePathProvider: () async => '${tempDir.path}/reserved.json',
      );

      await client.persistSession(buildReservedSession());

      final session = await client.ensureSession(
        localFilePath: '${tempDir.path}/video.mp4',
        fileSizeBytes: 4,
      );

      expect(client.refreshCalls, 1);
      expect(client.refreshedSessionIds, ['reserved-session']);
      expect(session.uploadUrl, isNotEmpty);
    });

    test('a live session is reused as-is, with no renegotiation', () async {
      final client = RefreshingUploadClient(
        httpClient: TestUploadHttpClient(
          (path, {data, options, cancelToken}) async => buildResponse(200),
        ),
        refreshedSession: buildSession(),
        cachePathProvider: () async => '${tempDir.path}/live.json',
      );

      await client.persistSession(buildSession());

      final session = await client.ensureSession(
        localFilePath: '${tempDir.path}/video.mp4',
        fileSizeBytes: 4,
      );

      expect(client.refreshCalls, 0);
      expect(session.sessionId, 'session-1');
    });

    test('an expired session is renegotiated under the same id', () async {
      final client = RefreshingUploadClient(
        httpClient: TestUploadHttpClient(
          (path, {data, options, cancelToken}) async => buildResponse(200),
        ),
        refreshedSession: buildSession(),
        cachePathProvider: () async => '${tempDir.path}/expired.json',
      );

      await client.persistSession(
        UploadSessionState(
          ownerUid: 'test-owner',
          sessionId: 'session-1',
          uploadUrl: 'https://upload.example.com/video',
          expiresAt: DateTime.now().subtract(const Duration(minutes: 1)),
          videoPath: 'videos/session-1.mp4',
          thumbnailPath: 'thumbnails/session-1.jpg',
          localFilePath: '${tempDir.path}/video.mp4',
        ),
      );

      await client.ensureSession(
        localFilePath: '${tempDir.path}/video.mp4',
        fileSizeBytes: 4,
      );

      expect(client.refreshedSessionIds, ['session-1']);
    });
  });

  test('the session budget covers this layer\'s own retries', () {
    // The controller used to cut session creation off at a flat 125s while
    // this layer would still be retrying, so it abandoned sessions the last
    // attempt would have completed -- and the server had already created them.
    final client = UploadClient(
      currentUserUid: () => 'test-owner',
      httpClient: TestUploadHttpClient(
        (path, {data, options, cancelToken}) async => buildResponse(200),
      ),
      cachePathProvider: () async => '${tempDir.path}/budget.json',
      maxCallableRetries: 3,
    );

    expect(
      client.sessionCreationBudget,
      greaterThan(const Duration(seconds: 75) * 3),
    );
  });

  test('clearing the checkpoint invalidates every reader', () async {
    final path = '${tempDir.path}/shared.json';
    final reader = UploadClient(cachePathProvider: () async => path);
    final writer = UploadClient(cachePathProvider: () async => path);
    await writer.persistSession(buildSession());
    expect(await reader.loadPersistedSession(), isNotNull);
    await writer.clearPersistedSession();
    expect(await reader.loadPersistedSession(), isNull);
  });

  for (final mode in ['cancel', 'switch', 'clear']) {
    test(
      'an outstanding probe stops before sending bytes after $mode',
      () async {
        final file = await createFile('probe.bin', [1, 2, 3, 4]);
        final path = '${tempDir.path}/interrupted.json';
        var uid = 'test-owner';
        var calls = 0;
        final token = CancelToken();
        final client = UploadClient(
          currentUserUid: () => uid,
          cachePathProvider: () async => path,
          httpClient: TestUploadHttpClient((
            url, {
            data,
            options,
            cancelToken,
          }) async {
            calls++;
            expect(cancelToken, same(token));
            if (mode == 'cancel') token.cancel();
            if (mode == 'switch') uid = 'other';
            if (mode == 'clear') {
              await UploadClient(cachePathProvider: () async => path)
                  .clearPersistedSession();
            }
            return buildResponse(308);
          }),
        );
        await expectLater(
          client.uploadFile(
            session: buildSession(),
            file: file,
            onProgress: (_) => fail('Unexpected progress'),
            cancelToken: token,
          ),
          throwsA(
            mode == 'cancel'
                ? isA<DioException>()
                : isA<UploadClientException>(),
          ),
        );
        expect(calls, 1);
        expect(await File(path).exists(), isFalse);
      },
    );
  }

  test('a server with no bytes overrides a stale partial checkpoint', () async {
    final file = await createFile('partial.bin', [1, 2, 3, 4]);
    final ranges = <String>[];
    final client = UploadClient(
      currentUserUid: () => 'test-owner',
      cachePathProvider: () async => '${tempDir.path}/partial.json',
      httpClient: TestUploadHttpClient((
        url, {
        data,
        options,
        cancelToken,
      }) async {
        ranges.add(options!.headers!['Content-Range'] as String);
        return buildResponse(ranges.length == 1 ? 308 : 200);
      }),
    );
    await client.uploadFile(
      session: buildSession().copyWith(uploadedBytes: 2),
      file: file,
      onProgress: (_) {},
    );
    expect(ranges, ['bytes */4', 'bytes 0-3/4']);
  });

  test('uploadFile accepts 200, 201 and 204 terminal statuses', () async {
    for (final statusCode in const [200, 201, 204]) {
      final file = await createFile('video_$statusCode.bin', [1, 2, 3, 4]);
      final progressValues = <double>[];

      final client = UploadClient(
        currentUserUid: () => 'test-owner',
        httpClient: TestUploadHttpClient((
          path, {
          data,
          options,
          cancelToken,
        }) async {
          final contentRange = options?.headers?['Content-Range'] as String?;
          if (contentRange == 'bytes */4') {
            return buildResponse(400);
          }
          return buildResponse(statusCode);
        }),
        cachePathProvider: () async =>
            '${tempDir.path}/session_$statusCode.json',
        videoRetryDelay: Duration.zero,
        maxChunkRetries: 2,
      );

      final uploaded = await client.uploadFile(
        session: buildSession(),
        file: file,
        onProgress: progressValues.add,
      );

      expect(uploaded, isTrue);
      expect(progressValues, isNotEmpty);
      expect(progressValues.last, 1.0);
    }
  });

  test('uploadFile continues after 308 and completes on final 200', () async {
    final file = await createFile(
      'video_large.bin',
      List<int>.generate(1024 * 1024 + 16, (index) => index % 255),
    );
    final progressValues = <double>[];
    var uploadCalls = 0;

    final client = UploadClient(
      currentUserUid: () => 'test-owner',
      httpClient: TestUploadHttpClient((
        path, {
        data,
        options,
        cancelToken,
      }) async {
        final contentRange = options?.headers?['Content-Range'] as String?;
        if (contentRange == 'bytes */1048592') {
          return buildResponse(400);
        }

        uploadCalls += 1;
        if (uploadCalls == 1) {
          return buildResponse(
            308,
            headers: const {
              'range': ['bytes=0-1048575'],
            },
          );
        }

        return buildResponse(200);
      }),
      cachePathProvider: () async => '${tempDir.path}/session_resume.json',
      videoRetryDelay: Duration.zero,
      maxChunkRetries: 2,
    );

    final uploaded = await client.uploadFile(
      session: buildSession(),
      file: file,
      onProgress: progressValues.add,
    );

    expect(uploaded, isTrue);
    expect(uploadCalls, 2);
    expect(progressValues.last, 1.0);
  });

  test(
    'uploadFile restarts from zero after refreshing an expired URL',
    () async {
      final file = await createFile('video_refresh.bin', [1, 2, 3, 4]);
      final contentRanges = <String>[];

      final expiredSession = buildSession().copyWith(
        expiresAt: DateTime.now().subtract(const Duration(minutes: 1)),
        uploadedBytes: 2,
      );
      final refreshedSession = expiredSession.copyWith(
        uploadUrl: 'https://upload.example.com/video-refreshed',
        expiresAt: DateTime.now().add(const Duration(minutes: 10)),
        uploadedBytes: 0,
      );

      final client = RefreshingUploadClient(
        refreshedSession: refreshedSession,
        cachePathProvider: () async => '${tempDir.path}/session_refresh.json',
        httpClient: TestUploadHttpClient((
          path, {
          data,
          options,
          cancelToken,
        }) async {
          final contentRange = options?.headers?['Content-Range'] as String?;
          if (contentRange == 'bytes */4') {
            return buildResponse(400);
          }

          contentRanges.add(contentRange ?? '');
          expect(path, refreshedSession.uploadUrl);
          return buildResponse(200);
        }),
      );

      final uploaded = await client.uploadFile(
        session: expiredSession,
        file: file,
        onProgress: (_) {},
      );

      expect(uploaded, isTrue);
      expect(client.refreshCalls, 1);
      expect(contentRanges, ['bytes 0-3/4']);
    },
  );

  test(
    'uploadFile does not trust a completed local offset without remote state',
    () async {
      final file = await createFile('video_unverified.bin', [1, 2, 3, 4]);
      final contentRanges = <String>[];
      final progressValues = <double>[];

      final client = UploadClient(
        currentUserUid: () => 'test-owner',
        httpClient: TestUploadHttpClient((
          path, {
          data,
          options,
          cancelToken,
        }) async {
          final contentRange = options?.headers?['Content-Range'] as String?;
          if (contentRange == 'bytes */4') {
            return buildResponse(400);
          }

          contentRanges.add(contentRange ?? '');
          return buildResponse(200);
        }),
        cachePathProvider: () async =>
            '${tempDir.path}/session_unverified.json',
        videoRetryDelay: Duration.zero,
        maxChunkRetries: 2,
      );

      final uploaded = await client.uploadFile(
        session: buildSession().copyWith(uploadedBytes: 4),
        file: file,
        onProgress: progressValues.add,
      );

      expect(uploaded, isTrue);
      expect(contentRanges, ['bytes 0-3/4']);
      expect(progressValues.last, 1.0);
    },
  );

  test('uploadFile rejects unexpected 400 after bounded retries', () async {
    final file = await createFile('video_error.bin', [1, 2, 3, 4]);
    var uploadAttempts = 0;

    final client = UploadClient(
      currentUserUid: () => 'test-owner',
      httpClient: TestUploadHttpClient((
        path, {
        data,
        options,
        cancelToken,
      }) async {
        final contentRange = options?.headers?['Content-Range'] as String?;
        if (contentRange == 'bytes */4') {
          return buildResponse(400);
        }

        uploadAttempts += 1;
        return buildResponse(400);
      }),
      cachePathProvider: () async => '${tempDir.path}/session_error.json',
      videoRetryDelay: Duration.zero,
      maxChunkRetries: 2,
    );

    await expectLater(
      () => client.uploadFile(
        session: buildSession(),
        file: file,
        onProgress: (_) {},
      ),
      throwsA(
        isA<UploadClientException>()
            .having((e) => e.statusCode, 'statusCode', 400)
            .having(
              (e) => e.message,
              'message',
              contains('après 2 tentatives'),
            ),
      ),
    );

    expect(uploadAttempts, 2);
  });

  test(
    'uploadThumbnailFile accepts 204 and rejects 404 after retries',
    () async {
      final file = await createFile('thumb.bin', [1, 2, 3, 4]);
      var failingAttempts = 0;

      final successClient = UploadClient(
        httpClient: TestUploadHttpClient(
          (path, {data, options, cancelToken}) async => buildResponse(204),
        ),
        thumbnailRetryDelay: Duration.zero,
        maxChunkRetries: 2,
      );

      final uploaded = await successClient.uploadThumbnailFile(
        ticket: buildTicket(),
        file: file,
        onProgress: (_) {},
      );

      expect(uploaded, isTrue);

      final failingClient = UploadClient(
        httpClient: TestUploadHttpClient((
          path, {
          data,
          options,
          cancelToken,
        }) async {
          failingAttempts += 1;
          return buildResponse(404);
        }),
        thumbnailRetryDelay: Duration.zero,
        maxChunkRetries: 2,
      );

      await expectLater(
        () => failingClient.uploadThumbnailFile(
          ticket: buildTicket(),
          file: file,
          onProgress: (_) {},
        ),
        throwsA(
          isA<UploadClientException>()
              .having((e) => e.statusCode, 'statusCode', 404)
              .having((e) => e.message, 'message', contains('miniature')),
        ),
      );

      expect(failingAttempts, 2);
    },
  );
}
