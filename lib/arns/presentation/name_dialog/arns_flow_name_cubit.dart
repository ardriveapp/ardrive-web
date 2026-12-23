part of 'arns_name_dialog_cubit.dart';

/// What a flow's names came to once its item existed.
class ArNSFlowOutcome extends Equatable {
  const ArNSFlowOutcome({
    this.live = const [],
    this.failed = const [],
    this.unsure = const [],
    this.liveWithinSeconds = 300,
  });

  /// Literal names that point at the new item now.
  final List<String> live;

  /// Literal names that couldn't be changed: nothing was charged, or it comes
  /// back. Tried again only when asked.
  final List<String> failed;

  /// Literal names whose change was sent and never answered: it may have been
  /// paid for and may still land, so it is never sent again.
  final List<String> unsure;

  /// When gateways show all the [live] names, in seconds: for each, the
  /// longer of its cache time before the change and after it.
  final int liveWithinSeconds;

  bool get isEmpty => live.isEmpty && failed.isEmpty && unsure.isEmpty;

  @override
  List<Object?> get props => [live, failed, unsure, liveWithinSeconds];
}

/// A transaction ID only for pricing, before the flow's item exists.
const _pricingTxId = 'PRICINGPRICINGPRICINGPRICINGPRICINGPRICING1';

/// The name step inside a flow: Publish, Create deployment and uploading a
/// single public file (docs/NAMES.md, "Name an item", "New versions").
///
/// Picks an optional name with the dialog's picker and cost line, carries
/// the names on the old version to the new one unless left there, and runs
/// the changes once the flow's transaction exists: [applyTo].
class ArNSFlowNameCubit extends ArNSNameDialogCubit {
  ArNSFlowNameCubit({
    required super.namesCubit,
    required super.walletCubit,
    required super.actionClient,
    required super.executor,
    required super.arioSDK,
    required super.metadataWriter,
    required super.paymentSource,
    super.following,
    super.clock,
    super.placeholderTxId,
    this.writesHint = true,
    this.checkTimeout = const Duration(seconds: 20),
    Future<ArNSNameableItem?> Function(String dataTxId)? resolveItem,
  })  : _resolveItem = resolveItem,
        super(mode: ArNSNameDialogMode.nameItem);

  /// Whether the names go into the file's metadata afterwards; false for a
  /// publication, which writes them into publication.json itself.
  final bool writesHint;

  /// How long the flow waits for its names to be read again. A read still
  /// running then counts as failed, so the flow is never held by it.
  final Duration checkTimeout;
  final Future<ArNSNameableItem?> Function(String dataTxId)? _resolveItem;

  /// Whether the flow will change any name.
  bool get hasWork => state.moving.isNotEmpty || _chosenToAdd != null;

  /// The literal names that will point at the new item, for
  /// `publication.json` and the confirm step.
  List<String> get plannedNames => [
        for (final record in state.moving) record.literalName,
        if (_chosenToAdd != null) _chosenToAdd!.literalName,
      ];

  /// The chosen name's record, while it points at something else and the
  /// repoint isn't confirmed yet (Q11). The flow waits until it is, so
  /// nothing is paid for before the question is answered.
  ArNSNameRecord? get repointing {
    final choice = _chosen;
    final record = state.selectedRecord;
    if (choice == null || record == null) return null;
    if (record.transactionId == state.placeholderTxId) return null;
    final moving = state.following.any(
      (r) => r.name == record.name && r.undername == record.undername,
    );
    if (moving || state.repointConfirmed == choice) return null;
    return record;
  }

  /// "Point it here instead?" answered yes.
  @override
  Future<void> confirmRepoint() async {
    if (repointing == null) return;
    emit(state.copyWith(repointConfirmed: () => state.choice));
  }

  /// Ready to go: nothing to change, or a priced change the wallet can
  /// approve now.
  bool get ready {
    // Names on the version being replaced may be missing from what was
    // read before: the flow waits for them.
    if (_follows != null && state.checkingNames) return false;
    if (!hasWork) return true;
    if (repointing != null) return false;
    final choice = state.choice;
    if (choice != null &&
        choice.isNew &&
        (state.newUndernameProblem != null || state.newUndernameTaken)) {
      return false;
    }
    return state.cost != null &&
        !state.pricing &&
        !state.insufficientCredits &&
        !state.insufficientSol &&
        !state.inGracePeriod &&
        _walletCubit.state.status == ArNSWalletStatus.connected;
  }

