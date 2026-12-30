/// Test doubles for `wallet_domain`'s injected boundaries.
///
/// A separate entry point on purpose, as `package:wallet_infra/testing.dart`
/// is: `RecordedSeedCodec` hands out published seeds, so an app that imports
/// only `wallet_domain.dart` cannot name it.
library;

export 'src/testing/recorded_seed_codec.dart';
