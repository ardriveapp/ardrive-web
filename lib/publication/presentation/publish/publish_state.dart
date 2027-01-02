part of 'publish_cubit.dart';

/// Where the publish dialog is (docs/PUBLICATIONS.md, "The publish dialog").
enum PublishStage {
  loading,

  /// Something stops publishing; [PublishState.blocked] says what.
  blocked,

  /// A file's first step: a file page, or the file itself.
  how,

  /// The file itself: its link, and a name for it.
  itself,

  look,

  /// Working out the snapshot and the cost, on the way to [review].
  pricing,

  /// Syncing the drive, from [blocked] by a sync, to check it again after.
  syncing,
  review,
  publishing,
  failed,
  done,
}

/// Why a scope cannot be published right now.
enum PublishBlock {
  /// The drive is syncing, or has not been fully read on this device: the
  /// sentence is the sync check's own.
  sync,
  pendingUploads,
  hiddenFolder,
  hiddenFile,

  /// A file whose upload failed.
  failedUpload,
  empty,

  /// The release new pages run can't open this kind of page, or any page.
  needsRelease,

  /// A private drive this session can't open: its page needs the drive key.
  locked,

  /// A private app's files can't be published as they are:
  /// [PublishState.appReview] says which and where.
  appFiles,

  /// The release could not be read, or a new snapshot was refused: the
  /// sentence says which.
  other,
}

/// A picked image: its preview and the page files it makes, or the files an
/// earlier version uploaded.
class PickedImage extends Equatable {
  const PickedImage(
      {required this.preview, required this.image, this.isSmall = false});

  /// Null when an earlier version's image could not be read back: it is
  /// still published as it was.
  final ui.Image? preview;
  final PublicationImage image;

  /// Smaller than it is shown, so it will look soft.
  final bool isSmall;

  @override
  List<Object?> get props => [preview, image, isSmall];
}

/// A licence for the whole publication.
class PublicationLicence extends Equatable {
  const PublicationLicence(this.meta, [this.params = const {}]);

  final LicenseMeta meta;

  /// A UDL's parameters, as its tags name them.
  final Map<String, String> params;

  Map<String, Object> toJson() => {
        'name': meta.name,
        'shortName': meta.shortName,
        'definitionTxId': meta.licenseDefinitionTxId,
        if (params.isNotEmpty) 'params': params,
      };

  @override
  List<Object?> get props => [meta, params];
}

/// How a file is published (docs/PUBLICATIONS.md, "File pages").
enum FilePublishHow {
  /// Its share page, published as a page of its own.
  page,

  /// Its own data, at a link and under a name.
  itself,
}

/// How people open a private app (docs/PUBLICATIONS.md, "Private apps").
enum AppOpensWith {
  /// The link carries the key: anyone with the link can open it.
  link,

  /// The link is safe to post and people also need the password.
  password,
}

/// Whether the release a new page runs opens file pages.
enum FilePageAvailability { checking, available, needsRelease, unknown }

class PublishState extends Equatable {
  const PublishState({
    required this.stage,
    this.blocked,
    this.blockedReason = '',
    this.pendingChanges = 0,
    this.summary,
    this.title = '',
    this.description = '',
    this.ownerName = '',
    this.defaultView = ExplorerViewMode.list,
    this.keywords = const [],
    this.licence,
    this.icon,
    this.cover,
    this.social,
    this.iconTint,
    this.reusesSnapshot = false,
    this.cost,
    this.method = UploadMethod.turbo,
    this.step,
    this.failure = '',
    this.paidTxId,
    this.canRetry = true,
    this.link,
    this.isUpdate = false,
    this.imageError,
    this.choosingSlot,
    this.names,
    this.naming = const [],
    this.namingStarted = false,
    this.how = FilePublishHow.page,
    this.filePages = FilePageAvailability.checking,
    this.isPrivatePage = false,
    this.password = '',
    this.hasPassword = false,
    this.hasNewKey = false,
    this.hadPassword = false,
    this.weakPasswordAccepted = false,
    this.imageProcessing = false,
    this.checkingWallet = false,
    this.isApp = false,
    this.appIndex = defaultAppIndex,
    this.appSinglePage = true,
    this.appOpens = AppOpensWith.link,
    this.appReview,
    this.ownerLink,
    this.indexFailed = false,
    this.appProblem,
  });

  /// A private drive or folder page, or a private app (publication.json
  /// version 3).
  final bool isPrivatePage;

  /// A private app: [isPrivatePage] too. A folder served as a website.
  final bool isApp;

  /// The file served at the app's `/`, as a path from its folder.
  final String appIndex;

  /// Whether a path the app does not have opens its index, as a single-page
  /// app needs.
  final bool appSinglePage;
  final AppOpensWith appOpens;

  /// What the last check of the app's files found: what blocks it, what is
  /// left out, what is shadowed. Null before the review.
  final PrivateAppReview? appReview;

  /// The app's link as its owner opens it, with the key: [link] is the one
  /// to share, which holds no key when the app opens with a password.
  final String? ownerLink;

