/// Hooks for this package's own tests: test-only entry points into the
/// merge, counters and the choice of hashing and inflating backends. Apps
/// never import it; `package:amqhora/amqhora.dart` does not export it.
library;

export 'container.dart'
    show
        MergeTreeForTesting,
        TestVersion,
        blobChecksForTesting,
        closeForTesting,
        connectionForTesting,
        fixTreeForTesting,
        guardSqliteRefusal,
        guardSqliteSeries,
        mergeLoadedForTesting,
        sqliteVersionForTesting,
        subtreeWalksForTesting,
        unlockDerivedForTesting,
        versionStepsForTesting;
export 'hashing.dart' show nativeHashingLibraryForTesting, openHashContextsForTesting, useHashBackendForTesting;
export 'inflate.dart' show openInflateContextsForTesting, useInflateBackendForTesting;
