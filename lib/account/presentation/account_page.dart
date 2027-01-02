import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/services/arconnect/arconnect_wallet.dart';
import 'package:ardrive/locked_drives/domain/pending_sign_in_password.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/drive_password_change.dart';
import 'package:ardrive/locked_drives/presentation/change_drive_password_dialog.dart';
import 'package:ardrive/account/data/ethereum_wallet_detection.dart';
import 'package:ardrive/app_shell.dart';
import 'package:ardrive/arns/data/arns_wallet_store.dart';
import 'package:ardrive/arns/presentation/arns_wallet/arns_wallet_cubit.dart';
import 'package:ardrive/arns/presentation/names_page/names_page.dart';
import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/drives/drives_cubit.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/components/list_page/list_page_layout.dart';
import 'package:ardrive/components/profile_card.dart';
import 'package:ardrive/device_unlock/data/device_tabs.dart';
import 'package:ardrive/drives_list/presentation/open_drive_on_selection.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/models/daos/daos.dart';
import 'package:ardrive/pages/app_router_delegate.dart';
import 'package:ardrive/pages/drive_detail/components/hover_widget.dart';
import 'package:ardrive/services/config/config_service.dart';
import 'package:ardrive/services/solana/solana_provider.dart';
import 'package:ardrive/user/download_wallet/download_wallet_modal.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/io_utils.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive/utils/truncate_string.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:responsive_builder/responsive_builder.dart';

/// The Account and security page in the app shell: a drive chosen in the
/// sidebar opens it, as on the Names page.
class AccountShell extends StatelessWidget {
  const AccountShell({super.key, required this.onOpenDrive});

  final void Function(String driveId) onOpenDrive;

  @override
  Widget build(BuildContext context) {
    return OpenDriveOnSelection(
      selections: context.read<DrivesCubit>().driveSelections,
      onOpenDrive: onOpenDrive,
      child: const AppShell(page: AccountPage()),
    );
  }
}

/// How an account signs in, which decides what the page offers.
enum AccountSignInKind {
  /// A keyfile, recovery phrase or generated account: its password opens
  /// the wallet stored on this device, and the keyfile is its backup.
  keyfile,

  /// Wander holds the key.
  wander,

  /// Phantom or Solflare: the Arweave wallet is made from its signature.
  solana,

  /// MetaMask: the Arweave wallet is made from its signature.
  ethereum,
}

/// [user]'s sign-in, from what the profile records.
AccountSignInKind accountSignInKindOf(User user) {
  if (user.profileType == ProfileType.arConnect) {
    return AccountSignInKind.wander;
  }
  final source = user.sourceWalletAddress;
  if (source == null) return AccountSignInKind.keyfile;
  return source.startsWith('0x')
      ? AccountSignInKind.ethereum
      : AccountSignInKind.solana;
}

/// The Solana wallet's name for the bridge's [provider] ('phantom' or
/// 'solflare'), or null when it isn't one of those.
String? solanaWalletName(String? provider) => switch (provider) {
      'phantom' => 'Phantom',
      'solflare' => 'Solflare',
      _ => null,
    };

/// Which Solana wallet signed this session in. The profile doesn't record
/// it: the wallet this session connected, or the only one installed.
String? detectSolanaProvider() {
  try {
    final service = SolanaProviderService();
    final active = service.activeProvider();
    if (active != null) return active;
    final found = service.detectProviders();
    if (found.hasPhantom && !found.hasSolflare) return 'phantom';
    if (found.hasSolflare && !found.hasPhantom) return 'solflare';
  } catch (_) {
    // No bridge: the generic name.
  }
  return null;
}

/// Copies [text] and says whether it worked: a browser can refuse.
Future<void> copyWithToast(BuildContext context, String text) async {
  final strings = appLocalizationsOf(context);
  final messenger = ScaffoldMessenger.maybeOf(context);

  // Asked for at once, inside the tap: a browser refuses a later write.
  final write = Clipboard.setData(ClipboardData(text: text));
  bool copied;
  try {
    await write;
    copied = true;
  } catch (_) {
    copied = false;
  }

  if (messenger == null) return;
  showArDriveToast(
    messenger,
    text: copied ? strings.copied : strings.couldNotCopy,
    type: copied ? ArDriveStatusType.success : ArDriveStatusType.error,
    duration: const Duration(seconds: 2),
  );
}