  ArNSRecordChoice? get _chosen {
    final choice = state.choice;
    if (choice == null || choice.undername.isEmpty) return null;
    return choice;
  }

  /// The chosen name, unless it is already one of the old version's names:
  /// that one moves with the others, or stays when they stay, and is never
  /// set a second time.
  ArNSRecordChoice? get _chosenToAdd {
    final choice = _chosen;
    if (choice == null) return null;
    final following = state.following.any(
      (r) => r.name == choice.name && r.undername == choice.undername,
    );
    return following ? null : choice;
  }

  /// No new name after all.
  void clearChoice() {
    emit(state.copyWith(
      choice: () => null,
      newUndernameFor: () => null,
      newUndername: '',
    ));
    unawaited(_reprice());
  }

  /// The names on the version being replaced, once known.
  void setFollowing(List<ArNSNameRecord> following) {
    emit(state.copyWith(following: following));
    unawaited(_reprice());
  }

  /// Which names are on the item being replaced: they move with it. Read
  /// from the names as they are now and each time they are read again, so a
  /// name missing from an earlier read still moves (docs/NAMES.md, "New
  /// versions").
  void follow(ArNSFollows follows) {
    _follows = follows;
    if (_namesChecked) {
      _settleCheck();
    } else {
      _followFrom(_namesCubit.state.names);
      emit(state.copyWith(checkingNames: true));
    }
  }

  /// Tries again the names [previous] couldn't change, and adds what it
  /// changes to [previous]. The unsure ones are only looked up again.
  Future<ArNSFlowOutcome> retry(
    String dataTxId,
    ArNSFlowOutcome previous,
  ) async {
    // A change reported failed may have landed after all: one already on
    // [dataTxId] is done, and isn't paid for again.
    final landed = _namesOn(dataTxId);
    final already = [
      for (final n in [...previous.failed, ...previous.unsure])
        if (landed.contains(n)) n,
    ];
    final rest = previous.failed.where((n) => !landed.contains(n)).toSet();
    final again = rest.isEmpty
        ? const ArNSFlowOutcome()
        : await applyTo(dataTxId, only: rest);
    // The names were read again after the changes: an unsure one may show now.
    final landedSince = _namesOn(dataTxId);
    final waiting = previous.unsure.where((n) => !landed.contains(n));
    final live = [
      ...previous.live,
      ...already,
      ...waiting.where(landedSince.contains),
      ...again.live,
    ];
    final within = _liveWithin(live);
    return ArNSFlowOutcome(
      live: live,
      failed: again.failed,
      unsure: [
        ...waiting.where((n) => !landedSince.contains(n)),
        ...again.unsure,
      ],
      liveWithinSeconds: previous.live.isEmpty
          ? within
          : max(previous.liveWithinSeconds, within),
    );
  }

  /// For each name a change was planned for, how long until gateways show
  /// it. Kept across tries: a change nobody answered for may land later.
  final _liveWithinByName = <String, int>{};

  /// How long until gateways show all of [live], in seconds.
  int _liveWithin(List<String> live) {
    final known = [
      for (final n in live)
        if (_liveWithinByName[n] != null) _liveWithinByName[n]!,
    ];
    return known.isEmpty ? ArNSCacheTime.standard.seconds : known.reduce(max);
  }

  /// The literal names that point at [dataTxId], as last read.
  Set<String> _namesOn(String dataTxId) => {
        for (final name in _namesCubit.state.names)
          for (final r in name.records)
            if (r.transactionId == dataTxId) r.literalName,
      };

  /// Reads the names again after a read failed.
  Future<void> recheckNames() async {
    emit(state.copyWith(checkingNames: true, namesCheckFailed: false));
    await _waitForRead(_namesCubit.refresh());
    _settleCheck();
  }

  /// The names that move are taken while the check runs and fixed when it
  /// settles: what the step shows, and prices, is what moves. A read that
  /// lands later changes nothing until Try again shows it.
  bool get _followingLive => _follows != null && state.checkingNames;

  ArNSFollows? _follows;

  /// Whether a read of the names finished since this flow began.
  bool _namesChecked = false;

  @override
  Future<void> load() async {
    await _waitForRead(super.load());
    _namesChecked = true;
    _settleCheck();
  }

