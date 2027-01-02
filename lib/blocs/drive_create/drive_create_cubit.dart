import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/authentication/password/new_password.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart'
    show DrivePrivacy;
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/entities/drive_entity.dart';
import 'package:ardrive/entities/drive_signature_type.dart';
import 'package:ardrive/entities/folder_entity.dart';
import 'package:ardrive/locked_drives/data/sign_in_password_proof_store.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/arconnect/arconnect_prompt.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:reactive_forms/reactive_forms.dart';

part 'drive_create_state.dart';

/// What a new private drive asks of the user for its key. See
/// [DriveCreateCubit.drivePasswordAsk].
enum DrivePasswordAsk {
  /// Set the drive password: the user has none yet, and no private drive.
  set,

  /// Enter the drive password they have, checked by opening one of their
  /// private drives.
  enter,
}

/// Whether Create drive offers to change the password the account signed in
/// with before its first private drive takes it. See
/// [DriveCreateCubit.signInPasswordOffer].
enum SignInPasswordOffer {
  /// Not known yet: Arweave and the saved profile are being asked. Nothing is
  /// offered until they answer.
  checking,

  /// "Use it" or "Choose a new one".
  offered,
}

/// How [DriveCreateCubit.replaceSignInPassword] went.
enum SignInPasswordReplacement {
  /// The new password is the sign-in password now.
  replaced,

  /// It couldn't be saved; the old one still signs in.
  failed,

  /// No longer offered (a private drive of theirs turned up); nothing
  /// changed.
  withdrawn,
}

class DriveCreateCubit extends Cubit<DriveCreateState> {
  final form = FormGroup({
    'privacy': FormControl<String>(
        value: DrivePrivacyTag.private, validators: [Validators.required]),
  });

  final ArweaveService _arweave;
  final TurboUploadService _turboUploadService;
  final DriveDao _driveDao;
  final ProfileCubit _profileCubit;
  final DrivesCubit _drivesCubit;
  final DriveUnlocker? _driveUnlocker;
  final bool _argon2idDriveKeys;
  final SignInPasswordProofStore _proofStore;
  final ArDriveAuth? _arDriveAuth;
  final DrivePrivacy privacy;

  DriveCreateCubit({
    required ArweaveService arweave,
    required TurboUploadService turboUploadService,
    required DriveDao driveDao,
    required ProfileCubit profileCubit,
    required DrivesCubit drivesCubit,
    this.privacy = DrivePrivacy.private,

    /// Where it learns whether the sign-in password was proven, and checks a
    /// drive password. The first drive of a new account passes none: that
    /// account has just chosen its password, and has no private drive for it
    /// to have failed on.
    DriveUnlocker? driveUnlocker,
    SignInPasswordProofStore? proofStore,

    /// Changes the sign-in password when the user chooses a new one for
    /// their first private drive ([signInPasswordOffer]). Without it nothing
    /// is offered.
    ArDriveAuth? arDriveAuth,

    /// Whether a new private drive gets the `argon2id-v1` key
    /// ([AppConfig.argon2idDriveKeys]).
    bool argon2idDriveKeys = false,
  })  : _driveUnlocker = driveUnlocker,
        _argon2idDriveKeys = argon2idDriveKeys,
        _arDriveAuth = arDriveAuth,
        _proofStore = proofStore ?? SignInPasswordProofStore(),
        _arweave = arweave,
        _turboUploadService = turboUploadService,
        _driveDao = driveDao,
        _profileCubit = profileCubit,
        _drivesCubit = drivesCubit,
        super(DriveCreateInitial(privacy: privacy)) {
    form.control('privacy').value = privacy.name;
  }

