/// The testing entry point of Amqhora, for tests, benchmarks and the
/// runners of the conformance tests; apps use `package:amqhora/amqhora.dart`
/// alone.
///
/// It opens and creates containers with the clock, the ID source, the random
/// source and the Argon2id cost of new passwords fixed: with them fixed, the
/// same steps give the same bytes in every implementation. The types of the
/// sources ([Clock], [IdSource], [RandomSource] and their defaults) come from
/// `package:amqhora/amqhora.dart`. [dumpForTesting] gives a container's state
/// in the canonical form the conformance tests compare.
library;

import 'src/encryption.dart' show RandomSource;
import 'src/sources.dart' show Clock, IdSource;

export 'src/container.dart' show createContainerOnDatabaseForTesting, dumpForTesting, openContainerOnDatabaseForTesting;
export 'src/files.dart' show createContainerForTesting, openContainerForTesting;