  Future<void> _waitForRead(Future<void> read) =>
      read.timeout(checkTimeout, onTimeout: () {});

  void _settleCheck() {
    if (isClosed) return;
    final names = _namesCubit.state;
    _followFrom(names.names);
    emit(state.copyWith(
      checkingNames: false,
      namesCheckFailed:
          _follows != null && (names.refreshFailed || names.refreshing),
    ));
  }

  void _followFrom(List<ArNSManagedName> names) {
    final follows = _follows;
    if (follows == null || isClosed) return;
    final following = arnsRecordsFollowing(names, follows);
    String key(List<ArNSNameRecord> records) => [
          for (final r in records)
            '${r.literalName}=${r.transactionId}/${r.ttlSeconds}',
        ].join(',');
    if (key(following) == key(state.following)) return;
    emit(state.copyWith(following: following));
    unawaited(_reprice());
  }

  /// "Leave the name on the old version".
  void setLeaveOnOld(bool leave) {
    emit(state.copyWith(leaveOnOld: leave));
    unawaited(_reprice());
  }

  @override
  ArNSRecordChange? get change {
    final name = state.selectedName;
    final choice = _chosen;
    if (name == null || choice == null) return null;
    return ArNSSetRecord(
      antId: name.processId,
      undername: choice.undername,
      transactionId: state.item?.dataTxId ?? _pricingTxId,
      ttlSeconds: state.cacheTime.seconds,
    );
  }

  @override
  int get _metadataWrites => writesHint && hasWork ? 1 : 0;

  @override
  void _onNames(ArNSNamesState names) {
    super._onNames(names);
    if (_followingLive) _followFrom(names.names);
    // The flow prices what moves even before a name is picked.
    if (state.cost == null && !state.pricing && hasWork) {
      unawaited(_reprice());
    }
  }

  @override
  Future<void> _reprice() async {
    final request = ++_priceRequest;
    if (!hasWork) {
      emit(state.copyWith(cost: () => null, pricing: false));
      return;
    }
    emit(state.copyWith(pricing: true, costFailed: false));
    try {
      var credits = BigInt.zero;
      int? lamports;
      Future<void> add(ArNSManagedName of, ArNSRecordChange c,
          {required bool exists}) async {
        if (of.role == ArNSRole.owner) {
          credits += await _price(c.action);
        } else {
          final estimate = await _arioSDK.estimateControllerFee(
            processId: of.processId,
            write: ArNSNameDialogCubit._controllerWrite(c, exists: exists),
            undername: c.undername,
          );
          lamports = (lamports ?? 0) + estimate.totalLamports;
        }
      }

      for (final record in state.moving) {
        final of = _nameOf(record.name);
        if (of == null) continue;
        await add(of, _moveChange(of, record, _pricingTxId), exists: true);
      }
      final chosen = _chosenToAdd == null ? null : change;
      final name = state.selectedName;
      if (chosen != null && name != null) {
        await add(name, chosen, exists: state.selectedRecord != null);
      }
      if (_metadataWrites > 0) credits += await _metadataPrice();

      int? solBalance;
      final address = _walletCubit.state.linked?.address;
      if (lamports != null && address != null) {
        solBalance = (await _arioSDK.getSolBalanceLamports(address)).toInt();
      }
      var balance = state.creditBalance;
      if (balance == null && credits > BigInt.zero) {
        final read = await _paymentSource.balance();
        balance = read.balance;
        _paidBy = read.paidBy;
      }
      if (isClosed || request != _priceRequest) return;
      emit(state.copyWith(
        cost: () => ArNSCost(
          credits: credits,
          metadataWrites: _metadataWrites,
          solLamports: lamports,
        ),
        pricing: false,
        creditBalance: () => balance,
        solBalance: () => solBalance ?? state.solBalance,
      ));
    } catch (e) {
      logger.w('Could not price the flow\'s names: $e');
      if (isClosed || request != _priceRequest) return;
      emit(state.copyWith(cost: () => null, pricing: false, costFailed: true));
    }
  }

  static ArNSSetRecord _moveChange(
    ArNSManagedName name,
    ArNSNameRecord record,
    String dataTxId,
  ) =>
      ArNSSetRecord(
        antId: name.processId,
        undername: record.undername,
        transactionId: dataTxId,
        ttlSeconds: record.ttlSeconds,
      );