  /// Whether a new private drive needs a drive password from the user, and
  /// which kind. Null when the session already has the password a new private
  /// drive's key is made from.
  ///
  /// One drive password protects all of a user's private drives (the 3.0
  /// password design).
  /// - A keyfile, recovery phrase or generated account signed in with it, so
  ///   nothing is asked, unless that password opened none of their private
  ///   drives at sign-in and they continued anyway: it may be a typo, so the
  ///   drive password is asked for and checked by opening one of their
  ///   drives ([DrivePasswordAsk.enter]).
  /// - An account that signed in with a browser wallet (Wander, Phantom,
  ///   Solflare, a new MetaMask account, or any MetaMask account after a
  ///   reload) typed no password. With no private drive yet it sets one
  ///   ([DrivePasswordAsk.set], under the new-account rules). With private
  ///   drives it enters theirs, checked the same way.
  ///
  /// Once set or checked, the rest of the session uses it: never a choice
  /// per drive.
  DrivePasswordAsk? get drivePasswordAsk {
    final profile = _profileCubit.state;
    final session = _driveUnlocker?.session;

    if (state.privacy != DrivePrivacy.private ||
        profile is! ProfileLoggedIn ||
        session == null) {
      return null;
    }

    final address = profile.user.walletAddress;
    if (session.newDrivePassword(address) != null) return null;

    final noSignInPassword = profile.user.password.isEmpty;
    if (!noSignInPassword && session.signInPasswordProven(address) != false) {
      return null;
    }

    return noSignInPassword && !_hasPrivateDrives(address)
        ? DrivePasswordAsk.set
        : DrivePasswordAsk.enter;
  }

  /// Whether a new private drive needs a drive password typed or set; see
  /// [drivePasswordAsk].
  bool get needsDrivePassword => drivePasswordAsk != null;

  /// Whether [address] has a private drive: one listed, or one locked, or
  /// one the network check found ([confirmDrivePasswordAsk]). A drive list
  /// that hasn't loaded counts as having one, so a password is checked rather
  /// than set over drives not seen yet.
  bool _hasPrivateDrives(String address) {
    if (_privateDrivesOnChain == true) return true;
    final drives = _drivesCubit.state;
    if (drives is! DrivesLoadSuccess) return true;
    return drives.userDrives.any((d) => d.isPrivate) ||
        drives.lockedDrives.isNotEmpty ||
        (_driveUnlocker?.session.currentLockedDrives
                .any((drive) => drive.ownerAddress == address) ??
            false);
  }

  /// What Arweave said about the user's private drives: true when it has
  /// one, false when it has none, null until asked or when it couldn't
  /// answer.
  bool? _privateDrivesOnChain;

  /// [drivePasswordAsk], checked against Arweave before a drive password is
  /// *set*: a local list can be empty because the drives haven't synced or
  /// discovery failed, and a password set then would split the user's
  /// drives across two passwords. Arweave having a private drive of theirs,
  /// or not answering, makes it [DrivePasswordAsk.enter].
  Future<DrivePasswordAsk?> confirmDrivePasswordAsk() async {
    final ask = drivePasswordAsk;
    if (ask != DrivePasswordAsk.set) return ask;

    final profile = _profileCubit.state as ProfileLoggedIn;
    try {
      final first = await _arweave.getFirstPrivateDriveTx(
        profile.user.wallet,
        maxRetries: unlockMaxRetries,
      );
      _privateDrivesOnChain = first != null;
    } catch (e) {
      logger.w('Could not check for private drives on Arweave: $e');
      // Unknown: never set a password over drives that may exist.
      _privateDrivesOnChain = true;
    }
    return drivePasswordAsk;
  }