/// The copy icon beside an address, named for a screen reader.
class AddressCopyButton extends StatelessWidget {
  const AddressCopyButton({
    super.key,
    required this.address,
    required this.label,
    this.iconSize = defaultIconSize,
  });

  final String address;

  /// What a screen reader and the tooltip call it: "Copy Arweave address".
  final String label;

  /// The tap target's side, whatever the icon's size.
  static const double targetSize = 40;

  /// The icon's usual size.
  static const double defaultIconSize = 20;

  /// The icon's own size: smaller beside small text, such as a table cell's
  /// ID, so it matches the icons around it. The tap target stays [targetSize].
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    void copy() => copyWithToast(context, address);

    // An icon button's own tap area is its 20 px icon: this one takes taps
    // across the whole 40 px square. A button to a screen reader, named by
    // [label]; Tab reaches it.
    return Semantics(
      button: true,
      label: label,
      onTap: copy,
      excludeSemantics: true,
      child: ArDriveFocusable(
        onActivate: copy,
        radius: ArDriveRadius.control,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: copy,
          child: HoverWidget(
            tooltip: label,
            hoverScale: 1.0,
            padding: EdgeInsets.zero,
            child: SizedBox.square(
              dimension: targetSize,
              child: Center(
                child: ArDriveIcons.copy(
                  size: iconSize,
                  color: ArDriveTheme.of(context).themeData.colorTokens.iconMid,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Account and security: how the account signs in, what this device
/// remembers, and the account's addresses. Full screen with a back arrow on
/// a phone; in the main area on desktop.
class AccountPage extends StatelessWidget {
  const AccountPage({super.key, this.solanaProvider});

  /// 'phantom' or 'solflare', for a Solana sign-in. Detected when null.
  final String? solanaProvider;

  @override
  Widget build(BuildContext context) {
    final body = AccountSections(solanaProvider: solanaProvider);
    return ScreenTypeLayout.builder(
      mobile: (context) => PhonePage(
        title: appLocalizationsOf(context).accountAndSecurity,
        backKey: const Key('accountBack'),
        onBack: () => context.read<AppRouterDelegate>().closeAccount(),
        child: body,
      ),
      desktop: (context) => ListPageChrome(
        child: ReadablePageBody(
          title: appLocalizationsOf(context).accountAndSecurity,
          child: body,
        ),
      ),
    );
  }
}

/// A page that takes the whole phone screen: a back arrow and [title] above
/// [child]. Shared by Account and security and Billing.
class PhonePage extends StatelessWidget {
  const PhonePage({
    super.key,
    required this.title,
    required this.backKey,
    required this.onBack,
    required this.child,
  });

  final String title;
  final Key backKey;
  final VoidCallback onBack;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final strings = appLocalizationsOf(context);
    return Scaffold(
      backgroundColor: colors.containerL0,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ArDriveSpacing.xs,
                ArDriveSpacing.xs,
                ArDriveSpacing.md,
                ArDriveSpacing.xs,
              ),
              child: Row(
                children: [
                  SizedBox(
                    width: 48,
                    height: 48,
                    child: Center(
                      child: ArDriveIconButton(
                        key: backKey,
                        tooltip: strings.accountBack,
                        icon: ArDriveIcons.arrowLeft(
                          size: 24,
                          color: colors.iconHigh,
                        ),
                        onPressed: onBack,
                      ),
                    ),
                  ),
                  const SizedBox(width: ArDriveSpacing.xxs),
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        title,
                        style: ArDriveTypographyNew.of(context).heading5(
                          color: colors.textHigh,
                          fontWeight: ArFontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(
                  ArDriveSpacing.md,
                  ArDriveSpacing.xs,
                  ArDriveSpacing.md,
                  ArDriveSpacing.lg,
                ),
                child: child,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The page's three sections, for the signed-in user.
class AccountSections extends StatelessWidget {
  const AccountSections({
    super.key,
    this.solanaProvider,
    this.ioUtils,
    this.tabs,
    this.metaMask,
  });

  /// See [AccountPage.solanaProvider].
  final String? solanaProvider;

  /// Saves the keyfile; a test passes its own.
  final ArDriveIOUtils? ioUtils;

  /// Told which drives Forget forgot, for the other tabs;
  /// [DeviceTabs.instance] unless a test passes its own.
  final DeviceTabs? tabs;

  /// Whether MetaMask is the browser's Ethereum wallet. Detected when null.
  final bool? metaMask;

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<ProfileCubit, ProfileState>(
      builder: (context, state) {
        if (state is! ProfileLoggedIn) return const SizedBox.shrink();
        final user = state.user;
        final kind = accountSignInKindOf(user);
        final strings = appLocalizationsOf(context);
        final walletName = switch (kind) {
          AccountSignInKind.wander => 'Wander',
          // Named only when MetaMask is positively there: other Ethereum
          // wallets sign in the same way.
          AccountSignInKind.ethereum => (metaMask ?? metaMaskDetected())
              ? 'MetaMask'
              : strings.accountEthereumWallet,
          AccountSignInKind.solana =>
            solanaWalletName(solanaProvider ?? detectSolanaProvider()) ??
                strings.accountSolanaWallet,
          AccountSignInKind.keyfile => null,
        };

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            PageSection(
              title: strings.accountSignInSection,
              rows: [
                if (kind == AccountSignInKind.keyfile)
                  PageRow(
                    key: const Key('accountKeyfileRow'),
                    title: strings.accountKeyfile,
                    trailing: PageRowButton(
                      key: const Key('accountKeyfileDownload'),
                      minWidth: accountButtonMinWidth,
                      text: strings.accountDownload,
                      // Asks for the password before it downloads.
                      onPressed: () =>
                          showDownloadWalletModal(context, ioUtils: ioUtils),
                    ),
                  )
                else
                  PageRow(
                    key: const Key('accountSignInWalletRow'),
                    title: walletName!,
                    note: kind == AccountSignInKind.wander
                        ? strings.accountWanderKeepsYourKey
                        : strings.accountWalletSignsYouIn(walletName),
                    trailing: PageStatusLabel(strings.accountConnected),
                  ),
                // Not for MetaMask: an older account's password is part of
                // its wallet, so it can't change on its own.
                if (_driveKeyVersionsOn(context) &&
                    kind != AccountSignInKind.ethereum)
                  _DrivePasswordRow(ownerAddress: user.walletAddress),
              ],
            ),
            PageSection(
              title: strings.accountThisDeviceSection,
              rows: [_RememberedDrivesRow(tabs: tabs ?? DeviceTabs.instance)],
            ),
            PageSection(
              title: strings.accountAddressesSection,
              rows: _addressRows(context, user, kind),
            ),
          ],
        );
      },
    );
  }

  List<Widget> _addressRows(
    BuildContext context,
    User user,
    AccountSignInKind kind,
  ) {
    final strings = appLocalizationsOf(context);
    final source = user.sourceWalletAddress;
    final arweave = _AddressRow(
      key: const Key('accountArweaveAddress'),
      title: strings.accountArweaveForFiles,
      address: user.walletAddress,
      copyLabel: strings.accountCopyAddress('Arweave'),
    );

    switch (kind) {
      case AccountSignInKind.solana:
        // By default the sign-in wallet is the names wallet, so there is no
        // Link. Another one linked since (the name dialog's Change wallet),
        // or none, gets its own row, with Unlink or Link.
        final namesWallet = _namesWalletOf(context);
        final signInIsNames =
            namesWallet.on && namesWallet.linked?.address == source;
        return [
          _AddressRow(
            key: const Key('accountSolanaAddress'),
            title: signInIsNames
                ? strings.accountSolanaForSignInAndNames
                : strings.accountSolanaForSignIn,
            address: source!,
            copyLabel: strings.accountCopyAddress('Solana'),
          ),
          arweave,
          if (namesWallet.on && !signInIsNames) const NamesWalletRow(),
        ];
      case AccountSignInKind.ethereum:
        return [
          _AddressRow(
            key: const Key('accountEthereumAddress'),
            title: strings.accountEthereumForSignIn,
            address: source!,
            copyLabel: strings.accountCopyAddress('Ethereum'),
          ),
          arweave,
          const NamesWalletRow(),
        ];
      case AccountSignInKind.keyfile:
      case AccountSignInKind.wander:
        return [arweave, const NamesWalletRow()];
    }
  }
}

/// Whether names are on here, and the names wallet linked, if any. Watched,
/// so the rows follow a link or an unlink.
({bool on, LinkedArNSWallet? linked}) _namesWalletOf(BuildContext context) {
  if (!_namesOn(context)) return (on: false, linked: null);
  try {
    final state = context.watch<ArNSWalletCubit>().state;
    if (state.status == ArNSWalletStatus.unavailable) {
      return (on: false, linked: null);
    }
    return (on: true, linked: state.linked);
  } on ProviderNotFoundException {
    return (on: false, linked: null);
  }
}

/// Whether drive key versions are on, so a drive password can change.
bool _driveKeyVersionsOn(BuildContext context) {
  try {
    return context.read<ConfigService>().config.driveKeyVersions;
  } on ProviderNotFoundException {
    return false;
  }
}

/// Whether names are on, so a Solana wallet can be linked for them.
bool _namesOn(BuildContext context) {
  try {
    return context.read<ConfigService>().config.enableArNS;
  } on ProviderNotFoundException {
    return false;
  }
}

/// "Solana, for names": Link when none is linked; otherwise its address,
/// copy and Unlink. Nothing while names are off.
class NamesWalletRow extends StatelessWidget {
  const NamesWalletRow({super.key});

  @override
  Widget build(BuildContext context) {
    final ArNSWalletCubit cubit;
    try {
      // Checked first, so nothing is built while names are off.
      if (!_namesOn(context)) return const SizedBox.shrink();
      cubit = context.read<ArNSWalletCubit>();
    } on ProviderNotFoundException {
      return const SizedBox.shrink();
    }
    return BlocBuilder<ArNSWalletCubit, ArNSWalletState>(
      bloc: cubit,
      builder: (context, state) {
        if (state.status == ArNSWalletStatus.unavailable) {
          return const SizedBox.shrink();
        }
        final strings = appLocalizationsOf(context);
        final linked = state.linked;
        if (linked == null) {
          return PageRow(
            key: const Key('accountNamesWallet'),
            title: strings.accountSolanaForNames,
            trailing: PageRowButton(
              key: const Key('accountNamesLink'),
              minWidth: accountButtonMinWidth,
              text: strings.accountLink,
              onPressed: () => showArNSWalletDialog(context),
            ),
          );
        }
        return _AddressRow(
          key: const Key('accountNamesWallet'),
          title: strings.accountSolanaForNames,
          address: linked.address,
          copyLabel: strings.accountCopyAddress('Solana'),
          action: PageRowButton(
            key: const Key('accountNamesUnlink'),
            minWidth: accountButtonMinWidth,
            text: strings.arnsUnlink,
            onPressed: cubit.unlink,
          ),
        );
      },
    );
  }
}

/// "2 drives remembered · Forget", or "No drives remembered".
/// Change drive password. While a change is still finishing on this device,
/// the note says so. A browser wallet's change goes on only when the person
/// acts, never in a background sync, so for one the row offers Finish.
class _DrivePasswordRow extends StatefulWidget {
  const _DrivePasswordRow({required this.ownerAddress});

  final String ownerAddress;

  @override
  State<_DrivePasswordRow> createState() => _DrivePasswordRowState();
}

class _DrivePasswordRowState extends State<_DrivePasswordRow> {
  late final Stream<bool> _finishing =
      context.read<DriveDao>().watchHasKeyChange(
            ownerAddress: widget.ownerAddress,
            profileKey: context.read<ArDriveAuth>().currentUser.cipherKey,
          );
  bool _busy = false;
  bool _notYet = false;

  Future<void> _finish() async {
    setState(() {
      _busy = true;
      _notYet = false;
    });
    final auth = context.read<ArDriveAuth>();
    final session = context.read<DriveUnlockSession>();
    final dao = context.read<DriveDao>();
    var finished = false;
    try {
      final user = auth.currentUser;
      final results = await context.read<DrivePasswordChange>().resume(
          wallet: user.wallet, profileKey: user.cipherKey, askedFor: true);
      await finishResumedKeyChanges(
        session: session,
        auth: auth,
        tabs: DeviceTabs.instance,
        ownerAddress: user.walletAddress,
        results: results,
        isSaved: dao.hasKeyChange,
      );
      // Nothing back: another tab owns the database, so nothing finished.
      finished = results.isNotEmpty &&
          results.values.every((r) => r == DriveKeyChangeResult.done);
    } catch (e) {
      logger.w('Could not finish a drive password change: ${e.runtimeType}');
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _notYet = !finished;
    });
  }

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final browserWallet =
        context.read<ArDriveAuth>().currentUser.wallet is ArConnectWallet;
    return StreamBuilder<bool>(
      stream: _finishing,
      builder: (context, snapshot) {
        final finishing = snapshot.data == true;
        final finishHere = finishing && browserWallet;
        // A Finish that didn't finish: Change reviews the cost again (who
        // pays may need choosing again) and goes on with the same change.
        final offerFinish = finishHere && !_notYet;
        return PageRow(
          key: const Key('accountDrivePasswordRow'),
          title: strings.drivePasswordLabel,
          note: !finishing
              ? strings.accountDrivePasswordNote
              : !finishHere
                  ? strings.accountDrivePasswordFinishing
                  : _notYet
                      ? strings.accountDrivePasswordNotFinished
                      : strings.accountDrivePasswordWaitingForWallet,
          trailing: offerFinish
              ? PageRowButton(
                  key: const Key('accountDrivePasswordFinish'),
                  minWidth: accountButtonMinWidth,
                  text: strings.accountFinish,
                  isDisabled: _busy,
                  onPressed: _finish,
                )
              : PageRowButton(
                  key: const Key('accountDrivePasswordChange'),
                  minWidth: accountButtonMinWidth,
                  text: strings.accountChange,
                  onPressed: () => showChangeDrivePasswordDialog(context),
                ),
        );
      },
    );
  }
}

class _RememberedDrivesRow extends StatelessWidget {
  const _RememberedDrivesRow({required this.tabs});

  final DeviceTabs tabs;

  @override
  Widget build(BuildContext context) {
    final driveDao = context.read<DriveDao>();
    final auth = context.read<ArDriveAuth>();
    final String owner;
    try {
      owner = auth.currentUser.walletAddress;
    } on AuthenticationUserIsNotLoggedInException {
      return const SizedBox.shrink();
    }
    final strings = appLocalizationsOf(context);

    return StreamBuilder<int>(
      stream: driveDao.watchRememberedDriveKeyCount(ownerAddress: owner),
      builder: (context, snapshot) {
        final count = snapshot.data ?? 0;
        if (count == 0) {
          return PageRow(
            key: const Key('accountRememberedDrives'),
            title: strings.accountNoDrivesRemembered,
          );
        }
        return PageRow(
          key: const Key('accountRememberedDrives'),
          title: strings.accountDrivesRemembered(count),
          trailing: PageRowButton(
            key: const Key('accountForgetDrives'),
            minWidth: accountButtonMinWidth,
            text: strings.forget,
            onPressed: () async {
              final confirmed = await showArDriveDialogWithBuilder<bool>(
                context,
                builder: (dialogContext) =>
                    ForgetAllOnThisDeviceDialog(count: count),
              );
              await forgetAllIfConfirmed(
                confirmed: confirmed,
                driveDao: driveDao,
                user: auth.currentUser,
                tabs: tabs,
              );
            },
          ),
        );
      },
    );
  }
}

/// A section's heading, over its card: [PageSection]'s, and a table's that
/// is laid out on its own, such as Billing's purchases.
class PageSectionTitle extends StatelessWidget {
  const PageSectionTitle(this.title, {super.key});

  final String title;

  @override
  Widget build(BuildContext context) {
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    return Padding(
      padding: const EdgeInsets.only(
        left: ArDriveSpacing.xxs,
        bottom: ArDriveSpacing.xs,
      ),
      child: Semantics(
        header: true,
        child: Text(
          title,
          style: ArDriveTypographyNew.of(context).paragraphNormal(
            color: colors.textLow,
            fontWeight: ArFontWeight.semiBold,
          ),
        ),
      ),
    );
  }
}

/// A heading and its rows on one card, divided.
class PageSection extends StatelessWidget {
  const PageSection({
    super.key,
    required this.title,
    required this.rows,
    this.footer,
  });

  final String title;
  final List<Widget> rows;

  /// A muted line under the card.
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final theme = ArDriveTheme.of(context).themeData;
    final colors = theme.colorTokens;

    return Padding(
      padding: const EdgeInsets.only(top: ArDriveSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PageSectionTitle(title),
          DecoratedBox(
            decoration: BoxDecoration(
              color: theme.tableTheme.backgroundColor,
              borderRadius: BorderRadius.circular(ArDriveRadius.md),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < rows.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      thickness: 1,
                      color: colors.strokeLow,
                      indent: ArDriveSpacing.md,
                      endIndent: ArDriveSpacing.md,
                    ),
                  rows[i],
                ],
              ],
            ),
          ),
          if (footer != null) footer!,
        ],
      ),
    );
  }
}

/// One row: a title, an optional address or note under it, and what it
/// offers on the right.
class PageRow extends StatelessWidget {
  const PageRow({
    super.key,
    required this.title,
    this.subtitle,
    this.note,
    this.trailing,
    this.trailingBleed = 0,
  });

