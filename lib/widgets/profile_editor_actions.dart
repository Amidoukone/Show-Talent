import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../models/user.dart';
import '../controller/profile_controller.dart';
import '../screens/edit_advanced_profile_screen.dart';
import '../screens/edit_profil_screen.dart';

class ProfileEditorActions extends StatelessWidget {
  const ProfileEditorActions({
    required this.user,
    required this.controller,
    super.key,
  });

  final AppUser user;
  final ProfileController controller;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final hasAdvancedProfile = user.hasAdvancedProfile;
    final message = hasAdvancedProfile
        ? user.isPlayer
              ? l10n.profileCtaUpdatePlayerMessage
              : user.isClub
              ? l10n.profileCtaUpdateClubMessage
              : user.isRecruiter
              ? user.isAgent
                    ? l10n.profileCtaUpdateAgentMessage
                    : l10n.profileCtaUpdateRecruiterMessage
              : l10n.profileCtaUpdateDefaultMessage
        : user.isPlayer
        ? l10n.profileCtaCompletePlayerMessage
        : user.isClub
        ? l10n.profileCtaCompleteClubMessage
        : user.isRecruiter
        ? user.isAgent
              ? l10n.profileCtaCompleteAgentMessage
              : l10n.profileCtaCompleteRecruiterMessage
        : l10n.profileCtaCompleteDefaultMessage;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(message),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                OutlinedButton(
                  onPressed: () => Navigator.of(context).push<bool>(
                    MaterialPageRoute(
                      builder: (_) => EditProfileScreen(
                        user: user,
                        profileController: controller,
                      ),
                    ),
                  ),
                  child: Text(l10n.profileBasicEditorAction),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(context).push<bool>(
                    MaterialPageRoute(
                      builder: (_) => EditAdvancedProfileScreen(
                        user: user,
                        profileController: controller,
                      ),
                    ),
                  ),
                  child: Text(
                    user.isPlayer
                        ? l10n.profileAdvancedTitlePlayer
                        : l10n.profileAdvancedEditorAction,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
