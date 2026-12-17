import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive/arns/domain/arns_nameable_item.dart' show arnsHostFor;
import 'package:ardrive/publication/domain/private_app.dart';
import 'package:ardrive/publication/domain/private_app_review.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart'
    show maxAppPaths;
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/publication/presentation/publish/publish_cubit.dart';
import 'package:ardrive/publication/presentation/publish/publish_look_step.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';

/// The private app's part of the publish dialog (docs/PUBLICATIONS.md,
/// "Private apps"): what is served, how people open it, what the review
/// says of its files, and what blocks it. The look, the images and the names
/// are the page's own.

/// The app's own settings, in the look: its folder and index, and how people
/// open it.
class PublishAppSettings extends StatelessWidget {
  const PublishAppSettings({super.key});

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final cubit = context.read<PublishCubit>();
    final state = context.watch<PublishCubit>().state;

    Widget hint(String text, {Color? color}) => Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(text,
              style: typography.paragraphSmall(color: color ?? colors.textLow)),
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // The release's loader is not this build's: said before anything is
        // asked, and Next waits.
        if (state.appProblem != null) ...[
          ArDriveNotice(
            type: ArDriveNoticeType.error,
            message: state.appProblem!,
          ),
          const SizedBox(height: ArDriveSpacing.md),
        ],
        Text(strings.deploymentFolder,
            style: typography.paragraphNormal(
                color: colors.textHigh, fontWeight: ArFontWeight.semiBold)),
        const SizedBox(height: 4),
        Text(cubit.scopeName,
            style: typography.paragraphNormal(color: colors.textMid)),
        const SizedBox(height: ArDriveSpacing.md),
        ArDriveTextFieldNew(
          label: strings.publishAppIndexLabel,
          initialValue: state.appIndex,
          autocorrect: false,
          onChanged: cubit.setAppIndex,
        ),
        hint(strings.publishAppIndexHint),
        const SizedBox(height: ArDriveSpacing.sm),
        ArDriveCheckBox(
          title: strings.publishAppSinglePage,
          checked: state.appSinglePage,
          onChange: cubit.setAppSinglePage,
          titleStyle: typography.paragraphNormal(color: colors.textHigh),
        ),
        hint(strings.publishAppSinglePageHint),
        const SizedBox(height: ArDriveSpacing.lg),
        Text(strings.publishAppOpensHeading,
            style: typography.paragraphNormal(
                color: colors.textHigh, fontWeight: ArFontWeight.semiBold)),
        const SizedBox(height: ArDriveSpacing.xs),
        if (state.hasPassword)
          // A password is never changed or removed: there is no choice left.
          Text(strings.publishAppPasswordExisting,
              style: typography.paragraphNormal(color: colors.textMid))
        else ...[
          ArDriveSegmentedControl<AppOpensWith>(
            expand: true,
            selected: state.appOpens,
            onSelected: cubit.setAppOpens,
            segments: [
              ArDriveSegment(
                  value: AppOpensWith.link, label: strings.publishAppOpenLink),
              ArDriveSegment(
                  value: AppOpensWith.password,
                  label: strings.publishAppOpenPassword),
            ],
          ),
          hint(state.appOpens == AppOpensWith.link
              ? strings.publishAppOpenLinkHint
              : state.isUpdate && !state.hasNewKey
                  // The link it was published with still opens it.
                  ? strings.publishAppOpenPasswordUpdateHint
                  : strings.publishAppOpenPasswordHint),
          if (state.appOpens == AppOpensWith.password) ...[
            const SizedBox(height: ArDriveSpacing.sm),
            const PublishPasswordField(required: true),
          ],
        ],
        const SizedBox(height: ArDriveSpacing.sm),
        hint(strings.publishAppKeepsAccess, color: colors.textMid),
      ],
    );
  }
}

