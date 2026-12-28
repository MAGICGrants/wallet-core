import 'dart:io';

import 'package:wallet_infra/wallet_infra.dart';

/// Why a wallet's files did not open, could not be made, or could not be moved
/// from an earlier version of the app: one fixed word each, from the library
/// that keeps the files.
///
/// The code decides on these and never on an error's text, because what is
/// right for one is wrong for another: a wrong password is asked for again, a
/// damaged file is rebuilt from the recovery phrase, and a file the system
/// would not read is left exactly as it is.
enum WalletFileProblem {
  /// The files are whole, and under another password.
  wrongPassword('wrong_password'),

  /// There is no wallet there.
  missing('missing'),

  /// The file that holds the keys is damaged.
  damaged('damaged'),

  /// Written by a newer version of the app.
  newer('newer'),

  /// The system would not give the bytes, or the storage is full.
  io('io'),

  /// Another copy of the app has the wallet open.
  alreadyOpen('already_open'),

  /// A wallet is there already, where one was to be made.
  exists('exists'),

  /// None of an earlier version's files opens with this password.
  legacyUnreadable('legacy_unreadable'),

  /// The stored recovery phrase is not that of the earlier version's files.
  mismatch('mismatch'),

  /// Anything else: the message says what.
  other('other');

  const WalletFileProblem(this.word);

  /// The word the library uses for it.
  final String word;

  /// The problem [word] names; null for the empty word, which is no problem.
  /// A word this version does not know is [other], so nothing acts on it.
  static WalletFileProblem? fromWord(String word) =>
      word.isEmpty ? null : values.firstWhere((p) => p.word == word, orElse: () => other);

  /// Whether the wallet may be made again from a stored phrase that opened with
  /// the same password: its keys are damaged or gone, and nothing else is
  /// wrong. Every other problem leaves the files as they are.
  bool get canRebuild => this == damaged || this == missing;

  /// Whether typing the recovery phrase is a way on. Not where the files are
  /// fine and something else has to change first (the app's version, the
  /// storage, another copy of the app), nor on a [mismatch], where which of the
  /// two wallets is wanted is not known.
  bool get offersRestore => switch (this) {
    wrongPassword || missing || damaged || legacyUnreadable => true,
    newer || io || alreadyOpen || exists || mismatch || other => false,
  };
}

/// A wallet's files did not open, or could not be made. Thrown before anything
/// was written, so whatever was there is as it was.
class WalletFileException implements Exception {
  const WalletFileException(this.problem, [this.message = '']);

  final WalletFileProblem problem;

  /// The library's own words, for the log and for [WalletFileProblem.other].
  final String message;

  @override
  String toString() => 'WalletFileException(${problem.word})${message.isEmpty ? '' : ': $message'}';
}

/// The recovery phrase is not one the coin's library takes. Thrown before
/// anything was written. The screens match on these words.
class InvalidSeedException implements Exception {
  const InvalidSeedException();

  @override
  String toString() => 'Exception: Invalid mnemonic.';
}

/// What became of a wallet that was moved from an earlier version's files, for
/// the user to look at once ([CryptoWallet.pendingMigration]). Amounts are in
/// the coin's base units.
class WalletMigration {
  const WalletMigration({
    required this.oldTotal,
    required this.matched,
    required this.accepted,
    required this.notSent,
    required this.otherAccounts,
    this.unusedFiles = const [],
  });

  /// The last total the earlier version showed, or null when it is not known.
  final BigInt? oldTotal;

  /// Whether the total is [oldTotal], allowing for the payments made since.
  /// Null when there was no old total to compare.
  final bool? matched;

  /// Nothing was left out and the totals agreed, or the user said the wallet is
  /// right.
  final bool accepted;

  /// Coins this wallet shows and cannot send yet.
  final BigInt notSent;

  /// Coins in accounts of the same recovery phrase that this app does not keep.
  final BigInt otherAccounts;

  /// Files of the earlier version that were not used, by name.
  final List<String> unusedFiles;

  /// Whether the user has something to look at: another total, or something
  /// that did not come along. No total to compare is nothing to say by itself.
  bool get needsLook =>
      !accepted &&
      (matched == false ||
          unusedFiles.isNotEmpty ||
          notSent > BigInt.zero ||
          otherAccounts > BigInt.zero);
}

/// The mark a wallet's delete leaves until it is through.
///
/// `wallet_deleting` is written before anything of the wallet goes and removed
/// after the last of it has. While it is there the wallet does not count as
/// one, whatever is left of it, and the next start finishes the delete before
/// it asks whether there is a wallet. Without it, a delete cut short could
/// leave a file that brings the wallet back, or a lock screen in front of
/// nothing.
///
/// It holds the preference keys the app wanted cleared too, one on each line,
/// so that finishing the delete clears the same ones.
class WalletDeletion {
  WalletDeletion._();

  static const _markerName = 'wallet_deleting';

  static Future<File> _marker() async => File('${(await getAppDir()).path}/$_markerName');

  static Future<bool> isPending() async => (await _marker()).exists();

  static Future<void> begin({List<String> prefKeys = const []}) async =>
      writeStringAtomic(await _marker(), prefKeys.join('\n'));

  static Future<List<String>> prefKeys() async {
    try {
      final text = await (await _marker()).readAsString();
      return [
        for (final line in text.split('\n'))
          if (line.isNotEmpty) line,
      ];
    } catch (e) {
      log(LogLevel.warn, '[WalletDeletion] Could not read which settings go too: $e');
      return const [];
    }
  }

  static Future<void> done() async {
    final marker = await _marker();
    if (await marker.exists()) await marker.delete();
  }
}

/// Files set aside: renamed to `<name>.aside-<unix time>`, where nothing reads
/// them, because the user is restoring over a wallet that does not open. They
/// go with Delete Wallet and with nothing else.
class AsideFiles {
  AsideFiles._();

  static final _name = RegExp(r'\.aside-\d+$');

  /// A stamp for one set of files.
  static String newStamp() => '${DateTime.now().millisecondsSinceEpoch ~/ 1000}';

  static String nameFor(String path, String stamp) => '$path.aside-$stamp';

  /// Renames each of [paths] that exists.
  static Future<void> setAside(Iterable<String> paths, String stamp) async {
    for (final path in paths) {
      final file = File(path);
      if (await file.exists()) await file.rename(nameFor(path, stamp));
    }
  }

  /// Deletes every file set aside in the app's folder. A folder is not one of
  /// them: whoever set that aside deletes it.
  static Future<void> deleteAll() async {
    final dir = await getAppDir();
    if (!await dir.exists()) return;
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is File && _name.hasMatch(entry.path)) await entry.delete();
    }
  }
}
