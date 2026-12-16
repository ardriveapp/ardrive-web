import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/core/upload/metadata_write_cost.dart';
import 'package:ardrive/device_unlock/data/device_tabs.dart';
import 'package:ardrive/locked_drives/domain/drive_password_change.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/arconnect/arconnect_wallet.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

enum ChangeDrivePasswordStep {
  /// The passwords are being typed.
  editing,

  /// Checking them, and reading the cost.
  checking,

  /// Not free: the cost is shown before anything is written.
  reviewing,

  /// Changing the drives.
  changing,

  /// Done, for every drive or some: [ChangeDrivePasswordState.results].
  finished,
}

/// Why the passwords were sent back, with nothing changed.
enum ChangeDrivePasswordProblem {
  /// The current password isn't the one the drives have.
  wrongCurrentPassword,

  /// The new password is the current one.
  samePassword,

  /// Another tab owns this device's database: only it changes a password.
  otherTab,

  /// The sign-in password was already replaced this session, so it can't be
  /// again until the next sign-in.
  signInAgain,

  /// The cost couldn't be read.
  costUnavailable,

  /// A change to another new password, saved earlier, hasn't finished:
  /// starting another would leave the drives on two passwords.
  earlierChange,

  /// A change to the current password is still finishing on some drives: it
  /// finishes on its own, and another can start then.
  stillFinishing,

  /// The drives, or their saved changes, couldn't be checked: try again.
  unavailable,
}

/// What a drive's change came to, as the dialog words it.
enum DrivePasswordOutcome {
  changed,

  /// The record is posted and the drive finishes on its own: a direct
  /// upload takes minutes.
  finishing,

  /// The drive has another password and was left as it is.
  otherPassword,

  /// The new password is one this drive had before.
  usedBefore,

  /// Read-only here ("Some files need another password"): it must be
  /// unlocked before its password can change. Try again can't help.
  needsUnlock,

  /// Its password was changed on another device meanwhile. Try again
  /// can't help.
  changedElsewhere,

  /// Anything else: nothing changed, and Try again may.
  notChanged,
}

DrivePasswordOutcome outcomeOf(DriveKeyChangeResult result) => switch (result) {
      DriveKeyChangeResult.done => DrivePasswordOutcome.changed,
      DriveKeyChangeResult.waiting => DrivePasswordOutcome.finishing,
      DriveKeyChangeResult.otherPassword => DrivePasswordOutcome.otherPassword,
      DriveKeyChangeResult.reusedPassword => DrivePasswordOutcome.usedBefore,
      DriveKeyChangeResult.readOnly => DrivePasswordOutcome.needsUnlock,
      DriveKeyChangeResult.superseded => DrivePasswordOutcome.changedElsewhere,
      _ => DrivePasswordOutcome.notChanged,
    };

class ChangeDrivePasswordState extends Equatable {
  const ChangeDrivePasswordState({
    this.step = ChangeDrivePasswordStep.editing,
    this.problem,
    this.cost,
    this.drives = const [],
    this.results = const {},
    this.signInPasswordChanged,
    this.signInPasswordFailed = false,
    this.refreshingCost = false,
    this.postFailed = const {},
  });

  /// Finishing drives whose record didn't post: Try again posts it now, where
  /// a sync would wait the hour. Not one posted and being read back.
  final Set<String> postFailed;

  final ChangeDrivePasswordStep step;

  /// The cost is being read again (after Add credits): the review shows it
  /// loading, then the fresh one.
  final bool refreshingCost;
  final ChangeDrivePasswordProblem? problem;

  /// What the change costs, once read.
  final MetadataWriteCost? cost;

  /// The drives the change is for: id and name, null for a locked one.
  final List<({String id, String? name})> drives;

  /// Each drive's outcome, once [ChangeDrivePasswordStep.finished].
  final Map<String, DrivePasswordOutcome> results;

  /// For an account that signs in with its password: whether that changed
  /// too. Null for a wallet account.
  final bool? signInPasswordChanged;

  /// The sign-in password was to change now and couldn't: the old one stays,
  /// and nothing changes it later.
  final bool signInPasswordFailed;

  /// Whether every drive the password opened changed.
  bool get allChanged => results.values.every((o) =>
      o == DrivePasswordOutcome.changed ||
      o == DrivePasswordOutcome.otherPassword);

  /// Whether Try again has anything to do.
  bool get canRetry => results.values.any((o) =>
      o == DrivePasswordOutcome.notChanged ||
      o == DrivePasswordOutcome.finishing);