  /// The app was published but its first page did not open when read back
  /// with its key.
  final bool indexFailed;

  /// Why this release's loader can't be used for an app: said on the look,
  /// where Next waits, so the review is never reached.
  final String? appProblem;

  /// The password a private page gets with this version, if any. Empty for
  /// none.
  final String password;

  /// Whether the published private page has a password already, which can't
  /// be changed or removed.
  final bool hasPassword;

  /// An update that gives the page a new key, since its drive's password
  /// changed after the published version was made: links to earlier versions
  /// don't open this one, and it starts with no password.
  final bool hasNewKey;

  /// Whether the version [hasNewKey] replaces had a password, which has to
  /// be set again: the app doesn't know it.
  final bool hadPassword;

  /// Whether the owner confirmed they want [password] although it is weak.
  /// Typing again asks again.
  final bool weakPasswordAccepted;

  /// A new password that can be guessed: anyone can try passwords against a
  /// page offline, for ever, and it can never be changed.
  bool get passwordIsWeak =>
      isPrivatePage &&
      (!isApp || appOpens == AppOpensWith.password) &&
      !hasPassword &&
      password.isNotEmpty &&
      assessNewPassword(password).index < PasswordStrength.fair.index;

  /// A new password with a character that Unicode 15.1 did not assign: a
  /// newer platform may normalise it differently from an older one, so the
  /// same password would make different keys. Refused.
  bool get passwordHasUnsupportedCharacters =>
      isPrivatePage &&
      (!isApp || appOpens == AppOpensWith.password) &&
      !hasPassword &&
      !isAssignedInUnicode151(password);

  final PublishStage stage;

  /// A file's choice on [PublishStage.how].
  final FilePublishHow how;
  final FilePageAvailability filePages;

  /// Whether Next on [PublishStage.how] can go on.
  bool get howIsReady =>
      how == FilePublishHow.itself ||
      filePages == FilePageAvailability.available;

  /// The names after publishing, when the name step had work.
  final ArNSFlowOutcome? names;

  /// The names a running publish points at the page, its last step; empty
  /// when it has none.
  final List<String> naming;

  /// Whether that last step has begun: the page is up and the names are
  /// being changed, which may wait on the ArNS wallet.
  final bool namingStarted;
  final PublishBlock? blocked;
  final String blockedReason;

  /// How many items wait on Arweave, when blocked by
  /// [PublishBlock.pendingUploads].
  final int pendingChanges;
  final PublicationSummary? summary;

  final String title;
  final String description;
  final String ownerName;

  /// How visitors first see the page: the owner's choice, which starts at the
  /// gallery when the folder is mostly photos and videos.
  final ExplorerViewMode defaultView;
  final List<String> keywords;
  final PublicationLicence? licence;
  final PickedImage? icon;
  final PickedImage? cover;

  /// The owner's own card; null for the generated one.
  final PickedImage? social;
  final Color? iconTint;

  final bool reusesSnapshot;
  final DriveStatePublishCost? cost;
  final UploadMethod method;

  final PublicationStep? step;
  final String failure;

  /// A transaction that reached the network before a failure.
  final String? paidTxId;

  /// Whether Try again can finish the job without paying twice.
  final bool canRetry;

  /// The publication's link, once published.
  final String? link;

  /// An update of an existing publication.
  final bool isUpdate;

  /// Why the last picked image was not used, for the field that picked it.
  final ({
    PublicationImageSlot slot,
    PublicationImageProblem problem
  })? imageError;

  /// The image field choosing a picture from the drive, in place of the
  /// look, until one is picked or Back.
  final PublicationImageSlot? choosingSlot;

  /// A picked image is still being cropped: Next waits for it, so what is
  /// priced is what the look shows.
  final bool imageProcessing;

  /// Publish was pressed and the wallet is being checked: the review holds
  /// its payment choice, and Publish is busy.
  final bool checkingWallet;

  /// A private page may have no title: it shows "Private page".
  bool get titleIsValid => isPrivatePage || title.trim().isNotEmpty;

  /// Whether Next on the look can go on: a valid title, and a weak password
  /// only once the owner confirmed it.
  bool get lookIsReady =>
      titleIsValid &&
      !passwordHasUnsupportedCharacters &&
      (!passwordIsWeak || weakPasswordAccepted) &&
      (!isApp ||
          (appIndex.trim().isNotEmpty &&
              appPasswordIsSet &&
              appProblem == null));

  /// An update that gives an app published with a link a password: the link
  /// it was published with still opens it, without the password.
  bool get appAddsPassword =>
      isApp &&
      isUpdate &&
      // A new key: the earlier link doesn't open this version.
      !hasNewKey &&
      !hasPassword &&
      appOpens == AppOpensWith.password &&
      password.isNotEmpty;

  /// An app that opens with a password has one, or had one already.
  bool get appPasswordIsSet =>
      appOpens != AppOpensWith.password || hasPassword || password.isNotEmpty;

  bool get canPublish => cost != null && cost!.canPayWith(method);