/// A path list, cut at [appReviewListLimit] with "and N more".
List<Widget> _pathLines(
  BuildContext context,
  AppLocalizations strings,
  List<String> paths,
) {
  final typography = ArDriveTypographyNew.of(context);
  final colors = ArDriveTheme.of(context).themeData.colorTokens;
  final shown = paths.take(appReviewListLimit).toList();
  return [
    for (final path in shown)
      Padding(
        padding: const EdgeInsets.only(top: ArDriveSpacing.xxs),
        child: Text('• $path',
            style: typography.paragraphNormal(color: colors.textMid)),
      ),
    if (paths.length > shown.length)
      Padding(
        padding: const EdgeInsets.only(top: ArDriveSpacing.xxs),
        child: Text(strings.publishAppAndMore(paths.length - shown.length),
            style: typography.paragraphNormal(color: colors.textMid)),
      ),
  ];
}

/// What stops an app, in words: one paragraph for each blocker, with the files
/// it names under it.
class PublishAppBlocked extends StatelessWidget {
  const PublishAppBlocked({super.key, required this.review});

  final PrivateAppReview review;

  /// The sentence for [blocker], and whether its files are listed under it.
  @visibleForTesting
  static (String, bool) messageOf(
    AppLocalizations strings,
    AppBlocker blocker,
    PrivateAppReport report,
  ) {
    final path = blocker.paths.isEmpty ? '' : blocker.paths.first;
    return switch (blocker.kind) {
      AppBlockerKind.noIndex => (
          report.leftOut.pending.contains(path)
              ? strings.publishAppBlockIndexPending(path)
              : strings.publishAppBlockNoIndex(path),
          false
        ),
      AppBlockerKind.fallbackMissing => (
          strings.publishAppBlockNoIndex(path),
          false
        ),
      AppBlockerKind.tooManyFiles => (
          strings.publishAppBlockTooMany(maxAppPaths, blocker.count ?? 0),
          false
        ),
      AppBlockerKind.pathCollision => (strings.publishAppBlockCollision, true),
      AppBlockerKind.unservablePath => (
          strings.publishAppBlockUnservable,
          true
        ),
      AppBlockerKind.notIndexedYet => (
          strings.publishAppBlockNotIndexed(blocker.count ?? 0),
          true
        ),
      AppBlockerKind.unsupportedCipher => (strings.publishAppBlockCipher, true),
      AppBlockerKind.noKey => (strings.publishAppBlockNoKey, true),
      AppBlockerKind.ctrType => (strings.publishAppBlockCtrType, true),
      AppBlockerKind.ctrIndex => (strings.publishAppBlockCtrIndex, true),
      AppBlockerKind.unknownEncoding => (strings.publishAppBlockEncoding, true),
      AppBlockerKind.gzipOnCtr => (strings.publishAppBlockGzip, true),
      AppBlockerKind.gzipTooLarge => (strings.publishAppBlockGzip, true),
      AppBlockerKind.storedSizeMismatch => (
          strings.publishAppBlockStoredSize,
          true
        ),
      AppBlockerKind.newerPending => (
          strings.publishAppBlockNewerPending(
              blocker.count ?? blocker.paths.length),
          true
        ),
      AppBlockerKind.pendingFiles => (
          strings.publishAppBlockPending(blocker.count ?? blocker.paths.length),
          true
        ),
    };
  }

  /// A fallback that is the index says nothing more than a missing index.
  static List<AppBlocker> _distinct(List<AppBlocker> blockers) {
    final noIndex = {
      for (final b in blockers)
        if (b.kind == AppBlockerKind.noIndex) ...b.paths,
    };
    // Compressed files that can't be opened say one thing, whichever way
    // they can't: upload them again without compression.
    final gzip = [
      for (final b in blockers)
        if (b.kind == AppBlockerKind.gzipOnCtr ||
            b.kind == AppBlockerKind.gzipTooLarge)
          ...b.paths,
    ];
    return [
      for (final b in blockers)
        if (b.kind == AppBlockerKind.gzipTooLarge)
          ...const <AppBlocker>[]
        else if (b.kind == AppBlockerKind.gzipOnCtr)
          AppBlocker(AppBlockerKind.gzipOnCtr, paths: [...gzip]..sort())
        else if (!(b.kind == AppBlockerKind.fallbackMissing &&
            b.paths.every(noIndex.contains)))
          b,
      // Only too-large ones: no ctr blocker carried them.
      if (blockers.every((b) => b.kind != AppBlockerKind.gzipOnCtr) &&
          gzip.isNotEmpty)
        AppBlocker(AppBlockerKind.gzipTooLarge, paths: [...gzip]..sort()),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final blocker in _distinct(review.report.blockers))
          Padding(
            padding: const EdgeInsets.only(bottom: ArDriveSpacing.sm),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(messageOf(strings, blocker, review.report).$1,
                    style: typography.paragraphNormal(color: colors.textHigh)),
                if (messageOf(strings, blocker, review.report).$2)
                  ..._pathLines(context, strings, blocker.paths),
              ],
            ),
          ),
      ],
    );
  }
}