  ChangeDrivePasswordState copyWith({
    ChangeDrivePasswordStep? step,
    ChangeDrivePasswordProblem? Function()? problem,
    MetadataWriteCost? cost,
    List<({String id, String? name})>? drives,
    Map<String, DrivePasswordOutcome>? results,
    bool? Function()? signInPasswordChanged,
    bool? signInPasswordFailed,
    bool? refreshingCost,
    Set<String>? postFailed,
  }) =>
      ChangeDrivePasswordState(
        postFailed: postFailed ?? this.postFailed,
        refreshingCost: refreshingCost ?? this.refreshingCost,
        step: step ?? this.step,
        problem: problem != null ? problem() : this.problem,
        cost: cost ?? this.cost,
        drives: drives ?? this.drives,
        results: results ?? this.results,
        signInPasswordChanged: signInPasswordChanged != null
            ? signInPasswordChanged()
            : this.signInPasswordChanged,
        signInPasswordFailed: signInPasswordFailed ?? this.signInPasswordFailed,
      );

  @override
  List<Object?> get props => [
        step,
        problem,
        cost,
        drives,
        results,
        signInPasswordChanged,
        signInPasswordFailed,
        refreshingCost,
        postFailed
      ];
}

/// Change drive password: checks the passwords, reads the cost, runs
/// [DrivePasswordChange] on every private drive of the account, tells the
/// other tabs, and for an account that signs in with its password, changes
/// that once every drive's change is saved on this device, before any is
/// sent: a tab closed from then on leaves one password for everything.
///
/// The passwords are held only while the dialog is open, for Try again.
class ChangeDrivePasswordCubit extends Cubit<ChangeDrivePasswordState> {
  ChangeDrivePasswordCubit({
    required DrivePasswordChange change,
    required DriveDao driveDao,
    required DriveUnlockSession session,
    required ArDriveAuth auth,
    required MetadataWriteCostReader costReader,
    required DeviceTabs tabs,
    required bool Function() ownsDatabase,
    void Function()? onFinishing,
  })  : _change = change,
        _onFinishing = onFinishing,
        _driveDao = driveDao,
        _session = session,
        _auth = auth,
        _costReader = costReader,
        _tabs = tabs,
        _ownsDatabase = ownsDatabase,
        super(const ChangeDrivePasswordState());

  final DrivePasswordChange _change;
  final DriveDao _driveDao;
  final DriveUnlockSession _session;
  final ArDriveAuth _auth;
  final MetadataWriteCostReader _costReader;
  final DeviceTabs _tabs;
  final bool Function() _ownsDatabase;

  /// Called when a run ends with drives still finishing.
  final void Function()? _onFinishing;

  String? _current;
  String? _new;

  /// The drives a Try again whose cost is being reviewed runs on.
  Set<String>? _retryOnly;

  /// Which review is on screen: counted up each time one opens or is left,
  /// so a cost read for an earlier one is never shown in a later one.
  int _review = 0;

  /// Whether every drive still finishing has its change saved on disk, so
  /// it finishes on a later sync without this tab: as of the last run.
  bool get finishesOnItsOwn => _finishesOnItsOwn;
  bool _finishesOnItsOwn = true;

  /// Whether only this dialog can finish a change: a browser wallet signs
  /// only when the person acts, never in a background sync.
  bool get finishesOnlyHere => _auth.currentUser.wallet is ArConnectWallet;

  /// How many drives the review is for: all of them, or those tried again.
  int get reviewedDriveCount => _retryOnly?.length ?? state.drives.length;

  /// The size each of the change's items is priced at: a drive's new key
  /// record and its entry, about 1.5 KiB signed, rounded up.
  @visibleForTesting
  static const itemSizeEstimate = 2048;

  /// Whether the account signs in with the password the drives have: a
  /// keyfile, recovery phrase or generated account.
  bool get _signsInWithIt => _auth.currentUser.password.isNotEmpty;

  /// The new password also becomes the sign-in password: keyfile, phrase
  /// and generated accounts, whose sign-in password is the drive password.
  bool get changesSignInPassword => _signsInWithIt;

