import 'dart:async';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/video.dart';
import 'package:adfoot/widgets/ad_app_bar.dart';

/// Private preview of one exact submission, before a publication decision.
class ClubVideoPreviewScreen extends StatefulWidget {
  const ClubVideoPreviewScreen({required this.video, super.key});
  final Video video;

  @override
  State<ClubVideoPreviewScreen> createState() => _ClubVideoPreviewScreenState();
}

class _ClubVideoPreviewScreenState extends State<ClubVideoPreviewScreen>
    with WidgetsBindingObserver {
  VideoPlayerController? _player;
  bool _ready = false;
  bool _failed = false;
  bool _watched = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
  }

  Future<void> _load() async {
    final uri = Uri.tryParse(widget.video.effectiveUrl);
    if (uri == null || uri.scheme != 'https') {
      setState(() => _failed = true);
      return;
    }
    final player = VideoPlayerController.networkUrl(uri);
    _player = player;
    try {
      await player.initialize().timeout(const Duration(seconds: 30));
      if (!mounted) return;
      player.addListener(_onPlayback);
      setState(() => _ready = true);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  bool _isPlaying = false;

  void _onPlayback() {
    final value = _player?.value;
    if (!mounted || value == null) return;
    var needsRebuild = false;
    if (value.hasError && !_failed) {
      _failed = true;
      needsRebuild = true;
    }
    if (!_watched && value.position > Duration.zero) {
      _watched = true;
      needsRebuild = true;
    }
    if (_isPlaying != value.isPlaying) {
      _isPlaying = value.isPlaying;
      needsRebuild = true;
    }
    if (needsRebuild) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) unawaited(_setPlaying(false));
  }

  Future<void> _setPlaying(bool playing) async {
    final player = _player;
    if (player == null || !_ready || _failed) return;
    try {
      if (playing) {
        await player.play();
      } else {
        await player.pause();
      }
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _player?.removeListener(_onPlayback);
    unawaited(_player?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AdAppBar(
        title: l10n.clubVideoPreviewTitle,
        showBottomDivider: true,
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              if (widget.video.description.isNotEmpty)
                Text(widget.video.description),
              Expanded(
                child: Center(
                  child: _failed
                      ? Text(l10n.clubVideoPreviewUnavailable)
                      : !_ready
                      ? const CircularProgressIndicator()
                      : AspectRatio(
                          aspectRatio: _player!.value.aspectRatio,
                          child: VideoPlayer(_player!),
                        ),
                ),
              ),
              if (_ready && !_failed)
                OutlinedButton.icon(
                  onPressed: () => _setPlaying(!_isPlaying),
                  icon: Icon(_isPlaying ? Icons.pause : Icons.play_arrow),
                  label: Text(l10n.clubVideoPreviewPlay),
                ),
              FilledButton(
                onPressed: _watched && !_failed
                    ? () => Navigator.of(context).pop(true)
                    : null,
                child: Text(l10n.clubVideoPreviewDone),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
