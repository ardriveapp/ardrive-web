import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:flutter_test/flutter_test.dart';

/// docs/NAMES.md, "Behind": a name on an earlier version of a file or a
/// page reads as such on every screen, and can move to the newest.
void main() {
  ArNSNameRecord on(ArNSTarget? target) => ArNSNameRecord(
        name: 'acme',
        undername: 'blog',
        transactionId: 'TX',
        ttlSeconds: 300,
        target: target,
      );
  ArNSPublicationItem page({required bool latest}) => ArNSPublicationItem(
        publicationId: 'pub',
        driveId: 'd',
        scope: const PublicationDriveScope(),
        isLatestVersion: latest,
        newestTxId: latest ? 'TX' : 'NEWER',
      );
  ArNSFileItem file({required bool latest}) => ArNSFileItem(
        fileId: 'f',
        driveId: 'd',
        name: 'site',
        parentFolderId: 'root',
        isManifest: true,
        isHidden: false,
        isLatestVersion: latest,
      );

  test('a page on its newest version is a publication', () {
    expect(
        arnsPointsToKind(on(page(latest: true))), ArNSPointsToKind.publication);
  });

  test('a page on an earlier version is an older version', () {
    expect(arnsPointsToKind(on(page(latest: false))),
        ArNSPointsToKind.olderVersion);
  });

  test('files are as they were', () {
    expect(arnsPointsToKind(on(file(latest: true))), ArNSPointsToKind.file);
    expect(arnsPointsToKind(on(file(latest: false))),
        ArNSPointsToKind.olderVersion);
    expect(arnsPointsToKind(on(null)), ArNSPointsToKind.elsewhere);
    expect(arnsPointsToKind(on(page(latest: false)), placeholder: 'TX'),
        ArNSPointsToKind.nothingPublished);
  });

  test('the newest version is part of a target', () {
    expect(page(latest: false), isNot(page(latest: false).copyNewest('X')));
  });
}

extension on ArNSPublicationItem {
  ArNSPublicationItem copyNewest(String tx) => ArNSPublicationItem(
        publicationId: publicationId,
        driveId: driveId,
        scope: scope,
        isLatestVersion: isLatestVersion,
        newestTxId: tx,
      );
}