  Future<void> submit({
    required String currentPassword,
    required String newPassword,
  }) async {
    if (state.step != ChangeDrivePasswordStep.editing) return;
    emit(state.copyWith(
      step: ChangeDrivePasswordStep.checking,
      problem: () => null,
    ));

    final problem = await _check(currentPassword, newPassword);
    if (isClosed) return;
    if (problem != null) return _sendBack(problem);
    _current = currentPassword;
    _new = newPassword;

    final user = _auth.currentUser;
    final address = user.walletAddress;
    final List<Drive> rows;
    try {
      rows = await _driveDao.allDrives().get();
    } catch (e) {
      logger.w('Could not read the drives to change their password: $e');
      return _sendBack(ChangeDrivePasswordProblem.unavailable);
    }
    if (isClosed) return;
    // One entry per drive: a drive this session can't open is listed as
    // locked even when it has a row.
    final locked = _lockedIds(address);
    final drives = [
      for (final drive in rows)
        if (drive.isPrivate &&
            drive.ownerAddress == address &&
            !locked.contains(drive.id))
          (id: drive.id, name: drive.name as String?),
      for (final id in locked) (id: id, name: null as String?),
    ];
    final toWriteIds = [
      for (final d in drives)
        if (!locked.contains(d.id)) d.id
    ];
    final toWrite = toWriteIds.length;
    if (toWrite == 0) {
      // Nothing on Arweave to change: the password new drives get.
      emit(state.copyWith(
          step: ChangeDrivePasswordStep.changing, drives: drives));
      final results = await _lockedResults(locked);
      if (isClosed) return;
      await _finish(results);
      return;
    }

    // An earlier change to another password finishes first. Not known
    // either way, nothing starts: a saved change to another password must
    // never be taken for this one.
    bool? allowed;
    try {
      allowed = await _change.savedChangesAllow(
        wallet: user.wallet,
        profileKey: user.cipherKey,
        newPassword: newPassword,
        driveIds: toWriteIds,
      );
    } catch (e) {
      logger.w('Could not check the saved password changes: $e');
    }
    if (isClosed) return;
    if (allowed == false) {
      // Saved for the password signed in with now: there is nothing to enter
      // again, only to wait for.
      var forCurrent = false;
      if (_signsInWithIt) {
        try {
          forCurrent = await _change.savedChangesAllow(
                wallet: user.wallet,
                profileKey: user.cipherKey,
                newPassword: currentPassword,
                driveIds: toWriteIds,
              ) ==
              true;
        } catch (e) {
          logger.w('Could not check the saved password changes: $e');
        }
        if (isClosed) return;
      }
      if (forCurrent) _onFinishing?.call();
      return _sendBack(forCurrent
          ? ChangeDrivePasswordProblem.stillFinishing
          : ChangeDrivePasswordProblem.earlierChange);
    }
    if (allowed == null) {
      return _sendBack(ChangeDrivePasswordProblem.unavailable);
    }

    final cost = await _readCost(toWrite);
    if (isClosed) return;
    if (cost == null) {
      return _sendBack(ChangeDrivePasswordProblem.costUnavailable);
    }
    emit(state.copyWith(cost: cost, drives: drives));
    if (cost.summary.isFree) return _run();
    _review++;
    emit(state.copyWith(
        step: ChangeDrivePasswordStep.reviewing, refreshingCost: false));
  }

  /// The ids of [address]'s drives this session can't open.
  Set<String> _lockedIds(String address) => {
        for (final drive in _session.currentLockedDrives)
          if (drive.ownerAddress == address) drive.driveId,
      };

  /// What writing [drives] drives costs: two small items each. Null when it
  /// couldn't be read.
  Future<MetadataWriteCost?> _readCost(int drives) async {
    final user = _auth.currentUser;
    try {
      return await _costReader.read(
        itemSizes: List.filled(drives * 2, itemSizeEstimate),
        wallet: user.wallet,
        walletBalance: user.walletBalance,
      );
    } catch (e) {
      logger.w('Could not read what a password change costs: $e');
      return null;
    }
  }

  /// A password was edited: a problem shown for the last try goes.
  void edited() {
    if (state.problem == null ||
        state.step != ChangeDrivePasswordStep.editing) {
      return;
    }
    emit(state.copyWith(problem: () => null));
  }

  /// The review's Change password.
  Future<void> confirm() async {
    if (state.step != ChangeDrivePasswordStep.reviewing) return;
    if (!(state.cost?.summary.isCovered ?? false)) return;
    final only = _retryOnly;
    _retryOnly = null;
    _review++;
    await _run(only: only);
  }

