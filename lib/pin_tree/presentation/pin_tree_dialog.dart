/// The steps of pinning a drive or folder, inside one dialog: reading the
/// source, the review, signing and saving, then done.
library;

import 'dart:math';

import 'package:ardrive/components/turbo_credits_funding.dart';
import 'package:ardrive/components/upload_review_dialog.dart';
import 'package:ardrive/locked_drives/presentation/drive_write_failure_message.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_cubit.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/turbo/topup/views/topup_modal.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/filesize.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// The dialog's content for the [PinTreeCubit] above it, which it starts.
///
/// [destinationName] is the folder the copy goes in. [onOpen] opens the
/// copy once it's done.
class PinTreeDialog extends StatefulWidget {
  const PinTreeDialog({
    super.key,
    required this.destinationName,
    required this.isFolder,
    this.onOpen,
    this.onBack,
  });

  final String destinationName;

  /// A folder is pinned, not a whole drive: what the reading step says.
  final bool isFolder;
  final void Function(String folderId)? onOpen;

  /// When reading fails, goes back to where the source was chosen instead
  /// of closing: New pin keeps the ID typed in.
  final VoidCallback? onBack;

  @override
  State<PinTreeDialog> createState() => _PinTreeDialogState();
}

class _PinTreeDialogState extends State<PinTreeDialog> {
  /// Above [PinTreeCubit.largeTreeFileCount] files, the count is confirmed.
  bool _largeConfirmed = false;

