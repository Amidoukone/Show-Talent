import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../controller/event_controller.dart';
import '../l10n/generated/app_localizations.dart';
import '../models/event.dart';
import '../models/user.dart';
import '../services/app_logger.dart';
import 'club_player_picker_sheet.dart';

class EventSelectionSheet extends StatefulWidget {
  const EventSelectionSheet({super.key, required this.event});
  final Event event;

  @override
  State<EventSelectionSheet> createState() => _EventSelectionSheetState();
}

class _EventSelectionSheetState extends State<EventSelectionSheet> {
  late Event _event = widget.event;
  bool _busy = false;
  bool _failed = false;

  Future<void> _change([AppUser? existing]) async {
    if (_busy || _failed) return;
    setState(() => _busy = true);
    try {
      final player =
          existing ??
          await showClubPlayerPicker(
            context,
            eventExcludedUids: {
              _event.organisateur.uid,
              for (final user in _event.participants) user.uid,
            },
          );
      if (player == null || !mounted) return;
      final l10n = AppLocalizations.of(context)!;
      final adding = existing == null;
      final action = adding
          ? l10n.eventSelectionAdd
          : l10n.eventSelectionRemove;
      final approved = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(action),
          content: Text('${player.nom} · ${_event.titre}'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.commonCancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      );
      if (approved != true || !mounted) return;
      final updated = await Get.find<EventController>().selectParticipant(
        _event,
        player,
        adding,
      );
      if (!mounted) return;
      if (updated == null) {
        _failed = true;
      } else {
        _event = updated;
      }
    } catch (error, stackTrace) {
      _failed = true;
      AppLogger.warning(
        'Event selection not confirmed',
        source: 'events/selection',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final full =
        _event.capaciteMax != null &&
        _event.participantCount >= _event.capaciteMax!;
    final locked = _busy || _failed;
    return SafeArea(
      child: FractionallySizedBox(
        heightFactor: .75,
        child: Column(
          children: [
            ListTile(
              title: Text(l10n.eventManageParticipantsButton),
              subtitle: Text(
                l10n.eventParticipantsCountLabel(_event.participantCount),
              ),
              trailing: CloseButton(onPressed: () => Navigator.pop(context)),
            ),
            if (_event.privateParticipantCount == null)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(l10n.eventSelectionLegacyNotice),
              ),
            if (_busy) const LinearProgressIndicator(),
            if (_failed)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(l10n.eventSelectionFailure),
              ),
            Expanded(
              child: ListView.builder(
                itemCount: _event.participants.length,
                itemBuilder: (context, index) {
                  final player = _event.participants[index];
                  return ListTile(
                    title: Text(player.nom),
                    trailing: IconButton(
                      tooltip: l10n.eventSelectionRemove,
                      onPressed: locked ? null : () => _change(player),
                      icon: const Icon(Icons.person_remove_outlined),
                    ),
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: FilledButton.icon(
                onPressed: locked || full ? null : () => _change(),
                icon: const Icon(Icons.person_add_alt_1),
                label: Text(
                  full ? l10n.eventFullLabel : l10n.eventSelectionAdd,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
