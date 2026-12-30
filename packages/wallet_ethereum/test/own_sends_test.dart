import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ethereum/src/own_sends.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

/// The account's list of its own sends, which says at what nonce the next one
/// signs.
void main() {
  const me = '0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266';
  final now = DateTime.now().millisecondsSinceEpoch;

  setUp(() {
    WalletSecrets.store = MemorySecretStore();
    WalletLog.sink = MemoryLogSink();
  });
  tearDown(() {
    WalletSecrets.resetForTesting();
    WalletLog.resetForTesting();
  });

  OwnSend send(String hash, int nonce, {int? at}) => OwnSend(
    hash: hash,
    nonce: nonce,
    tip: BigInt.from(3),
    maxFee: BigInt.from(1) << 80,
    server: 'one',
    at: at ?? now,
  );

  Future<int?> slot(OwnSends sends, {int mined = 0}) async =>
      OwnSends.openSlot(await sends.read(), mined)?.nonce;

  test('the lowest open nonce that the chain has not passed', () async {
    final sends = OwnSends('key', me);
    expect(await slot(sends), isNull);
    await sends.note(send('b', 7));
    await sends.note(send('a', 5));
    expect(await slot(sends), 5);
    expect(await slot(sends, mined: 6), 7);
    expect(await slot(sends, mined: 8), isNull);
    await sends.markAccepted('a');
    expect(await slot(sends), 7);
    await sends.forget('b');
    expect(await slot(sends), isNull);
  });

  test('an accepted send settles the others at its nonce, not one that comes later', () async {
    final sends = OwnSends('key', me);
    await sends.note(send('a', 5));
    await sends.note(send('b', 5));
    await sends.markAccepted('b');
    expect(await slot(sends), isNull);
    await sends.note(send('c', 5));
    expect(await slot(sends), 5);
    await sends.markAccepted('b'); // the node shows that it has that one
    expect(await slot(sends), isNull);
    await sends.note(send('a', 5)); // goes out once more
    expect(await slot(sends), 5);
  });

  test('a refused send that is in the network after all is told once', () async {
    final sends = OwnSends('key', me);
    Future<bool> untold() async => (await sends.read()).any((s) => s.toTell);
    await sends.note(send('a', 5));
    await sends.markAccepted('a');
    expect(await untold(), isFalse, reason: 'never said to be refused');

    await sends.note(send('b', 6));
    await sends.markRefused('b');
    expect(await untold(), isFalse);
    await sends.markAccepted('b');
    expect(await untold(), isTrue);
    await sends.told();
    expect(await untold(), isFalse);
    await sends.markAccepted('b');
    expect(await untold(), isFalse, reason: 'once');

    // Its nonce taken by something else: perhaps by it.
    await sends.note(send('c', 7));
    await sends.markRefused('c');
    await sends.markPassed('c');
    expect((await untold(), await slot(sends)), (true, null));

    // Sent again, it waits for its answer like a new one.
    await sends.note(send('d', 8));
    await sends.markRefused('d');
    await sends.note(send('d', 8));
    await sends.told();
    await sends.markAccepted('d');
    expect(await untold(), isFalse);
  });

  test('every wallet of the account reads the same, whole; another account none of it', () async {
    await OwnSends('key', me).note(send('a', 5));
    final read = (await OwnSends('key', me.toLowerCase()).read()).single;
    expect((read.hash, read.nonce, read.server, read.at), ('a', 5, 'one', now));
    expect((read.tip, read.maxFee), (BigInt.from(3), BigInt.from(1) << 80));
    expect(await OwnSends('key', '0x${'11' * 20}').read(), isEmpty);
  });

  test('changes at the same time all arrive', () async {
    final (ether, dai) = (OwnSends('key', me), OwnSends('key', me));
    await Future.wait([for (var i = 0; i < 10; i++) (i.isEven ? ether : dai).note(send('$i', i))]);
    expect(await ether.read(), hasLength(10));
  });

  test('what the chain passed more than a day ago goes', () async {
    final sends = OwnSends('key', me);
    final old = now - const Duration(days: 2).inMilliseconds;
    await sends.note(send('old', 3, at: old));
    await sends.note(send('waiting', 9, at: old));
    await sends.note(send('recent', 4));
    await sends.note(send('new', 5));
    expect({for (final s in await sends.read()) s.hash}, {'waiting', 'recent', 'new'});
  });

  test('a keystore that takes nothing holds no send back, nor forgets it', () async {
    WalletSecrets.store = _BrokenStore();
    final sends = OwnSends('broken', me);
    expect(await sends.read(), isEmpty);
    await sends.note(send('a', 5));
    expect(await slot(sends), 5);
  });
}

class _BrokenStore extends MemorySecretStore {
  @override
  Future<String?> read(String key) async => throw StateError('no keystore');
  @override
  Future<void> write(String key, String value) async => throw StateError('no keystore');
}
