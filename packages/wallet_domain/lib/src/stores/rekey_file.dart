import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:wallet_infra/wallet_infra.dart';

/// Re-encrypts a [WalletFileCrypto] file from the wallet password [from] to
/// [to], keeping what it holds: the password changed while the file's owner
/// was not open (a hidden testnet coin). True when the file now opens with
/// [to], whether re-encrypted here or already under it, and when there is no
/// file; false, leaving it as it is, when neither password opens it.
///
/// What the file holds stays bytes throughout, wiped once re-encrypted: it can
/// be a coin's mnemonic.
Future<bool> rekeyWalletFile(File file, {required String from, required String to}) async {
  if (!await file.exists()) return true;
  final blob = await file.readAsString();
  final Uint8List plain;
  try {
    plain = await WalletFileCrypto.decrypt(base64.decode(blob), from);
  } catch (_) {
    try {
      wipeBytes(await WalletFileCrypto.decrypt(base64.decode(blob), to));
      return true;
    } catch (_) {
      return false;
    }
  }
  try {
    await writeStringAtomic(file, base64.encode(await WalletFileCrypto.encrypt(plain, to)));
  } finally {
    wipeBytes(plain);
  }
  return true;
}
