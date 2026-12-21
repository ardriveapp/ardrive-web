/// What pinning a drive or folder needs from the app: where the pins go and
/// the cubit that writes them. "Pin or import" (`BulkImportModal`) and "Pin to
/// my drive" both use them.
library;

import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/core/upload/metadata_write_cost.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pin_tree/data/pin_target_resolver.dart';
import 'package:ardrive/pin_tree/data/pin_tree_reader.dart';
import 'package:ardrive/pin_tree/data/pin_tree_writer.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_cubit.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/turbo/services/payment_service.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Where a pin goes: a folder of one of the user's drives.
class PinDestinationFolder {
  const PinDestinationFolder({
    required this.driveId,
    required this.folderId,
    required this.name,
  });

  final String driveId;
  final String folderId;
  final String name;
}

/// A [PinTreeCubit] pinning [target] into [destination], built from what the
/// app provides above [context].
PinTreeCubit pinTreeCubitFor(
  BuildContext context, {
  required PinTreeTarget target,
  required PinDestinationFolder destination,
}) {
  final arweave = context.read<ArweaveService>();
  final turbo = context.read<TurboUploadService>();
  final driveDao = context.read<DriveDao>();
  return PinTreeCubit(
    sourceDriveId: target.driveId,
    sourceFolderId: target.folderId,
    destinationDriveId: destination.driveId,
    destinationFolderId: destination.folderId,
    reader: PinTreeReader(
      arweave: arweave,
      configService: context.read<ConfigService>(),
    ),
    writer: PinTreeWriter(arweave: arweave, turbo: turbo, driveDao: driveDao),
    costReader: MetadataWriteCostReader(
      payments: context.read<PaymentService>(),
      turbo: turbo,
      arweave: arweave,
    ),
    driveDao: driveDao,
    profileCubit: context.read<ProfileCubit>(),
  );
}