  /// Points the names at [dataTxId], the flow's new item: the names moving
  /// from the old version first, then the new one. Each is its own change
  /// with its own nonce; a failure is reported, never retried, and the
  /// flow's upload stands.
  ///
  /// [publication] is the publication version [dataTxId] is, from Publish:
  /// remembered first, so the names read as pointing to it at once.
  Future<ArNSFlowOutcome> applyTo(
    String dataTxId, {
    ArNSPublicationItem? publication,
    Set<String>? only,
  }) async {
    if (publication != null) {
      _namesCubit.rememberPublication(dataTxId, publication);
    }
    if (only == null && !hasWork) return const ArNSFlowOutcome();
    // A step left by an earlier attempt that threw is not this one's: it
    // would say the wallet is asked before it is.
    if (!isClosed) emit(state.copyWith(step: () => null));
    final owner = _walletCubit.ownerSigner;
    // Each with its record's cache time before the change, if it had one.
    final planned = <(ArNSManagedName, ArNSSetRecord, String, int?)>[];
    for (final record in state.moving) {
      final of = _nameOf(record.name);
      if (of == null) continue;
      planned.add((
        of,
        _moveChange(of, record, dataTxId),
        record.literalName,
        record.ttlSeconds,
      ));
    }
    final chosen = _chosenToAdd;
    final name = state.selectedName;
    if (chosen != null && name != null) {
      planned.add((
        name,
        ArNSSetRecord(
          antId: name.processId,
          undername: chosen.undername,
          transactionId: dataTxId,
          ttlSeconds: state.cacheTime.seconds,
        ),
        chosen.literalName,
        state.selectedRecord?.ttlSeconds,
      ));
    }

    // A retry changes only the names that failed. One no longer planned,
    // because its record moved some other way, is reported as failed still
    // rather than quietly dropped.
    final missing = <String>[];
    if (only != null) {
      planned.retainWhere((p) => only.contains(p.$3));
      missing.addAll(only.where((n) => !planned.any((p) => p.$3 == n)));
    }

    if (owner == null) {
      return ArNSFlowOutcome(
          failed: [for (final p in planned) p.$3, ...missing]);
    }

    final live = <String>[];
    final failed = <String>[...missing];
    final unsure = <String>[];
    for (final (of, setRecord, literal, previousTtl) in planned) {
      _liveWithinByName[literal] = max(
        _liveWithinByName[literal] ?? 0,
        arnsLiveWithinSeconds(
          ttlSeconds: setRecord.ttlSeconds,
          previousTtlSeconds: previousTtl,
        ),
      );
      try {
        await _executor.execute(
          name: of,
          change: setRecord,
          owner: owner,
          payer: _payer(),
          paidBy: _paidBy,
          onStep: (step) {
            if (!isClosed) emit(state.copyWith(step: () => step));
          },
        );
        _namesCubit.rememberChange(setRecord);
        live.add(literal);
      } on ArNSChangeFailure catch (failure) {
        logger.w('The flow could not point $literal: ${failure.kind}');
        (failure.kind == ArNSFailureKind.lostAfterCreate ? unsure : failed)
            .add(literal);
      }
    }
    // Never held by a read: the names are already changed and paid for.
    await _waitForRead(_namesCubit.refresh());
    // One nobody answered for may show in the names just read.
    final landed = _namesOn(dataTxId);
    live.addAll(unsure.where(landed.contains));
    unsure.removeWhere(landed.contains);

    final resolve = _resolveItem;
    if (writesHint && live.isNotEmpty && resolve != null) {
      if (!isClosed) {
        emit(state.copyWith(step: () => ArNSCommitStep.updatingDetails));
      }
      try {
        final item = await resolve(dataTxId);
        if (item != null && !item.isPublication) {
          final names = {
            for (final r in _namesCubit.state.recordsFor(dataTxId))
              r.literalName,
            ...live,
          }.toList();
          await _metadataWriter.writeAssignedNames(
            driveId: item.driveId,
            fileId: item.fileId,
            names: names,
          );
        }
      } catch (e) {
        logger.w('The names changed, but the metadata update failed: $e');
      }
    }
    if (!isClosed) emit(state.copyWith(step: () => null));
    return ArNSFlowOutcome(
      live: live,
      failed: failed,
      unsure: unsure,
      liveWithinSeconds: _liveWithin(live),
    );
  }
}
