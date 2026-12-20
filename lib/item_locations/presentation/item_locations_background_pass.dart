import 'package:ardrive/item_locations/domain/item_locations_service.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// After every sync that completes, locates the items of each drive that
/// have no location yet (docs/drive-state/ITEM_LOCATIONS.md, D21).
///
/// Sync itself is untouched. This runs after it, one drive at a time, and
/// stops at the next bundle as soon as another sync starts, so it never
/// competes with one. Nothing is shown: Create snapshot finishes whatever
/// this didn't get to, with progress.
class ItemLocationsBackgroundPass extends StatefulWidget {
  const ItemLocationsBackgroundPass({super.key, required this.child});

  final Widget child;

  @override
  State<ItemLocationsBackgroundPass> createState() =>
      _ItemLocationsBackgroundPassState();
}

class _ItemLocationsBackgroundPassState
    extends State<ItemLocationsBackgroundPass> {
  bool _running = false;
  bool _stop = false;
  bool _again = false;
  bool _disposed = false;

  @override
  void dispose() {
    _stop = true;
    _disposed = true;
    super.dispose();
  }

  Future<void> _run() async {
    if (_running) {
      // A sync completed while the last pass was still stopping.
      _again = true;
      return;
    }
    _running = true;
    _again = false;
    _stop = false;
    final service = context.read<ItemLocationsService>();
    final driveDao = context.read<DriveDao>();
    try {
      final drives = await driveDao.allDrives().get();
      for (final drive in drives) {
        if (_stop) break;
        await service.locateDrive(
          drive.id,
          retryNotFound: false,
          isCanceled: () => _stop,
        );
      }
    } catch (e) {
      logger.w('Item locations pass stopped: $e');
    } finally {
      _running = false;
      if (_again && !_disposed) _run();
    }
  }

  @override
  Widget build(BuildContext context) {
    return BlocListener<SyncCubit, SyncState>(
      listenWhen: (previous, current) =>
          current is SyncInProgress || current.isSuccessfulCompletion,
      listener: (context, state) {
        if (state is SyncInProgress) {
          _stop = true;
        } else {
          _run();
        }
      },
      child: widget.child,
    );
  }
}
