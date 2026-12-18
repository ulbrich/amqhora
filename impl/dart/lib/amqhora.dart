/// Read and write Amqhora containers: files by path with [createContainer]
/// and [openContainer], or any SQLite database of `package:sqlite3` with
/// [AmqhoraContainer.create] and [AmqhoraContainer.open]. For mobile, desktop
/// and the command line; signatures and field encryption need libsodium
/// ([Sodium]), which also speeds up hashing (without it, hashing runs in
/// Dart).
library;

export 'src/container.dart'
    show
        AmqhoraContainer,
        AmqhoraContentCheck,
        AmqhoraContentReader,
        AmqhoraWriteTransaction,
        AmqhoraArchive,
        AmqhoraExchange,
        AmqhoraConflict,
        AmqhoraConflictKind,
        AmqhoraMaintenance,
        AmqhoraTrash,
        AmqhoraProperties,
        AmqhoraNodeProperties,
        AmqhoraExtensions,
        AmqhoraExtension,
        AmqhoraSearch,
        AmqhoraSearchHit,
        isValidExtensionName,
        propertyTitle,
        propertyDescription,
        propertyPurpose,
        propertyTags,
        propertyLanguage,
        propertySource,
        propertyLicense,
        defaultSearchLimit,
        maxSearchLimit,
        AmqhoraPreviews,
        AmqhoraEncryption,
        AmqhoraSignatures,
        AmqhoraProblem,
        AmqhoraProblemKind,
        applicationId,
        defaultChunkSize,
        formatVersion,
        maxChunkSize,
        packageVersion,
        portableName,
        portableNameKey;
export 'src/container_info.dart';
export 'src/encryption.dart'
    show
        AmqhoraKeyInfo,
        RandomSource,
        SecureRandomSource,
        dataKeySize,
        maxPasswordBytes,
        defaultArgon2MemoryKiB,
        defaultArgon2Passes;
export 'src/errors.dart';
export 'src/files.dart' hide createContainerForTesting, openContainerForTesting;
export 'src/isolate.dart';
export 'src/node.dart';
export 'src/node_id.dart';
export 'src/preview.dart';
export 'src/schema.dart' show schemaVersion;
export 'src/signature.dart' show AmqhoraSignature, AmqhoraSigningKey, SignatureId, SignatureStatus;
export 'src/sodium.dart' show Sodium;
export 'src/sources.dart';
export 'src/validation.dart' show isValidMediaType, isValidName;
export 'src/version.dart';
