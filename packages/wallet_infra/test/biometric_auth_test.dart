import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_auth_platform_interface/local_auth_platform_interface.dart';
import 'package:wallet_infra/wallet_infra.dart';

/// App Lock is always on: the gates in front of the seed and secret keys always
/// ask the device who is holding it. The one exception is a device with no lock
/// at all, which has nothing to ask.
///
/// Under `flutter test` local_auth talks over its default method channel, which
/// stands in for the device here.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/local_auth');

  late List<String> asked;

  void device({Object? authenticate, bool hasLock = true}) {
    asked = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async {
        asked.add(call.method);
        switch (call.method) {
          case 'authenticate':
            if (authenticate is Exception) throw authenticate;
            return authenticate;
          case 'isDeviceSupported':
            return hasLock;
        }
        return null;
      },
    );
  }

  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  group('confirmOwner', () {
    test('asks, and passes when the owner confirms', () async {
      device(authenticate: true);
      expect(
        await BiometricAuth.confirmOwner(reason: 'reveal the seed'),
        BiometricAuthResult.authenticated,
      );
      expect(asked, ['authenticate']);
    });

    test('a declined prompt fails', () async {
      device(authenticate: false);
      expect(
        await BiometricAuth.confirmOwner(reason: 'reveal the seed'),
        BiometricAuthResult.failed,
      );
    });

    test('a device with a lock it cannot use right now (a lockout) is not let in', () async {
      device(authenticate: PlatformException(code: 'LockedOut'));
      expect(
        await BiometricAuth.confirmOwner(reason: 'reveal the seed'),
        BiometricAuthResult.error,
      );
      expect(asked, ['authenticate', 'isDeviceSupported']);
    });

    test('a device with no lock at all has nothing to ask: it passes', () async {
      device(authenticate: PlatformException(code: 'NotAvailable'), hasLock: false);
      expect(
        await BiometricAuth.confirmOwner(reason: 'reveal the seed'),
        BiometricAuthResult.authenticated,
      );
    });

    test('when the device cannot say whether it has a lock, it is not let in', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async => throw PlatformException(code: 'broken'),
      );
      // A failed check is never read as "no lock": that would be a way in.
      expect(
        await BiometricAuth.confirmOwner(reason: 'reveal the seed'),
        BiometricAuthResult.error,
      );
      expect(await BiometricAuth.isAvailable(), isTrue);
    });
  });

  // The channel above only carries PlatformExceptions. The device plugins
  // answer with LocalAuthExceptions, so these stand in for the plugin itself.
  group('confirmOwner, on a device plugin\'s own errors', () {
    final original = LocalAuthPlatform.instance;
    tearDown(() => LocalAuthPlatform.instance = original);

    Future<BiometricAuthResult> confirm(LocalAuthExceptionCode code, {required bool hasLock}) {
      LocalAuthPlatform.instance = _Device(code, hasLock: hasLock);
      return BiometricAuth.confirmOwner(reason: 'reveal the seed');
    }

    for (final code in [
      LocalAuthExceptionCode.userCanceled,
      LocalAuthExceptionCode.systemCanceled,
      LocalAuthExceptionCode.timeout,
    ]) {
      test('a prompt closed unanswered (${code.name}) fails, whatever the lock', () async {
        expect(await confirm(code, hasLock: true), BiometricAuthResult.failed);
        expect(await confirm(code, hasLock: false), BiometricAuthResult.failed);
      });
    }

    test('no error lets anyone past a device that has a lock', () async {
      for (final code in LocalAuthExceptionCode.values) {
        expect(
          await confirm(code, hasLock: true),
          isNot(BiometricAuthResult.authenticated),
          reason: code.name,
        );
      }
    });

    test('a lockout is an error, not a declined prompt', () async {
      expect(
        await confirm(LocalAuthExceptionCode.temporaryLockout, hasLock: true),
        BiometricAuthResult.error,
      );
    });

    test('a device with no lock at all has nothing to ask: it passes', () async {
      expect(
        await confirm(LocalAuthExceptionCode.noCredentialsSet, hasLock: false),
        BiometricAuthResult.authenticated,
      );
    });
  });
}

/// A device whose plugin refuses every prompt with [code].
class _Device extends LocalAuthPlatform {
  _Device(this.code, {required this.hasLock});

  final LocalAuthExceptionCode code;
  final bool hasLock;

  @override
  Future<bool> authenticate({
    required String localizedReason,
    required Iterable<AuthMessages> authMessages,
    AuthenticationOptions options = const AuthenticationOptions(),
  }) async => throw LocalAuthException(code: code);

  @override
  Future<bool> isDeviceSupported() async => hasLock;
}
