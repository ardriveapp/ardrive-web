import 'package:ardrive/publication/domain/private_app.dart';
import 'package:equatable/equatable.dart';

/// What the owner reads before publishing a private app: the plan's report,
/// how many files are stored compressed, and whether the app ships a service
/// worker of its own (docs/PUBLICATIONS.md, "Private apps").
class PrivateAppReview extends Equatable {
  const PrivateAppReview({
    required this.report,
    this.compressed = 0,
    this.shipsWorker = false,
    this.index = defaultAppIndex,
  });

  /// A review of a plan that can be published.
  factory PrivateAppReview.of(PrivateAppPlan plan) => PrivateAppReview(
        report: plan.report,
        compressed: plan.paths.values.where((e) => e.encoding == 'gzip').length,
        shipsWorker: appShipsWorker(plan.paths.keys),
        index: plan.index,
      );

  final PrivateAppReport report;

  /// Files stored gzipped, which the loader unpacks.
  final int compressed;

  /// A path is named as a service worker is: the loader refuses it, and the
  /// app opens without it.
  final bool shipsWorker;

  /// The index path the plan was made for.
  final String index;

  bool get canPublish => report.canPublish;

  /// Report identity is its equality: a new report is a new review.
  @override
  List<Object?> get props => [report, compressed, shipsWorker, index];
}

/// Whether any of [paths] is named as a service worker is: `sw.js`,
/// `service-worker.js`, or `<name>-sw.js` (`firebase-messaging-sw.js`), at any
/// depth. The loader keeps its own worker at the root and stops the app
/// registering one, so such an app opens without it (D13).
bool appShipsWorker(Iterable<String> paths) {
  for (final path in paths) {
    final name = path.split('/').last.toLowerCase();
    if (name == 'sw.js' ||
        name == 'service-worker.js' ||
        name == 'serviceworker.js' ||
        name.endsWith('-sw.js')) {
      return true;
    }
  }
  return false;
}

/// Where a path list is cut when it is shown: the rest is "and N more".
const appReviewListLimit = 5;