  final String title;
  final Widget? subtitle;
  final String? note;
  final Widget? trailing;

  /// How far [trailing] reaches into the row's right padding: for a lone
  /// icon button, whose drawn icon then lines up with other rows' buttons
  /// while all of its tap target stays inside the row.
  final double trailingBleed;

  @override
  Widget build(BuildContext context) {
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final typography = ArDriveTypographyNew.of(context);
    final note = this.note;
    final trailing = this.trailing;

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 56),
      child: Padding(
        padding: EdgeInsets.only(
          left: ArDriveSpacing.md,
          right: ArDriveSpacing.md - trailingBleed,
          top: ArDriveSpacing.sm,
          bottom: ArDriveSpacing.sm,
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: typography.paragraphNormal(
                      color: colors.textHigh,
                      fontWeight: ArFontWeight.semiBold,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: ArDriveSpacing.xxs),
                    subtitle!,
                  ],
                  if (note != null) ...[
                    const SizedBox(height: ArDriveSpacing.xxs),
                    Text(
                      note,
                      style: typography.paragraphSmall(
                        color: colors.textLow,
                        fontWeight: ArFontWeight.book,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: ArDriveSpacing.sm),
              trailing,
            ],
          ],
        ),
      ),
    );
  }
}

/// An address row: its use, the short address in monospace, and copy, with
/// an optional [action] beside it.
class _AddressRow extends StatelessWidget {
  const _AddressRow({
    super.key,
    required this.title,
    required this.address,
    required this.copyLabel,
    this.action,
  });