  /// Reads the cost again: after Add credits, or Try again.
  Future<void> refreshCost() async {
    if (state.step != ChangeDrivePasswordStep.reviewing) return;
    final review = _review;
    emit(state.copyWith(refreshingCost: true));
    final cost = await _readCost(_toWrite(_retryOnly));
    if (isClosed) return;
    // Left the review meanwhile: this read is for nothing on screen, and
    // the review now open, if any, has its own.
    if (review != _review) return;
    // Not read: the last cost stays, and the review offers Add credits again.
    emit(state.copyWith(cost: cost, refreshingCost: false));
  }

  /// How many of the drives, or of [only], are written: not locked ones.
  int _toWrite(Set<String>? only) {
    final locked = _lockedIds(_auth.currentUser.walletAddress);
    return state.drives
        .where((d) =>
            !locked.contains(d.id) && (only == null || only.contains(d.id)))
        .length;
  }

  /// Back from the review: to the passwords, or to the results it was
  /// trying again from.
  void back() {
    if (state.step != ChangeDrivePasswordStep.reviewing) return;
    final retrying = _retryOnly != null;
    _retryOnly = null;
    _review++;
    emit(state.copyWith(
      refreshingCost: false,
      step: retrying
          ? ChangeDrivePasswordStep.finished
          : ChangeDrivePasswordStep.editing,
    ));
  }

  /// Runs the change again on the drives that didn't finish.
  Future<void> retry() async {
    if (state.step != ChangeDrivePasswordStep.finished || !state.canRetry) {
      return;
    }
    final only = {
      for (final entry in state.results.entries)
        if (entry.value == DrivePasswordOutcome.notChanged ||
            entry.value == DrivePasswordOutcome.finishing)
          entry.key,
    };
    // The cost is read again: the free allowance may be spent by now.
    emit(state.copyWith(step: ChangeDrivePasswordStep.changing));
    final cost = await _readCost(_toWrite(only));
    if (isClosed) return;
    if (cost == null) {
      emit(state.copyWith(step: ChangeDrivePasswordStep.finished));
      return;
    }
    emit(state.copyWith(cost: cost));
    if (cost.summary.isFree) return _run(only: only);
    _retryOnly = only;
    _review++;
    emit(state.copyWith(
        step: ChangeDrivePasswordStep.reviewing, refreshingCost: false));
  }

  Future<ChangeDrivePasswordProblem?> _check(
    String current,
    String next,
  ) async {
    if (!_ownsDatabase()) return ChangeDrivePasswordProblem.otherTab;
    if (current == next) return ChangeDrivePasswordProblem.samePassword;
    final user = _auth.currentUser;
    if (_signsInWithIt) {
      if (current != user.password) {
        return ChangeDrivePasswordProblem.wrongCurrentPassword;
      }
      if (!await _auth.canReplaceSignInPassword()) {
        return ChangeDrivePasswordProblem.signInAgain;
      }
    }
    // A wallet account's current password is checked on the drives
    // themselves: after a change that finished on some of them, the rest
    // still need the old one.
    return null;
  }

  /// What a change comes to on [ids], drives this device holds no key for:
  /// "Unlock it first" when the current password opens them (they can't be
  /// written until then, and the sign-in password waits), another password
  /// when it doesn't, and not changed when that couldn't be told.
  Future<Map<String, DriveKeyChangeResult>> _lockedResults(
      Iterable<String> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return const {};
    Map<String, bool?> opens;
    try {
      opens = await _change.opensLocked(
        wallet: _auth.currentUser.wallet,
        password: _current!,
        driveIds: list,
      );
    } catch (e) {
      logger.w('Could not try the password on the locked drives: $e');
      opens = const {};
    }
    return {
      for (final id in list)
        id: switch (opens[id]) {
          true => DriveKeyChangeResult.readOnly,
          false => DriveKeyChangeResult.otherPassword,
          null => DriveKeyChangeResult.unavailable,
        },
    };
  }

  void _sendBack(ChangeDrivePasswordProblem problem) {
    if (isClosed) return;
    emit(state.copyWith(
      step: ChangeDrivePasswordStep.editing,
      problem: () => problem,
    ));
  }

