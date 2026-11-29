import 'dart:async';

import 'package:wallet_domain/wallet_domain.dart' show WalletManager;
import 'package:wallet_infra/wallet_infra.dart';

/// Announces incoming payments as soon as a wallet's history grows, instead of
/// on the next 30-second tick of the Continuous Sync service.
///
/// A Monero light wallet with the server's feed hears of a payment within a
/// second of the server, and its change notice makes the wallet read itself at
/// once; this is what turns that into a notification at once too. The tick
/// still announces as before, which covers what a count misses (a payment
/// that confirms, or one that replaces another at the same length).
///
/// The count is a cheap gate, so unrelated changes (a height, a balance) do not
/// reach the keystore. [WalletManager.notifyNewIncomingTxsAll] decides what to
/// announce: hash-based, it never announces a payment twice, and it respects
/// the notifications setting.
class IncomingTxWatch {
  /// Watches [manager] until [dispose]. Announces only while [enabled] says
  /// so (default: always).
  IncomingTxWatch(this.manager, {bool Function()? enabled}) : _enabled = enabled ?? _always {
    _count = _total();
    manager.addListener(_onChange);
  }

  final WalletManager manager;
  final bool Function() _enabled;
  late int _count;

  static bool _always() => true;

  int _total() => manager.allWallets.fold<int>(0, (sum, w) => sum + w.txHistory.length);

  void _onChange() {
    final count = _total();
    final grew = count > _count;
    // Down as well as up: a wallet closed, and the next one to open counts
    // from there.
    _count = count;
    if (!grew || !_enabled()) return;
    unawaited(
      manager.notifyNewIncomingTxsAll().catchError((Object e) {
        log(LogLevel.warn, '[FG sync] notifying new transactions failed: $e');
      }),
    );
  }

  void dispose() => manager.removeListener(_onChange);
}