/// The app's review: what is published, how it opens, what is left out and
/// what won't open, before anything is paid for.
class PublishAppReview extends StatelessWidget {
  const PublishAppReview({
    super.key,
    required this.state,
    required this.scopeName,
    this.names,
  });

  final PublishState state;
  final String scopeName;

  /// The names that follow the app to its new version, on an update.
  final ArNSFlowNameCubit? names;

  String _link(AppLocalizations strings) {
    if (!state.isUpdate) return strings.publishReviewNewLink;
    if (state.hasNewKey) return strings.publishReviewNewKeyLink;
    final moving = names?.state.moving ?? const <ArNSNameRecord>[];
    if (moving.isEmpty) return strings.publishReviewUpdateLink;
    if (moving.length == 1) {
      return strings
          .publishReviewUpdateLinkName(arnsHostFor(moving.single.literalName));
    }
    return strings.publishReviewUpdateLinkNames(moving.length);
  }

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final review = state.appReview;
    final report = review?.report;
    final leftOut = report?.leftOut;
    final leftOutLines = [
      if (leftOut != null && leftOut.hidden.isNotEmpty)
        strings.publishAppLeftOutHidden(leftOut.hidden.length),
      if (leftOut != null && leftOut.pending.isNotEmpty)
        strings.publishAppLeftOutPending(leftOut.pending.length),
      if (leftOut != null && leftOut.failed.isNotEmpty)
        strings.publishLeftOutFailed(leftOut.failed.length),
      if (leftOut != null && leftOut.ctrType.isNotEmpty)
        strings.publishAppLeftOutCtr(leftOut.ctrType.length),
    ];
    final opensWith =
        state.hasPassword || state.appOpens == AppOpensWith.password
            ? strings.publishAppOpenPassword
            : strings.publishAppOpenLink;