  /// Every change is saved and nothing is sent yet: the new password becomes
  /// the sign-in password now, if every drive is to change and all of it is
  /// on disk, so closing the tab while the drives change never leaves the
  /// old one signing in to drives that have the new one. Otherwise
  /// [_finish] decides, once the results are in.
  Future<void> _replaceSignInPasswordOnceSaved(
    String address,
    Map<String, DriveKeyChangeResult> settled,
    Set<String> saved,
  ) async {
    if (isClosed || !_signsInWithIt) return;
    final outcomes = {
      ...state.results,
      for (final e in settled.entries) e.key: outcomeOf(e.value),
      for (final id in saved) id: DrivePasswordOutcome.finishing,
    };
    final every = outcomes.values.every((o) =>
        o == DrivePasswordOutcome.changed ||
        o == DrivePasswordOutcome.otherPassword ||
        o == DrivePasswordOutcome.finishing);
    if (!every) return;
    _session.clearPendingSignInPassword(address);
    await _replaceWhileOnDisk(
      address: address,
      password: _new!,
      driveIds: {
        for (final e in outcomes.entries)
          if (e.value == DrivePasswordOutcome.finishing) e.key
      },
    );
  }

  /// Makes [password] [address]'s sign-in password while the changes of
  /// [driveIds] stay on disk. True once it is; null when one of them isn't
  /// on disk, and false when another account signed in meanwhile.
  ///
  /// A Forget, here or announced by another tab, waits until the password
  /// is replaced.
  Future<bool?> _replaceWhileOnDisk({
    required String address,
    required String password,
    required Set<String> driveIds,
  }) =>
      _driveDao.whileKeyChangesOnDisk(
        driveIds,
        profileKey: _auth.currentUser.cipherKey,
        run: () async {
          // Checked in the same step as the call, which reads the
          // signed-in user before it awaits anything: a switch while this
          // waited its turn leaves the other account's password alone.
          final now = _auth.currentUser;
          if (now.walletAddress != address) return false;
          // Replaced already (before the drives were sent, or on an earlier
          // pass): nothing to replace.
          if (now.password == password) return true;
          await _auth.replaceSignInPassword(password);
          return true;
        },
      );

  Future<void> _run({Set<String>? only}) async {
    emit(state.copyWith(step: ChangeDrivePasswordStep.changing));
    final user = _auth.currentUser;
    final ids = [
      for (final drive in state.drives)
        if (only == null || only.contains(drive.id)) drive.id,
    ];
    final locked = _lockedIds(user.walletAddress);

    Map<String, DriveKeyChangeResult> results;
    try {
      final lockedResults = await _lockedResults(ids.where(locked.contains));
      results = {
        ...lockedResults,
        ...await _change.change(
          wallet: user.wallet,
          profileKey: user.cipherKey,
          currentPassword: _current!,
          newPassword: _new!,
          driveIds: [
            for (final id in ids)
              if (!locked.contains(id)) id
          ],
          headers: state.cost?.headers ?? const {},
          onSaved: (settled, saved) => _replaceSignInPasswordOnceSaved(
              user.walletAddress, {...lockedResults, ...settled}, saved),
        ),
      };
    } catch (e, stackTrace) {
      logger.e('Changing the drive password failed', e, stackTrace);
      results = {for (final id in ids) id: DriveKeyChangeResult.unavailable};
    }
    if (isClosed) return;

    // A change still saved is on its way: it goes on before each sync, so
    // it is finishing, never "didn't change".
    final postFailed = <String>{};
    for (final e in results.entries.toList()) {
      if (e.value == DriveKeyChangeResult.notPosted ||
          e.value == DriveKeyChangeResult.unavailable ||
          e.value == DriveKeyChangeResult.inProgress) {
        // Only one this profile key opens: one it doesn't would never go on.
        // Not read: left as it is, and Try again looks again.
        try {
          if (await _driveDao.keyChange(e.key, profileKey: user.cipherKey) !=
              null) {
            if (e.value == DriveKeyChangeResult.notPosted) {
              postFailed.add(e.key);
            }
            results[e.key] = DriveKeyChangeResult.waiting;
          }
        } catch (err) {
          logger.w('Could not read the saved change of ${e.key}: $err');
        }
      }
    }
    if (isClosed) return;

    // A wallet account's current password, not known here, opened none of
    // the drives it was tried on: it is the wrong one, and nothing changed.
    // A sign-in password was checked already, so its drives just use
    // other passwords.
    final tried = ids.where((id) => !locked.contains(id));
    if (only == null &&
        !_signsInWithIt &&
        tried.isNotEmpty &&
        tried
            .every((id) => results[id] == DriveKeyChangeResult.otherPassword)) {
      return _sendBack(ChangeDrivePasswordProblem.wrongCurrentPassword);
    }
    await _finish(results, postFailed: postFailed);
  }

