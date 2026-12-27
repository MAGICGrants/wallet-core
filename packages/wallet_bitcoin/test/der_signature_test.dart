import 'package:bitcoin_base/bitcoin_base.dart';
import 'package:blockchain_utils/blockchain_utils.dart';
import 'package:flutter_test/flutter_test.dart';

/// Consensus (BIP66) takes only minimally encoded signatures. blockchain_utils
/// before `eedd36d` padded a normalized S to 32 bytes, so about one signature
/// in 512 began S with a needless zero byte, and every node refused the
/// transaction. Signing is deterministic: sending the same payment again gave
/// the same bad signature.
void main() {
  test('a normalized low-S signature is encoded minimally', () {
    // blockchain_utils' own vector for it.
    final key = ECPrivate.fromHex(
      '72cd6e8422c407fb6d098690f1130b7ded7ec2f7f5e1d30bd9d521f015363793',
    );
    final digest = BytesUtils.fromHexString(
      '8df001f01a69e30cfc22dbe3206ee1e1ab3e1a3fac57f29a60fe0ff7eaa65d90',
    );

    expect(
      key.signInput(digest),
      '304302201e170bdace434d4560acdf0762af39a4327fece7d58014fd867c72fe2d0a342b'
      '021f753a85277f2edafd3efd1009cc86ea125fab0bd6a7d29675f29d21d5337c1f'
      '01', // SIGHASH_ALL
    );
  });
}