    Widget row(String label, String value) => Padding(
          padding: const EdgeInsets.symmetric(vertical: ArDriveSpacing.xxs),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 96,
                child: Text(label,
                    style: typography.paragraphNormal(color: colors.textMid)),
              ),
              Expanded(
                child: Text(value,
                    style: typography.paragraphNormal(
                        color: colors.textHigh,
                        fontWeight: ArFontWeight.semiBold)),
              ),
            ],
          ),
        );

    Widget bullets(String heading, List<String> lines) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: ArDriveSpacing.md),
            Text(heading,
                style: typography.paragraphNormal(
                    color: colors.textHigh, fontWeight: ArFontWeight.semiBold)),
            for (final line in lines)
              Padding(
                padding: const EdgeInsets.only(top: ArDriveSpacing.xxs),
                child: Text('• $line',
                    style: typography.paragraphNormal(color: colors.textMid)),
              ),
          ],
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(ArDriveSpacing.sm),
          decoration: BoxDecoration(
            color: colors.containerL1,
            borderRadius: BorderRadius.circular(ArDriveRadius.md),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              row(
                strings.publishReviewWhat,
                report == null
                    ? scopeName
                    : '$scopeName $arDriveSeparator '
                        '${strings.publishFileCount(report.fileCount)}',
              ),
              row(
                strings.publishTitleLabel,
                state.title.trim().isEmpty
                    ? strings.publicationPrivateApp
                    : state.title.trim(),
              ),
              row(strings.publishAppReviewIndex, review?.index ?? ''),
              row(strings.publishAppReviewOpens, opensWith),
              row(strings.publishReviewLink, _link(strings)),
            ],
          ),
        ),
        if (state.appAddsPassword) ...[
          const SizedBox(height: ArDriveSpacing.md),
          Text(strings.publishAppEarlierLink,
              style: typography.paragraphNormal(color: colors.textMid)),
        ],
        if (review != null && review.compressed > 0) ...[
          const SizedBox(height: ArDriveSpacing.md),
          Text(strings.publishAppCompressed(review.compressed),
              style: typography.paragraphNormal(color: colors.textMid)),
        ],
        if (leftOutLines.isNotEmpty)
          bullets(strings.publishLeftOut, leftOutLines),
        if (report != null && report.shadowed.isNotEmpty) ...[
          const SizedBox(height: ArDriveSpacing.md),
          Text(strings.publishAppShadowed(report.shadowed.length),
              style: typography.paragraphNormal(color: colors.textMid)),
          ..._pathLines(context, strings, report.shadowed),
        ],
        if (review != null && review.shipsWorker) ...[
          const SizedBox(height: ArDriveSpacing.md),
          Text(strings.publishAppWorkerNote,
              style: typography.paragraphNormal(color: colors.textMid)),
        ],
        if (report != null && report.earlierUsed.isNotEmpty) ...[
          const SizedBox(height: ArDriveSpacing.md),
          Text(
              strings.publishAppEarlierUsed([
                ...report.earlierUsed.take(appReviewListLimit),
                if (report.earlierUsed.length > appReviewListLimit)
                  strings.publishAppAndMore(
                      report.earlierUsed.length - appReviewListLimit),
              ].join(', ')),
              style: typography.paragraphNormal(color: colors.textMid)),
        ],
        if (report != null && report.slowLarge.isNotEmpty) ...[
          const SizedBox(height: ArDriveSpacing.md),
          Text(strings.publishAppSlowLarge,
              style: typography.paragraphNormal(color: colors.textMid)),
          ..._pathLines(context, strings, report.slowLarge),
        ],
        if (report != null && report.isLarge) ...[
          const SizedBox(height: ArDriveSpacing.md),
          Text(strings.publishAppLarge(report.fileCount),
              style: typography.paragraphNormal(color: colors.textMid)),
        ],
        const SizedBox(height: ArDriveSpacing.md),
        Text(strings.publishReviewPrivateApp,
            style: typography.paragraphSmall(color: colors.textMid)),
      ],
    );
  }
}

/// Publish to web on a private folder: a page that shows its files, or an
/// app that serves it as a website. A folder can hold both, and each that
/// exists says so: choosing it opens it to update. True for an app, null when
/// cancelled.
Future<bool?> showPublishKindChoice(
  BuildContext context, {
  bool pageExists = false,
  bool appExists = false,
}) =>
    showArDriveDialogWithBuilder<bool>(
      context,
      builder: (_) =>
          PublishKindChoice(pageExists: pageExists, appExists: appExists),
    );

class PublishKindChoice extends StatefulWidget {
  const PublishKindChoice({
    super.key,
    this.pageExists = false,
    this.appExists = false,
  });

  final bool pageExists;
  final bool appExists;

  @override
  State<PublishKindChoice> createState() => _PublishKindChoiceState();
}

class _PublishKindChoiceState extends State<PublishKindChoice> {
  bool _app = false;

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final exists = _app ? widget.appExists : widget.pageExists;
    return ArDriveStandardModalNew(
      title: strings.publishToWeb,
      width: kMediumDialogWidth,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ArDriveSegmentedControl<bool>(
            expand: true,
            selected: _app,
            onSelected: (value) => setState(() => _app = value),
            segments: [
              ArDriveSegment(value: false, label: strings.publishKindPage),
              ArDriveSegment(value: true, label: strings.publishKindApp),
            ],
          ),
          const SizedBox(height: ArDriveSpacing.xs),
          Text(
            // What is published already is said, so Next reads as opening it.
            exists
                ? strings.publishedToWeb
                : _app
                    ? strings.publishKindAppHint
                    : strings.publishKindPageHint,
            style: typography.paragraphNormal(color: colors.textMid),
          ),
        ],
      ),
      actions: [
        ModalAction.close(
          title: strings.cancel,
          action: () => Navigator.of(context).pop(),
        ),
        ModalAction(
          title: strings.next,
          action: () => Navigator.of(context).pop(_app),
        ),
      ],
    );
  }
}