  @override
  void initState() {
    super.initState();
    final cubit = context.read<PinTreeCubit>()..start();
    // No one signed in: canceled before the listener below is attached.
    if (cubit.state is PinTreeCanceled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _close();
      });
    }
  }

  void _close() => Navigator.of(context).pop();

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<PinTreeCubit, PinTreeState>(
      listener: (context, state) {
        if (state is PinTreeCanceled) _close();
      },
      builder: (context, state) => switch (state) {
        PinTreeReading() => _reading(state),
        PinTreeReadFailed() => _readFailed(state),
        PinTreeReview() => _review(state),
        PinTreeSigning() => _progress(
            state.review,
            appLocalizationsOf(context)
                .pinTreeSigning(state.signed, state.total),
            state.total == 0 ? null : state.signed / state.total,
            canCancel: true,
          ),
        PinTreeUploading() => _progress(
            state.review,
            // The part in hand: the one after those saved.
            appLocalizationsOf(context).pinTreeSaving(
                min(state.posted + 1, state.review.prepared.bundles.length),
                state.review.prepared.bundles.length),
            state.posted / state.review.prepared.bundles.length,
            // Only until the first part is out: a copy is never left part
            // written on purpose.
            canCancel: state.posted == 0,
          ),
        PinTreeDone() => _done(state),
        PinTreeWriteFailed() => _writeFailed(state),
        PinTreeCanceled() => const SizedBox.shrink(),
      },
    );
  }

  Widget _body(List<Widget> children) => SizedBox(
        width: kMediumDialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      );

  Text _text(String text, {bool low = false}) {
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    return Text(
      text,
      style: ArDriveTypographyNew.of(context).paragraphNormal(
        color: low ? colors.textMid : colors.textHigh,
      ),
    );
  }

  Widget _reading(PinTreeReading state) {
    final l10n = appLocalizationsOf(context);
    final cubit = context.read<PinTreeCubit>();
    // The artifact path reads the drive whole and knows no total.
    final known = state.itemsTotal > 0;
    return ArDriveStandardModalNew(
      title: widget.isFolder
          ? l10n.pinTreeReadingFolder
          : l10n.pinTreeReadingDrive,
      content: _body([
        ArDriveLinearProgress(
          value: known ? state.itemsRead / state.itemsTotal : null,
        ),
        const SizedBox(height: ArDriveSpacing.sm),
        _text(
          known
              ? l10n.pinTreeReadingCount(state.itemsRead, state.itemsTotal)
              : l10n.pinTreeReadingWhole,
          low: true,
        ),
        if (state.attempt > 1) ...[
          const SizedBox(height: ArDriveSpacing.xs),
          _text(l10n.pinTreeReadingAgain, low: true),
        ],
      ]),
      actions: [
        ModalAction.dismiss(action: cubit.cancel, title: l10n.cancel),
      ],
    );
  }

  Widget _readFailed(PinTreeReadFailed state) {
    final l10n = appLocalizationsOf(context);
    final cubit = context.read<PinTreeCubit>();
    final (message, canRetry) = switch (state.reason) {
      PinTreeReadFailure.notFound => (l10n.pinTreeNotFound, false),
      PinTreeReadFailure.private => (l10n.newPinPrivate, false),
      PinTreeReadFailure.incomplete => (
          l10n.pinTreeIncomplete(state.unreadCount),
          true,
        ),
      PinTreeReadFailure.pending => (l10n.pinTreePending, true),
      PinTreeReadFailure.unreachable => (l10n.pinTreeUnreachable, true),
    };
    return ArDriveStandardModalNew(
      title: l10n.pinTreeCantPin,
      content: _body([_text(message)]),
      actions: [
        if (widget.onBack case final onBack?)
          ModalAction.dismiss(action: onBack, title: l10n.back)
        else
          ModalAction.close(action: _close, title: l10n.close),
        if (canRetry) ModalAction(action: cubit.start, title: l10n.tryAgain),
      ],
    );
  }

  Widget _review(PinTreeReview state) {
    final l10n = appLocalizationsOf(context);
    final cubit = context.read<PinTreeCubit>();
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;

    Widget figure(String label, String value) => Padding(
          padding: const EdgeInsets.only(bottom: ArDriveSpacing.xs),
          child: Row(
            children: [
              Expanded(
                child: Text(label,
                    style: typography.paragraphNormal(color: colors.textMid)),
              ),
              Text(value,
                  style: typography.paragraphNormal(color: colors.textHigh)),
            ],
          ),
        );

    return UploadReviewDialog(
      title: l10n.pinTreeReviewTitle,
      destination: widget.destinationName,
      destinationIsPrivate: state.destination.isPrivate,
      files: const [],
      summary: state.cost?.summary,
      primaryLabel: l10n.pinTreePin,
      primaryEnabled: !state.isLarge || _largeConfirmed,
      subject: ReviewCostSubject.change,
      onUpload: (_) => cubit.confirm(),
      // Canceling emits PinTreeCanceled, and the listener closes.
      onCancel: cubit.cancel,
      funding: TurboCreditsFunding(context, onRefresh: cubit.refreshCost),
      leading: [
        figure(l10n.pinTreeNewFolder, state.folderName),
        figure(l10n.pinTreeFiles, '${state.fileCount}'),
        figure(l10n.pinTreeFolders, '${state.folderCount}'),
        figure(l10n.pinTreeData, filesize(state.dataSize)),
        const SizedBox(height: ArDriveSpacing.xs),
        _text(l10n.pinTreeNoReupload, low: true),
        if (state.destination.isPrivate) ...[
          const SizedBox(height: ArDriveSpacing.xs),
          _text(l10n.pinTreePrivateNote, low: true),
        ],
        if (state.isLarge) ...[
          const SizedBox(height: ArDriveSpacing.sm),
          ArDriveCheckBox(
            checked: _largeConfirmed,
            title: l10n.pinTreeConfirmLarge(state.fileCount),
            onChange: (value) => setState(() => _largeConfirmed = value),
          ),
        ],
        const SizedBox(height: ArDriveSpacing.md),
      ],
    );
  }

  Widget _progress(
    PinTreeReview review,
    String line,
    double? value, {
    required bool canCancel,
  }) {
    final l10n = appLocalizationsOf(context);
    return ArDriveStandardModalNew(
      title: l10n.pinTreePinning(review.folderName),
      content: _body([
        ArDriveLinearProgress(value: value),
        const SizedBox(height: ArDriveSpacing.sm),
        _text(line, low: true),
      ]),
      actions: [
        ModalAction.dismiss(
          action: context.read<PinTreeCubit>().cancel,
          title: l10n.cancel,
          isEnable: canCancel,
        ),
      ],
    );
  }

  Widget _done(PinTreeDone state) {
    final l10n = appLocalizationsOf(context);
    final onOpen = widget.onOpen;
    return ArDriveStandardModalNew(
      title: l10n.pinTreeDoneTitle,
      content: _body([
        _text(l10n.pinTreeDone(state.folderName, state.fileCount)),
        if (!state.recorded) ...[
          const SizedBox(height: ArDriveSpacing.xs),
          _text(l10n.pinTreeAfterSync, low: true),
        ],
      ]),
      actions: [
        ModalAction.close(action: _close, title: l10n.close),
        // Not recorded here: there is no folder to open until a sync.
        if (onOpen != null && state.recorded)
          ModalAction(
            action: () {
              _close();
              onOpen(state.folderId);
            },
            title: l10n.pinTreeOpenFolder,
          ),
      ],
    );
  }

  Widget _writeFailed(PinTreeWriteFailed state) {
    final l10n = appLocalizationsOf(context);
    final cubit = context.read<PinTreeCubit>();
    final message = state.walletChanged
        ? l10n.pinTreeWalletChanged
        : state.paymentRefused
            ? l10n.pinTreePaymentRefused
            : state.rateLimited
                ? l10n.pinTreeRateLimited
                : state.reason.message(l10n);
    return ArDriveStandardModalNew(
      title: l10n.pinTreeStopped,
      content: _body([
        _text(message),
        if (state.posted > 0) ...[
          const SizedBox(height: ArDriveSpacing.xs),
          _text(
            state.canRetry
                ? l10n.pinTreePartsSaved(state.posted, state.total)
                : l10n.pinTreePartsSavedOnly(state.posted, state.total),
            low: true,
          ),
        ],
      ]),
      actions: [
        // Part written: closing leaves it so; Try again finishes it.
        ModalAction.dismiss(
          action: state.posted == 0 ? cubit.cancel : _close,
          title: l10n.close,
        ),
        // Credits bought here keep the dialog, and what's left of the copy,
        // open: once they land, the rest is posted.
        if (state.paymentRefused)
          ModalAction.dismiss(
            action: () => showTurboTopupModal(context, onSuccess: cubit.retry),
            title: l10n.addCredits,
          ),
        if (state.canRetry)
          ModalAction(action: cubit.retry, title: l10n.tryAgain),
      ],
    );
  }
}