  PublishState copyWith({
    PublishStage? stage,
    PublishBlock? blocked,
    String? blockedReason,
    int? pendingChanges,
    PublicationSummary? summary,
    String? title,
    String? description,
    String? ownerName,
    ExplorerViewMode? defaultView,
    List<String>? keywords,
    PublicationLicence? Function()? licence,
    PickedImage? Function()? icon,
    PickedImage? Function()? cover,
    PickedImage? Function()? social,
    Color? Function()? iconTint,
    bool? reusesSnapshot,
    DriveStatePublishCost? cost,
    bool clearCost = false,
    UploadMethod? method,
    PublicationStep? step,
    String? failure,
    String? Function()? paidTxId,
    bool? canRetry,
    String? link,
    bool? isUpdate,
    ({PublicationImageSlot slot, PublicationImageProblem problem})? Function()?
        imageError,
    PublicationImageSlot? Function()? choosingSlot,
    ArNSFlowOutcome? names,
    List<String>? naming,
    bool? namingStarted,
    FilePublishHow? how,
    FilePageAvailability? filePages,
    bool? isPrivatePage,
    String? password,
    bool? hasPassword,
    bool? hasNewKey,
    bool? hadPassword,
    bool? weakPasswordAccepted,
    bool? imageProcessing,
    bool? checkingWallet,
    bool? isApp,
    String? appIndex,
    bool? appSinglePage,
    AppOpensWith? appOpens,
    PrivateAppReview? Function()? appReview,
    String? ownerLink,
    bool? indexFailed,
    String? appProblem,
  }) =>
      PublishState(
        stage: stage ?? this.stage,
        blocked: blocked ?? this.blocked,
        blockedReason: blockedReason ?? this.blockedReason,
        pendingChanges: pendingChanges ?? this.pendingChanges,
        summary: summary ?? this.summary,
        title: title ?? this.title,
        description: description ?? this.description,
        ownerName: ownerName ?? this.ownerName,
        defaultView: defaultView ?? this.defaultView,
        keywords: keywords ?? this.keywords,
        licence: licence != null ? licence() : this.licence,
        icon: icon != null ? icon() : this.icon,
        cover: cover != null ? cover() : this.cover,
        social: social != null ? social() : this.social,
        iconTint: iconTint != null ? iconTint() : this.iconTint,
        reusesSnapshot: reusesSnapshot ?? this.reusesSnapshot,
        cost: clearCost ? null : (cost ?? this.cost),
        method: method ?? this.method,
        step: step ?? this.step,
        failure: failure ?? this.failure,
        paidTxId: paidTxId != null ? paidTxId() : this.paidTxId,
        canRetry: canRetry ?? this.canRetry,
        link: link ?? this.link,
        isUpdate: isUpdate ?? this.isUpdate,
        imageError: imageError != null ? imageError() : this.imageError,
        choosingSlot: choosingSlot != null ? choosingSlot() : this.choosingSlot,
        names: names ?? this.names,
        naming: naming ?? this.naming,
        namingStarted: namingStarted ?? this.namingStarted,
        how: how ?? this.how,
        filePages: filePages ?? this.filePages,
        isPrivatePage: isPrivatePage ?? this.isPrivatePage,
        password: password ?? this.password,
        hasPassword: hasPassword ?? this.hasPassword,
        hasNewKey: hasNewKey ?? this.hasNewKey,
        hadPassword: hadPassword ?? this.hadPassword,
        weakPasswordAccepted: weakPasswordAccepted ?? this.weakPasswordAccepted,
        imageProcessing: imageProcessing ?? this.imageProcessing,
        checkingWallet: checkingWallet ?? this.checkingWallet,
        isApp: isApp ?? this.isApp,
        appIndex: appIndex ?? this.appIndex,
        appSinglePage: appSinglePage ?? this.appSinglePage,
        appOpens: appOpens ?? this.appOpens,
        appReview: appReview != null ? appReview() : this.appReview,
        ownerLink: ownerLink ?? this.ownerLink,
        indexFailed: indexFailed ?? this.indexFailed,
        appProblem: appProblem ?? this.appProblem,
      );

  @override
  List<Object?> get props => [
        stage,
        blocked,
        blockedReason,
        pendingChanges,
        summary,
        title,
        description,
        ownerName,
        defaultView,
        keywords,
        licence,
        icon,
        cover,
        social,
        iconTint,
        reusesSnapshot,
        cost,
        method,
        step,
        failure,
        paidTxId,
        canRetry,
        link,
        isUpdate,
        imageError,
        choosingSlot,
        names,
        naming,
        namingStarted,
        how,
        filePages,
        isPrivatePage,
        password,
        hasPassword,
        hasNewKey,
        hadPassword,
        weakPasswordAccepted,
        imageProcessing,
        checkingWallet,
        isApp,
        appIndex,
        appSinglePage,
        appOpens,
        appReview,
        ownerLink,
        indexFailed,
        appProblem,
      ];
}

/// Which image field.
enum PublicationImageSlot { icon, cover, social }