  /// Whether to offer changing the sign-in password before the account's
  /// first private drive is made with it: a password typed at sign-in may
  /// have been a throwaway, and once a drive is made with it, it is that
  /// drive's password for good. Null when nothing is offered.
  ///
  /// Offered only when all of these are known:
  /// - the drive is private, and the account signed in with a password (a
  ///   keyfile, recovery phrase or generated account), which this session
  ///   would make the drive with ([drivePasswordAsk] is null);
  /// - the account has no private drive: none listed or locked here (a list
  ///   that hasn't loaded counts as having one), and Arweave said it has none
  ///   ([checkSignInPasswordOffer]);
  /// - the password can be changed here ([ArDriveAuth.canReplaceSignInPassword]).
  ///
  /// [SignInPasswordOffer.checking] while Arweave and the profile are asked.
  /// Anything unknown, or a failed check, offers nothing.
  SignInPasswordOffer? get signInPasswordOffer {
    final profile = _profileCubit.state;
    if (_arDriveAuth == null ||
        _driveUnlocker == null ||
        _signInPasswordReplacedHere ||
        state.privacy != DrivePrivacy.private ||
        profile is! ProfileLoggedIn ||
        profile.user.password.isEmpty ||
        drivePasswordAsk != null ||
        _hasPrivateDrives(profile.user.walletAddress)) {
      return null;
    }
    if (_privateDrivesOnChain == false && _signInPasswordReplaceable == true) {
      return SignInPasswordOffer.offered;
    }
    return _checkingOffer ? SignInPasswordOffer.checking : null;
  }

  /// The sign-in password was replaced through this cubit: it is the new
  /// one now, so it is not offered again, and Try again makes the drive with
  /// it.
  bool _signInPasswordReplacedHere = false;

  /// Whether the current [submit] replaced the sign-in password, so a drive
  /// that then fails says the password did change
  /// ([DriveCreateFailure.signInPasswordChanged]).
  bool _replacedThisTry = false;

  /// Whether [ArDriveAuth.canReplaceSignInPassword] said yes; null until
  /// asked.
  bool? _signInPasswordReplaceable;
  bool _checkingOffer = false;

  /// Asks Arweave whether the account has a private drive, and the profile
  /// whether its password can be changed here, for [signInPasswordOffer].
  /// Does nothing when the offer is ruled out without asking.
  Future<void> checkSignInPasswordOffer() async {
    final profile = _profileCubit.state;
    final auth = _arDriveAuth;
    if (auth == null ||
        _driveUnlocker == null ||
        _checkingOffer ||
        profile is! ProfileLoggedIn ||
        profile.user.password.isEmpty ||
        drivePasswordAsk != null ||
        _hasPrivateDrives(profile.user.walletAddress)) {
      return;
    }

    _checkingOffer = true;
    try {
      Future<void> onChain() async {
        if (_privateDrivesOnChain != null) return;
        try {
          final first = await _arweave.getFirstPrivateDriveTx(
            profile.user.wallet,
            maxRetries: unlockMaxRetries,
          );
          _privateDrivesOnChain = first != null;
        } catch (e) {
          logger.w('Could not check for private drives on Arweave: $e');
          // Unknown: never offer over drives that may exist.
          _privateDrivesOnChain = true;
        }
      }

      Future<void> replaceable() async {
        try {
          _signInPasswordReplaceable = await auth.canReplaceSignInPassword();
        } catch (e) {
          logger.w('Could not tell if the password can be changed: $e');
          _signInPasswordReplaceable = false;
        }
      }

      await Future.wait([onChain(), replaceable()]);
    } finally {
      _checkingOffer = false;
    }
  }

  /// Says a new password can't be chosen any more (a private drive of theirs
  /// turned up). Nothing is changed or made.
  void refuseNewSignInPassword() => emit(DriveCreateFailure(
        privacy: state.privacy,
        signInPasswordOfferWithdrawn: true,
      ));

  /// Replaces the sign-in password with [newPassword]; null when it couldn't
  /// be (nothing changed then).
  Future<User?> _replace(String newPassword) async {
    try {
      final user = await _arDriveAuth!.replaceSignInPassword(newPassword);
      _signInPasswordReplacedHere = true;
      return user;
    } catch (e, stackTrace) {
      logger.e('Could not change the sign-in password', e, stackTrace);
      return null;
    }
  }

