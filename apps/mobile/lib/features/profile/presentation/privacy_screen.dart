import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/config/env.dart';
import '../../../core/demo/demo_mode.dart';
import '../../../core/localization/app_localizations.dart';
import '../../../core/network/api_exception.dart';
import '../../../core/providers.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/fit_card.dart';
import '../../auth/application/auth_controller.dart';
import '../../programs/application/program_providers.dart';
import '../../progress/application/progress_providers.dart';
import '../../workout/application/workout_controller.dart';

/// Privacy, data export and account deletion.
class PrivacyScreen extends ConsumerStatefulWidget {
  const PrivacyScreen({super.key});

  @override
  ConsumerState<PrivacyScreen> createState() => _PrivacyScreenState();
}

class _PrivacyScreenState extends ConsumerState<PrivacyScreen> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final AppLocalizations l10n = context.l10n;
    final ThemeData theme = Theme.of(context);
    final bool isDemo = ref.watch(isDemoProvider);

    return Scaffold(
      appBar: AppBar(title: Text(l10n.t('profilePrivacy'))),
      body: ListView(
        padding: const EdgeInsets.all(AppSpacing.screenPadding),
        children: <Widget>[
          FitCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(l10n.t('profilePrivacy'),
                    style: theme.textTheme.titleMedium),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  l10n.t('progressPhotosPrivate'),
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  l10n.t('privacyVisibleOnlyToYou'),
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          FitCard(
            onTap: () => _openUrl('${Env.appPublicUrl}/privacy'),
            child: Row(
              children: <Widget>[
                const Icon(Icons.description_outlined, size: 20),
                const SizedBox(width: AppSpacing.lg),
                Expanded(child: Text(l10n.t('profilePrivacyPolicy'))),
                const Icon(Icons.open_in_new_rounded, size: 18),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          FitCard(
            onTap: () => _openUrl('${Env.appPublicUrl}/terms'),
            child: Row(
              children: <Widget>[
                const Icon(Icons.gavel_rounded, size: 20),
                const SizedBox(width: AppSpacing.lg),
                Expanded(child: Text(l10n.t('profileTerms'))),
                const Icon(Icons.open_in_new_rounded, size: 18),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          if (!isDemo)
            FitCard(
              onTap: _busy ? null : _export,
              child: Row(
                children: <Widget>[
                  const Icon(Icons.download_outlined, size: 20),
                  const SizedBox(width: AppSpacing.lg),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(l10n.t('profileExportData')),
                        Text(
                          l10n.t('privacyExportDescription'),
                          style: theme.textTheme.labelSmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          if (!isDemo) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            FitCard(
              onTap: _busy ? null : _restoreTraining,
              child: Row(
                children: <Widget>[
                  const Icon(Icons.restore_rounded, size: 20),
                  const SizedBox(width: AppSpacing.lg),
                  Expanded(child: Text(l10n.t('privacyRestoreTraining'))),
                ],
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.xxl),
          FitCard(
            borderColor: context.fitColors.danger.withValues(alpha: 0.5),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  l10n.t('profileDeleteAccount'),
                  style: theme.textTheme.titleSmall
                      ?.copyWith(color: context.fitColors.danger),
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  l10n.t('profileDeleteWarning'),
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: AppSpacing.lg),
                OutlinedButton(
                  onPressed: () => _confirmDelete(context, ref),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: context.fitColors.danger,
                    side: BorderSide(color: context.fitColors.danger),
                  ),
                  child: Text(l10n.t('profileDeleteAccount')),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _export() async {
    setState(() => _busy = true);
    final AppLocalizations l10n = context.l10n;
    try {
      final Map<String, dynamic> data = await ref
          .read(apiClientProvider)
          .get<Map<String, dynamic>>('/api/v1/profile/export');
      if (!mounted) return;
      await Share.shareXFiles(
        <XFile>[
          XFile.fromData(
            utf8.encode(const JsonEncoder.withIndent('  ').convert(data)),
            mimeType: 'application/json',
          ),
        ],
        fileNameOverrides: <String>['fittrack-export.json'],
        subject: l10n.t('profileExportData'),
      );
    } on Object {
      if (mounted) AppToast.error(context, l10n.t('privacyExportFailed'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restoreTraining() async {
    final AppLocalizations l10n = context.l10n;
    setState(() => _busy = true);
    try {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          title: Text(l10n.t('privacyRestoreTraining')),
          content: Text(l10n.t('privacyRestoreTrainingDescription')),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(l10n.t('actionCancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(l10n.t('privacySelectBackup')),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      final FilePickerResult? picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: <String>['json'],
      );
      final String? path = picked?.files.single.path;
      if (path == null || !mounted) return;
      final Object? data = json.decode(await File(path).readAsString());
      if (data is! Map<String, dynamic> || data['export_version'] != 2) {
        throw const FormatException('Unsupported FitTrack export');
      }
      if (!mounted) return;
      await ref.read(apiClientProvider).post<Map<String, dynamic>>(
            '/api/v1/profile/restore-training',
            data: data,
          );
      if (!mounted) return;
      invalidatePrograms(ref);
      invalidateProgress(ref);
      ref.invalidate(workoutHistoryProvider);
      ref.invalidate(personalRecordsProvider);
      await ref.read(authControllerProvider.notifier).refreshUser();
      if (mounted) AppToast.success(context, l10n.t('privacyRestoreDone'));
    } on FormatException {
      if (mounted) AppToast.error(context, l10n.t('privacyRestoreInvalid'));
    } on ApiException catch (error) {
      final String key = error.isConflict
          ? 'privacyRestoreConflict'
          : error.statusCode == 422
              ? 'privacyRestoreInvalid'
              : 'privacyRestoreFailed';
      if (mounted) AppToast.error(context, l10n.t(key));
    } on Object {
      if (mounted) AppToast.error(context, l10n.t('privacyRestoreFailed'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openUrl(String url) async {
    final Uri uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _confirmDelete(BuildContext context, WidgetRef ref) async {
    final AppLocalizations l10n = context.l10n;
    final TextEditingController password = TextEditingController();

    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(l10n.t('profileDeleteAccount')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(l10n.t('profileDeleteWarning')),
            const SizedBox(height: AppSpacing.lg),
            TextField(
              controller: password,
              obscureText: true,
              decoration: InputDecoration(labelText: l10n.t('authPassword')),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.t('actionCancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: context.fitColors.danger,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.t('actionDelete')),
          ),
        ],
      ),
    );

    if (confirmed ?? false) {
      final bool deleted = await ref
          .read(authControllerProvider.notifier)
          .deleteAccount(password: password.text);
      if (!deleted && context.mounted) {
        AppToast.error(context, l10n.t('errorGeneric'));
      }
    }
    password.dispose();
  }
}
