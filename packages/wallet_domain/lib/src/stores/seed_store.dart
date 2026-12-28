import 'dart:io';
import 'dart:isolate';

import 'package:wallet_infra/wallet_infra.dart';

import '../seed/seed.dart';
import '../wallet_files.dart';

/// On-disk store for the user's seed, encrypted with the wallet password
/// (AES-256-GCM via [WalletFileCrypto]). Lives beside the wallet files at
/// `${appDir}/master_seed`.
///
/// Purpose: lets a coin be added to an existing wallet in a later app version.
/// On unlock the wallet manager reads the seed and bootstraps any registered
/// coin whose own wallet file is missing.
///
/// **Format v2 tags the seed's encoding.** v1 assumed BIP39, which is
/// set by the app's seed policy. v1 blobs still read, as BIP39.
/// **v3 stores the [RestorePoint]** so a height restore re-bootstraps from the
/// same height; v1/v2 carried only a date and read back as [RestorePoint.date].
class SeedStore {
  SeedStore._();

  static const _fileName = 'master_seed';
  static const _currentVersion = 3;

  static Future<File> _file() async {
    final appDir = await getAppDir();
    return File('${appDir.path}/$_fileName');
  }

  static Future<bool> exists() async => (await _file()).exists();

  /// The file's path, for the security-key upgrade to copy first
  /// ([GuardUpgradeFiles]).
  static Future<String> path() async => (await _file()).path;

  static Future<void> save({
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  }) async => _write(await _file(), seed: seed, from: from, password: password);

  static Future<void> _write(
    File file, {
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  }) async {
    // Encrypted from bytes, with no string of the whole file
    // ([WalletFileCrypto.encryptJsonToBase64]).
    final body = {
      'v': _currentVersion,
      'format': seed.format.name,
      'mnemonic': seed.mnemonic,
      if (seed.passphrase.isNotEmpty) 'passphrase': seed.passphrase,
      'restore': from.toJson(),
    };
    await writeStringAtomic(file, await WalletFileCrypto.encryptJsonToBase64(body, password));
  }

  // ----- Replacing the seed, for a new wallet -----
  //
  // A restore or a new wallet changes several files, and the app can be killed
  // between any two. The stored seed decides which wallet there is: until it is
  // replaced the old wallet is whole, and once it is, everything missing can be
  // made from it. So the new seed is written beside it first ([stage]) and takes
  // its place in one rename ([commitStaged]). The names say how far it got
  // (`WalletManager` reads them at the next start):
  //
  //   master_seed.new        not replaced yet: go back to the old wallet
  //   master_seed.undo       replaced, and being put back: go on with that
  //   master_seed.previous   the old seed, while either can still happen

  static Future<File> _beside(String suffix) async => File('${await path()}.$suffix');

  /// Writes the new seed beside the old one, changing nothing yet.
  static Future<void> stage({
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  }) async => _write(await _beside('new'), seed: seed, from: from, password: password);

  static Future<bool> isStaged() async => (await _beside('new')).exists();

  /// Keeps a copy of the seed there is, for [undo]. None is kept when there is
  /// none.
  static Future<void> keepPrevious() async {
    final previous = await _beside('previous');
    final file = await _file();
    if (await file.exists()) {
      await writeFileAtomic(previous, await file.readAsBytes());
    } else if (await previous.exists()) {
      await previous.delete();
    }
  }

  /// The staged seed takes the old one's place, in one step.
  static Future<void> commitStaged() async => (await _beside('new')).rename((await _file()).path);

  /// Forgets a staged seed, and the copy of the one it was to replace, which is
  /// still in place.
  static Future<void> dropStaged() async {
    await _deleteBeside('previous');
    await _deleteBeside('new');
  }

  static Future<bool> isUndoing() async => (await _beside('undo')).exists();

  /// Puts the old seed back after [commitStaged]: the copy [keepPrevious] made,
  /// or none when there was none. Cut short, it is run again from the start;
  /// [undone] ends it, once everything that goes back with the seed has.
  static Future<void> undo() async {
    await writeFileAtomic(await _beside('undo'), const []);
    final previous = await _beside('previous');
    if (await previous.exists()) {
      await writeFileAtomic(await _file(), await previous.readAsBytes());
    } else {
      final file = await _file();
      if (await file.exists()) await file.delete();
    }
  }

  static Future<void> undone() async {
    await _deleteBeside('undo');
    await _deleteBeside('previous');
  }

  /// The new wallet is complete: the seed it replaced, if there was one, is set
  /// aside ([AsideFiles]).
  static Future<void> releasePrevious({required String stamp}) async {
    final previous = await _beside('previous');
    if (await previous.exists()) await previous.rename(AsideFiles.nameFor(await path(), stamp));
  }

  static Future<void> _deleteBeside(String suffix) async {
    final file = await _beside(suffix);
    if (await file.exists()) await file.delete();
  }

  /// Decrypts and returns the stored seed, or null when no file exists.
  ///
  /// Throws on a decryption or format error, which the caller should treat as
  /// "wrong password".
  static Future<({SeedSource seed, RestorePoint from})?> load(String password) async {
    final file = await _file();
    if (!await file.exists()) return null;
    final blob = await file.readAsString();
    // Captured out here: static state does not cross into the spawned isolate.
    final kdf = WalletFileCrypto.kdf;
    return Isolate.run(() => _decrypt(blob, password, kdf));
  }

  static Future<({SeedSource seed, RestorePoint from})> _decrypt(
    String blob,
    String password,
    Pbkdf2Kdf kdf,
  ) async {
    final body = await WalletFileCrypto.decryptJsonFromBase64(
      blob,
      password,
      kdf: kdf,
    ) as Map<String, dynamic>;

    final mnemonic = body['mnemonic'] as String;
    final passphrase = body['passphrase'] as String? ?? '';

    // v1 predates the format tag and was always BIP39.
    final version = body['v'] as int? ?? 1;
    final formatName = version >= 2 ? body['format'] as String? : SeedFormat.bip39.name;

    final format = SeedFormat.values.firstWhere(
      (f) => f.name == formatName,
      orElse: () => throw FormatException('Unknown seed format: $formatName'),
    );

    final seed = switch (format) {
      SeedFormat.bip39 => Bip39Seed(mnemonic, passphrase: passphrase),
      SeedFormat.polyseed => PolyseedSeed(mnemonic, passphrase: passphrase),
      SeedFormat.moneroLegacy => MoneroLegacySeed(mnemonic, passphrase: passphrase),
    };

    // v3 stores the restore point; v1/v2 carried only a date.
    final restoreJson = body['restore'] as Map<String, dynamic>?;
    final from = restoreJson != null
        ? RestorePoint.fromJson(restoreJson)
        : RestorePoint.date(
            DateTime.tryParse(body['restore_date_iso'] as String? ?? '') ?? DateTime.now(),
          );

    return (seed: seed, from: from);
  }

  /// Deletes the seed and everything a restore cut short left beside it.
  static Future<void> delete() async {
    final file = await _file();
    if (await file.exists()) await file.delete();
    for (final suffix in ['new', 'undo', 'previous']) {
      await _deleteBeside(suffix);
    }
  }
}