  /// "Choose a new one" outside Create drive (the first upload's dialog):
  /// replaces the sign-in password now, while the dialog that typed it is
  /// still open, so it can say how that went and the browser can save it.
  /// The next [submit] makes the drive with it.
  Future<SignInPasswordReplacement> replaceSignInPassword(
      String newPassword) async {
    if (signInPasswordOffer != SignInPasswordOffer.offered) {
      return SignInPasswordReplacement.withdrawn;
    }
    if (assessNewPassword(newPassword) != PasswordStrength.strong) {
      throw ArgumentError('A strong new password is needed', 'newPassword');
    }
    return await _replace(newPassword) == null
        ? SignInPasswordReplacement.failed
        : SignInPasswordReplacement.replaced;
  }

  /// The password a new private drive's key is made from: the drive password
  /// set or checked this session when there is one and the sign-in password
  /// is absent or unproven, otherwise the sign-in password.
  String _keyPassword(ProfileLoggedIn profile) {
    final address = profile.user.walletAddress;
    final session = _driveUnlocker?.session;
    final drivePassword = session?.newDrivePassword(address);

    // A password change still finishing: the sign-in password becomes the
    // new one once it does, so a new drive is made with that one already.
    final pending = session?.pendingSignInPassword(address);
    if (pending != null) return pending.password;

    // Changed this session: the drives' password now, even if the sign-in
    // password couldn't be replaced to match.
    final changed = session?.changedDrivePassword(address);
    if (changed != null) return changed;

    if (drivePassword != null &&
        (profile.user.password.isEmpty ||
            session!.signInPasswordProven(address) == false)) {
      return drivePassword;
    }
    return profile.user.password;
  }

  /// The user's private drives with rows, oldest first: what a drive password
  /// is checked on when none is locked.
  List<String> get _knownPrivateDriveIds {
    final drives = _drivesCubit.state;
    if (drives is! DrivesLoadSuccess) return const [];
    final private = drives.userDrives.where((d) => d.isPrivate).toList()
      ..sort((a, b) => a.dateCreated.compareTo(b.dateCreated));
    return [for (final drive in private) drive.id];
  }

  void onPrivacyChanged() {
    final privacy = form.control('privacy').value == DrivePrivacy.private.name
        ? DrivePrivacy.private
        : DrivePrivacy.public;
    emit(state.copyWith(privacy: privacy));
  }

  /// Creates the drive.
  ///
  /// - [DrivePasswordAsk.enter]: [drivePassword] is the user's drive
  ///   password. It must open one of their existing private drives first, or
  ///   nothing is created.
  /// - [DrivePasswordAsk.set]: [newDrivePassword] is the drive password just
  ///   set. It must meet the new-account rules; the breach check is the
  ///   dialog's. The rest of the session uses it.
  /// - [SignInPasswordOffer.offered] and "Choose a new one":
  ///   [newSignInPassword] replaces the sign-in password, on this device and
  ///   for the session, and the drive is made with it. It must meet the
  ///   new-account rules. If it can't be saved, no drive is made
  ///   ([DriveCreateFailure.signInPasswordNotReplaced]).
  Future<void> submit(
    String driveName, {
    String? drivePassword,
    String? newDrivePassword,
    String? newSignInPassword,
  }) async {
    // The button stays enabled while the drive password and the wallet are
    // checked, so a second click lands here before the first has left the
    // form: it would make a second drive.
    // A drive without a name is on the chain for good: no caller, Try again
    // included, gets past this with one.
    if (driveName.trim().isEmpty) return;
    if (_submitting ||
        state is DriveCreateInProgress ||
        state is DriveCreateSuccess) {
      return;
    }
    _submitting = true;
    try {
      await _submit(
        driveName,
        drivePassword: drivePassword,
        newDrivePassword: newDrivePassword,
        newSignInPassword: newSignInPassword,
      );
    } finally {
      _submitting = false;
    }
  }

  /// Whether [submit] is running.
  bool _submitting = false;