  Future<void> _finish(
    Map<String, DriveKeyChangeResult> results, {
    Set<String> postFailed = const {},
  }) async {
    // Closed during the check (Cancel): nothing is changed.
    if (isClosed) return;
    final user = _auth.currentUser;
    final address = user.walletAddress;
    final password = _new!;

    final changed = [
      for (final e in results.entries)
        if (e.value == DriveKeyChangeResult.done) e.key
    ];
    // The other tabs lock these until the new password is entered there.
    if (changed.isNotEmpty) _tabs.announceKeyChanged(changed);

    final outcomes = {
      ...state.results,
      for (final e in results.entries) e.key: outcomeOf(e.value),
    };
    // Changed, or posted and finishing: new private drives are made with
    // the new one either way, so none is made with a password on its way
    // out.
    final anyChanged = outcomes.values.any((o) =>
        o == DrivePasswordOutcome.changed ||
        o == DrivePasswordOutcome.finishing);
    final onlyOther =
        outcomes.values.every((o) => o == DrivePasswordOutcome.otherPassword);
    if (anyChanged || onlyOther) {
      // New private drives are made with it, and discovery tries it.
      _session.setNewDrivePassword(address, password);
      if (anyChanged) _session.setChangedDrivePassword(address, password);
      _session.rememberProvenDrivePassword(address, password);
    }

    _finishesOnItsOwn = true;
    for (final e in outcomes.entries) {
      if (e.value != DrivePasswordOutcome.finishing) continue;
      // Not known to be on disk: the sign-in password waits for this tab.
      try {
        if (!await _driveDao.isKeyChangeOnDisk(e.key,
            profileKey: user.cipherKey)) {
          _finishesOnItsOwn = false;
        }
      } catch (err) {
        logger.w('Could not check where ${e.key}\'s change is saved: $err');
        _finishesOnItsOwn = false;
      }
    }

    bool? signInChanged;
    var signInFailed = false;
    if (user.password == password) {
      // Replaced once the changes were saved, whatever became of them since.
      _session.clearPendingSignInPassword(address);
      signInChanged = true;
    } else if (_signsInWithIt) {
      final finishing = {
        for (final e in outcomes.entries)
          if (e.value == DrivePasswordOutcome.finishing) e.key
      };
      final allChanged = outcomes.values.every((o) =>
          o == DrivePasswordOutcome.changed ||
          o == DrivePasswordOutcome.otherPassword);
      final onlyFinishing = outcomes.values.every((o) =>
          o == DrivePasswordOutcome.changed ||
          o == DrivePasswordOutcome.otherPassword ||
          o == DrivePasswordOutcome.finishing);

      // Saved on disk, what's finishing finishes without the password, on
      // any later sync: the new one is the sign-in password from now on,
      // as it is the moment a password changes anywhere else. Held only in
      // memory, it ends with this tab, so the sign-in password waits.
      var replace = allChanged || (onlyFinishing && _finishesOnItsOwn);
      if (replace) {
        _session.clearPendingSignInPassword(address);
        try {
          // Null: one left the disk first, so it ends with this tab, and
          // the sign-in password waits after all.
          final replaced = await _replaceWhileOnDisk(
              address: address, password: password, driveIds: finishing);
          if (replaced == true) {
            signInChanged = true;
          } else {
            _finishesOnItsOwn = false;
            replace = false;
          }
        } catch (e) {
          logger.w('Could not change the sign-in password: ${e.runtimeType}');
          signInChanged = false;
          signInFailed = true;
        }
      }
      if (!replace && onlyFinishing) {
        // Changed once those finish, on a later sync in this tab.
        _session.setPendingSignInPassword(
          address,
          password: password,
          driveIds: finishing,
        );
        signInChanged = false;
      } else if (!replace) {
        _session.clearPendingSignInPassword(address);
        signInChanged = false;
      }
    }
    if (outcomes.containsValue(DrivePasswordOutcome.finishing)) {
      _onFinishing?.call();
    }
    if (isClosed) return;
    emit(state.copyWith(
      step: ChangeDrivePasswordStep.finished,
      results: outcomes,
      // Those run again this time are replaced by what they did now.
      postFailed: {
        ...state.postFailed.where((id) => !results.containsKey(id)),
        ...postFailed,
      },
      signInPasswordChanged: () => signInChanged,
      signInPasswordFailed: signInFailed,
    ));
  }
}