  final String title;
  final String address;
  final String copyLabel;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final typography = ArDriveTypographyNew.of(context);
    final action = this.action;

    return PageRow(
      title: title,
      // Alone, the copy icon's drawn edge is the buttons' right edge: its
      // 40 px target reaches into the row's padding by the margin round the
      // icon, plus the 2 px the glyph keeps inside its own box, instead of
      // the icon sitting 12 px inside it.
      trailingBleed: action == null
          ? (AddressCopyButton.targetSize - AddressCopyButton.defaultIconSize) /
                  2 +
              2
          : 0,
      subtitle: ArDriveIdText(
        shortenId(address),
        style: typography.code(fontSize: 13, color: colors.textLow),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (action == null)
            AddressCopyButton(address: address, label: copyLabel)
          else ...[
            AddressCopyButton(address: address, label: copyLabel),
            const SizedBox(width: ArDriveSpacing.sm),
            action,
          ],
        ],
      ),
    );
  }
}

/// The width the Account page's row buttons share, so Download, Forget, Link
/// and Unlink make one column with one left edge. Download's label alone made
/// it 2 px wider than the others.
const double accountButtonMinWidth = 112;

class PageRowButton extends StatelessWidget {
  const PageRowButton({
    super.key,
    required this.text,
    required this.onPressed,
    this.minWidth = ArDriveButtonNew.minLabelWidth,
    this.isDisabled = false,
  });

  final String text;
  final VoidCallback onPressed;
  final bool isDisabled;

  /// At least this wide; wider when the label needs it.
  final double minWidth;

  @override
  Widget build(BuildContext context) {
    return ArDriveButtonNew(
      text: text,
      typography: ArDriveTypographyNew.of(context),
      variant: ButtonVariant.secondary,
      size: ArDriveButtonSize.compact,
      maxWidth: ArDriveButtonNew.fittedWidth(context, text, minWidth: minWidth),
      isDisabled: isDisabled,
      onPressed: onPressed,
    );
  }
}

/// "Connected", beside the wallet that signs this account in.
class PageStatusLabel extends StatelessWidget {
  const PageStatusLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: ArDriveTypographyNew.of(context).paragraphNormal(
        color: ArDriveTheme.of(context).themeData.colorTokens.textLow,
        fontWeight: ArFontWeight.book,
      ),
    );
  }
}
