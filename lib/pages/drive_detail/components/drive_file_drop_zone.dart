import 'dart:ui';

import 'package:ardrive/components/upload_form.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_dropzone/flutter_dropzone.dart';

class DriveFileDropZone extends StatefulWidget {
  final String driveId;
  final String folderId;

  const DriveFileDropZone({
    super.key,
    required this.driveId,
    required this.folderId,
  });

  @override
  DriveFileDropZoneState createState() => DriveFileDropZoneState();
}

class DriveFileDropZoneState extends State<DriveFileDropZone> {
  late DropzoneViewController controller;
  bool isHovering = false;
  bool isCurrentlyShown = false;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(ArDriveSpacing.lg),
      child: IgnorePointer(
        child: Stack(
          children: [
            BackdropFilter(
              filter: isHovering
                  ? ImageFilter.blur(sigmaX: 2, sigmaY: 2)
                  : ImageFilter.blur(sigmaX: 0.1, sigmaY: 0.1),
              blendMode: BlendMode.srcOver,
              child: ArDriveDropZone(
                  withBorder: false,
                  onDragEntered: () {
                    if (_isOnTop) setState(() => isHovering = true);
                  },
                  key: const Key('dropZone'),
                  onDragExited: () => setState(() => isHovering = false),
                  onDragDone: (files) => _onDrop(
                        files,
                        driveId: widget.driveId,
                        parentFolderId: widget.folderId,
                        context: context,
                      ),
                  onError: (e) async {
                    if (e is DropzoneWrongInputException) {
                      await showArDriveDialog(
                        context,
                        content: ArDriveStandardModalNew(
                          title: appLocalizationsOf(context).error,
                          description: appLocalizationsOf(context)
                              .errorDragAndDropFolder,
                          actions: [
                            ModalAction.close(
                              action: () => Navigator.of(context).pop(false),
                              title: appLocalizationsOf(context).close,
                            ),
                          ],
                        ),
                        barrierDismissible: true,
                      ).then((value) => isCurrentlyShown = false);
                    }

                    return _onLeave();
                  },
                  child: isHovering
                      ? _buildDropZoneOnHover()
                      : const SizedBox.expand()),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _onDrop(
    List<IOFile> files, {
    required BuildContext context,
    required String driveId,
    required String parentFolderId,
  }) async {
    // A drop lands on every drop zone under the pointer, this page-wide one
    // too. Under a dialog it is the dialog's (Import takes a dropped file),
    // not an upload to this folder.
    if (!_isOnTop) return;
    if (!isCurrentlyShown) {
      isCurrentlyShown = true;
      _onLeave();

      promptToUpload(
        context,
        driveId: driveId,
        parentFolderId: parentFolderId,
        isFolderUpload: false,
        files: files,
      ).then((value) => isCurrentlyShown = false);
    }
  }

  void _onLeave() => setState(() => isHovering = false);

  /// Whether this page is the top route: no dialog is open over it.
  bool get _isOnTop => ModalRoute.of(context)?.isCurrent ?? true;

  Widget _buildDropZoneOnHover() {
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;
    final typography = ArDriveTypographyNew.of(context);

    return Center(
      child: Container(
        margin: const EdgeInsets.all(ArDriveSpacing.md),
        padding: const EdgeInsets.all(ArDriveSpacing.md),
        width: MediaQuery.of(context).size.width,
        height: MediaQuery.of(context).size.width,
        decoration: BoxDecoration(
          border: Border.all(
            color: colorTokens.containerL0,
          ),
          color: colorTokens.containerL3,
          borderRadius: BorderRadius.circular(ArDriveRadius.lg),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            ArDriveIcons.iconUploadFiles(size: 64),
            const SizedBox(width: ArDriveSpacing.md),
            Text(
              appLocalizationsOf(context).uploadFiles,
              style: typography.heading1(
                fontWeight: ArFontWeight.bold,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