  Future<void> _submit(
    String driveName, {
    String? drivePassword,
    String? newDrivePassword,
    String? newSignInPassword,
  }) async {
    final profile = _profileCubit.state as ProfileLoggedIn;
    final ask = drivePasswordAsk;
    _replacedThisTry = false;

    if (newSignInPassword != null) {
      // Withdrawn since the form looked (a private drive of theirs turned
      // up): said, and nothing is made with a password they didn't choose.
      if (signInPasswordOffer != SignInPasswordOffer.offered) {
        refuseNewSignInPassword();
        return;
      }
      if (assessNewPassword(newSignInPassword) != PasswordStrength.strong) {
        throw ArgumentError(
            'A strong new password is needed', 'newSignInPassword');
      }
    }

    if (ask == DrivePasswordAsk.set) {
      if (_privateDrivesOnChain != false) {
        throw StateError('Check for private drives on Arweave first: '
            'confirmDrivePasswordAsk');
      }
      if (newDrivePassword == null ||
          assessNewPassword(newDrivePassword) != PasswordStrength.strong) {
        throw ArgumentError(
            'A strong new drive password is needed', 'newDrivePassword');
      }
      _driveUnlocker!.session
          .setNewDrivePassword(profile.user.walletAddress, newDrivePassword);
    } else if (ask == DrivePasswordAsk.enter) {
      if (drivePassword == null || drivePassword.isEmpty) {
        throw ArgumentError('A drive password is needed', 'drivePassword');
      }

      final failure = await _driveUnlocker!.verifyDrivePassword(
        wallet: profile.user.wallet,
        profileKey: profile.user.cipherKey,
        password: drivePassword,
        knownPrivateDriveIds: _knownPrivateDriveIds,
      );

      if (failure != null) {
        emit(failure == DriveUnlockFailure.walletDeclined
            ? DriveCreateInitial(privacy: state.privacy)
            : DriveCreateDrivePasswordRejected(
                privacy: state.privacy,
                reason: failure,
              ));
        return;
      }

      // Checked: it opened one of their drives, which stays unlocked. The
      // rest of this session uses it too. If it is the sign-in password after
      // all, that is now proven, here and on this device.
      final address = profile.user.walletAddress;
      _driveUnlocker.session
        ..setNewDrivePassword(address, drivePassword)
        ..rememberProvenDrivePassword(address, drivePassword);
      if (drivePassword == profile.user.password) {
        _driveUnlocker.session.setSignInPasswordProven(address, true);
        await _proofStore.clear(address);
      }
    }
    try {
      if (await _profileCubit.logoutIfWalletMismatch()) {
        emit(DriveCreateWalletMismatch(privacy: state.privacy));
        return;
      }
    } on ArConnectUnavailableException catch (e) {
      // Wander couldn't be reached and the person chose Cancel. Nothing was
      // written: the form stays, to try again or close.
      logger.w('Could not check the wallet before creating a drive: $e');
      return;
    }

    final minimumWalletBalance = BigInt.from(10000000);
    if (profile.user.walletBalance <= minimumWalletBalance &&
        !_turboUploadService.useTurboUpload) {
      emit(DriveCreateZeroBalance(privacy: state.privacy));
      return;
    }

    // Again, after the wallet check: a private drive may have turned up.
    if (newSignInPassword != null &&
        signInPasswordOffer != SignInPasswordOffer.offered) {
      refuseNewSignInPassword();
      return;
    }

    emit(DriveCreateInProgress(privacy: state.privacy));

    // The new password first: a drive made with it while the device kept
    // the old one would leave the user two passwords.
    User? replaced;
    if (newSignInPassword != null) {
      replaced = await _replace(newSignInPassword);
      if (replaced != null) {
        _replacedThisTry = true;
      } else {
        if (!isClosed) {
          emit(DriveCreateFailure(
            privacy: state.privacy,
            signInPasswordNotReplaced: true,
          ));
        }
        return;
      }
    }

    String? driveId;

    try {
      // A password replaced earlier through this cubit (a failed try, or the
      // first upload's dialog) is the one the drive is made with. Read from
      // the session, which the profile here may not have caught up with.
      if (_signInPasswordReplacedHere) replaced ??= _arDriveAuth!.currentUser;

      final String drivePrivacy = form.control('privacy').value;
      final walletAddress = await profile.user.wallet.getAddress();
      final argon2id =
          _argon2idDriveKeys && drivePrivacy == DrivePrivacyTag.private;

      final createRes = await _driveDao.createDrive(
        name: driveName,
        ownerAddress: walletAddress,
        privacy: drivePrivacy,
        wallet: profile.user.wallet,
        password: replaced?.password ?? _keyPassword(profile),
        profileKey: replaced?.cipherKey ?? profile.user.cipherKey,
        signatureType: drivePrivacy == DrivePrivacyTag.private ? '2' : null,
        argon2id: argon2id,
      );
      driveId = createRes.driveId;

      final drive = DriveEntity(
        id: createRes.driveId,
        name: driveName,
        rootFolderId: createRes.rootFolderId,
        privacy: drivePrivacy,
        authMode: drivePrivacy == DrivePrivacyTag.private
            ? DriveAuthModeTag.password
            : null,
        signatureType: drivePrivacy == DrivePrivacyTag.private
            ? DriveSignatureType.v2
            : null,
      );
      if (argon2id) drive.customGqlTags = [...driveKeyArgon2idTags];

      final driveDataItem = await _arweave.prepareEntityDataItem(
        drive,
        profile.user.wallet,
        key: createRes.driveKey,
      );

      final rootFolderEntity = FolderEntity(
        id: drive.rootFolderId,
        driveId: drive.id,
        name: driveName,
      );

      final rootFolderDataItem = await _arweave.prepareEntityDataItem(
        rootFolderEntity,
        profile.user.wallet,
        key: createRes.driveKey,
      );

      final signer = ArweaveSigner(profile.user.wallet);

      await rootFolderDataItem.sign(signer);
      await driveDataItem.sign(signer);
      late TransactionBase createTx;
      if (_turboUploadService.useTurboUpload) {
        createTx = await _arweave.prepareBundledDataItem(
          await DataBundle.fromDataItems(
            items: [driveDataItem, rootFolderDataItem],
          ),
          profile.user.wallet,
        );
        await _turboUploadService.postDataItem(
          dataItem: createTx as DataItem,
          wallet: profile.user.wallet,
        );
      } else {
        createTx = await _arweave.prepareDataBundleTx(
          await DataBundle.fromDataItems(
            items: [driveDataItem, rootFolderDataItem],
          ),
          profile.user.wallet,
        );
        await _arweave.postTx(createTx as Transaction);
      }

      rootFolderEntity.txId = rootFolderDataItem.id;
      await _driveDao.insertFolderRevision(rootFolderEntity.toRevisionCompanion(
          performedAction: RevisionAction.create));

      // Update drive with bundledIn
      // Creates a drive revision immediately after creation
      // so there is no more pending state in the info panel when waiting for sync to
      // pick up the drive

      drive
        ..ownerAddress = walletAddress
        ..bundledIn = createTx.id
        ..txId = driveDataItem.id;

      await _driveDao.insertDriveRevision(
          drive.toRevisionCompanion(performedAction: RevisionAction.create));
      _drivesCubit.selectDrive(drive.id!);

      emit(DriveCreateSuccess(privacy: state.privacy, driveId: drive.id));
    } catch (err) {
      // Clean up new drive from DB if necessary...
      if (driveId != null) {
        try {
          await _driveDao.detachDrive(driveId);
        } catch (e) {
          logger.e('Failed to detach drive with ID $driveId', e);
        }
      }
      addError(err);
    }
  }

  @override
  void onError(Object error, StackTrace stackTrace) {
    // Emitting after close throws, and that throw comes back here.
    if (!isClosed) {
      emit(DriveCreateFailure(
        privacy: state.privacy,
        isPaymentError: isTurboPaymentError(error),
        walletCantMakeDriveKeys: error is WalletCantMakeDriveKeysException,
        signInPasswordChanged: _replacedThisTry,
      ));
    }
    super.onError(error, stackTrace);

    logger.e('Failed to create drive', error, stackTrace);
  }
}
