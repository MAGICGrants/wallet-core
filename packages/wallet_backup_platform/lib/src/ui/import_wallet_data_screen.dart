import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:wallet_backup/wallet_backup.dart';
import 'package:wallet_ui/wallet_ui.dart';

import '../icloud_location.dart';
import '../l10n/backup_localizations.dart';
import '../setup.dart';
import '../sync_folder_location.dart';

/// After a restore from the seed: once the wallet's backup keys are ready,
/// asks whether to import wallet data ([ImportWalletDataScreen]).
///
/// Never for a legacy 25-word Monero seed, or a polyseed with an offset
/// passphrase: those have no backup, so the service derives no keys for them,
/// looks nowhere, and this shows nothing.
///
/// Call it just before leaving the restore screen. It captures the navigator
/// and the toast overlay from [context] then, and shows the screen over
/// whatever is up once the backup has opened. If the backup was already on
/// (its switches came back with the phone), it has read its locations by then,
/// so this only says what it found, unless that was nothing.
///
/// [logo] is the app's mark, as its other desktop setup steps show it.
void scheduleImportWalletData(
  BuildContext context, {
  required Widget logo,
  Duration timeout = const Duration(seconds: 30),
  @visibleForTesting MetadataBackupService? service,
}) {
  final backup = service ?? MetadataBackupSetup.service;
  if (backup == null) return;
  final navigator = Navigator.of(context, rootNavigator: true);
  final toast = BrandToast.of(context);
  final i18n = BackupLocalizations.of(context);

  unawaited(() async {
    final RestoreReport? report;
    try {
      report = await backup.restoreResult().timeout(timeout);
    } on TimeoutException {
      return;
    }
    if (!navigator.mounted) return;
    switch (backup.availability) {
      case BackupAvailability.open:
        break;
      // No backup for this seed: nothing to look for, nothing to ask.
      case BackupAvailability.legacySeed:
      case BackupAvailability.unsupportedPassphrase:
      case BackupAvailability.closed:
      case BackupAvailability.opening:
        return;
    }
    if (backup.enabled &&
        report != null &&
        (report.payments > 0 || report.contactsRestored > 0 || report.labelsRestored > 0)) {
      toast.show(
        i18n.backupRestoreFound(report.payments, report.contactsRestored, report.labelsRestored),
      );
      return;
    }
    await navigator.push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => ImportWalletDataScreen(logo: logo, service: service),
      ),
    );
  }());
}

/// "Import Wallet Data", after a restore from the seed. One choice is picked,
/// as in the setup steps before it, and Continue goes on with it; nothing is
/// picked at first.
///
/// - **From iCloud / Android Backup**: looks there first without writing
///   anything ([MetadataBackupService.findBackups]). Only when a backup is
///   found does it turn the backup on, with the location(s) it was found in.
///   Otherwise a pop-up says so and the user is back on this screen, with
///   nothing turned on.
/// - **From a Sync Folder**: the user picks the folder, which is looked in
///   the same way. Only when a backup is found there does the backup go on,
///   with the sync folder; otherwise the folder is forgotten again.
/// - **From a Backup File**: imports a backup file: its contacts go into the
///   address book, and its payment details into the wallets (for Monero, the
///   wallet file), synced yet or not. Nothing else is kept, and every automatic
///   location stays off; the user turns them on in Settings > Backup.
/// - **Skip**: nothing changes. The backup stays off until turned on in
///   Settings > Backup, and a copy Android restored is neither read nor
///   deleted.
///
/// Desktop has no other automatic location, so it offers the sync folder, the
/// file and Skip.
class ImportWalletDataScreen extends StatefulWidget {
  const ImportWalletDataScreen({
    super.key,
    required this.logo,
    this.service,
    this.pickFile,
    @visibleForTesting this.desktop,
  });

  /// The app's mark, on the desktop step's dark panel
  /// ([DesktopOnboardingScaffold.logo]).
  final Widget logo;

  /// The desktop step or the phone's; null goes by the host
  /// ([isDesktopLayout]).
  final bool? desktop;

  /// For tests; [MetadataBackupSetup]'s service, app name and file picker
  /// otherwise.
  final MetadataBackupService? service;
  final Future<Uint8List?> Function()? pickFile;

  @override
  State<ImportWalletDataScreen> createState() => _ImportWalletDataScreenState();
}

enum _Step { choose, looking, reading, done }

enum _Choice { location, syncFolder, file, skip }

class _ImportWalletDataScreenState extends State<ImportWalletDataScreen> {
  _Step _step = _Step.choose;

  /// Null until one is picked.
  _Choice? _choice;
  String? _error;
  bool _fromFile = false;
  bool _nothingNew = false;
  int _payments = 0;
  int _contacts = 0;
  int _labels = 0;
  String? _turnedOnAt;

  /// Where [_Step.looking] looks, when not the platform's own locations.
  String? _lookingIn;

  MetadataBackupService get _service => widget.service ?? MetadataBackupSetup.service!;

  SyncFolderLocation? get _syncFolder =>
      _service.locations.map((c) => c.location).whereType<SyncFolderLocation>().firstOrNull;

  Future<void> _fromLocation(String where) async {
    final i18n = BackupLocalizations.of(context);
    setState(() {
      _step = _Step.looking;
      _lookingIn = null;
      _error = null;
    });
    var turnedOn = false;
    try {
      // The sync folder has its own choice: until one is picked, there is
      // nothing to look in.
      final probes = [
        for (final p in await _service.findBackups())
          if (p.id != SyncFolderLocation.locationId) p,
      ];
      final found = [
        for (final p in probes)
          if (p.found) p.id,
      ];
      if (found.isEmpty) {
        if (!mounted) return;
        setState(() => _step = _Step.choose);
        final unreachable = probes.any((p) => !p.available);
        await _notFound(unreachable ? i18n.importUnavailable(where) : i18n.importNotFound(where));
        return;
      }
      turnedOn = !_service.enabled;
      await _service.setEnabled(true, locations: found, reportRestore: true);
      final report = _service.lastRestoreReport;
      if (!mounted) return;
      setState(() {
        _step = _Step.done;
        _fromFile = false;
        _payments = report?.payments ?? 0;
        _contacts = report?.contactsRestored ?? 0;
        _labels = report?.labelsRestored ?? 0;
        _turnedOnAt = _locationNames(i18n, _service, only: found);
      });
    } catch (e) {
      if (turnedOn) await _service.setEnabled(false);
      if (!mounted) return;
      setState(() {
        _step = _Step.choose;
        _error = i18n.backupFailed('$e');
      });
    }
  }

  Future<void> _fromSyncFolder(SyncFolderLocation folder) async {
    final i18n = BackupLocalizations.of(context);
    try {
      if (!await folder.choose()) return;
    } on SyncFolderException catch (e) {
      setState(
        () => _error = e.code == 'read_only'
            ? i18n.backupSyncFolderReadOnly
            : i18n.backupFailed('$e'),
      );
      return;
    }
    final where = folder.folderName ?? i18n.backupSyncFolder;
    if (!mounted) return;
    setState(() {
      _step = _Step.looking;
      _lookingIn = where;
      _error = null;
    });
    var turnedOn = false;
    try {
      final probe = (await _service.findBackups()).firstWhere((p) => p.id == folder.id);
      if (!probe.found) {
        await folder.forget();
        if (!mounted) return;
        setState(() => _step = _Step.choose);
        await _notFound(
          probe.available ? i18n.importNotFound(where) : i18n.importUnavailable(where),
        );
        return;
      }
      turnedOn = !_service.enabled;
      await _service.setEnabled(true, locations: [folder.id], reportRestore: true);
      final report = _service.lastRestoreReport;
      if (!mounted) return;
      setState(() {
        _step = _Step.done;
        _fromFile = false;
        _payments = report?.payments ?? 0;
        _contacts = report?.contactsRestored ?? 0;
        _labels = report?.labelsRestored ?? 0;
        _turnedOnAt = where;
      });
    } catch (e) {
      if (turnedOn) await _service.setEnabled(false);
      await folder.forget();
      if (!mounted) return;
      setState(() {
        _step = _Step.choose;
        _error = i18n.backupFailed('$e');
      });
    }
  }

  Future<void> _fromBackupFile() async {
    final i18n = BackupLocalizations.of(context);
    final Uint8List? bytes;
    try {
      bytes = await (widget.pickFile ?? MetadataBackupSetup.pickFile)();
    } on FormatException {
      setState(() => _error = i18n.backupImportWrongWallet);
      return;
    }
    if (bytes == null || !mounted) return;
    setState(() {
      _step = _Step.reading;
      _error = null;
    });
    // On for the import alone: no location is turned on, so once its contacts
    // are in the address book and its payments in the wallets, nothing of it
    // is kept here.
    final wasOn = _service.enabled;
    try {
      if (!wasOn) await _service.setEnabled(true);
      final result = await _service.importBundle(bytes);
      final report = _service.lastRestoreReport;
      if (!wasOn) {
        await _service.carryImportIntoWallets();
        await _service.setEnabled(false);
      }
      if (!mounted) return;
      setState(() {
        _step = _Step.done;
        _fromFile = true;
        _nothingNew = result.added == 0;
        _payments = report?.payments ?? 0;
        _contacts = report?.contactsRestored ?? 0;
        _labels = report?.labelsRestored ?? 0;
      });
    } catch (e) {
      if (!wasOn) await _service.setEnabled(false);
      if (!mounted) return;
      setState(() {
        _step = _Step.choose;
        _error = e is FormatException ? i18n.backupImportWrongWallet : i18n.backupFailed('$e');
      });
    }
  }

  Future<void> _notFound(String message) {
    final i18n = BackupLocalizations.of(context);
    return showNoticeSheet(
      context: context,
      icon: Icons.cloud_off_outlined,
      title: i18n.importNotFoundTitle,
      body: message,
      closeLabel: i18n.importOk,
    );
  }

  void _close() => Navigator.pop(context);

  void _pick(_Choice choice) => setState(() => _choice = choice);

  /// What Continue does with the picked choice; null while none is.
  VoidCallback? _go(BackupLocalizations i18n) {
    final where = _locationNames(i18n, _service);
    final syncFolder = _syncFolder;
    return switch (_choice) {
      null => null,
      _Choice.location => where == null ? null : () => _fromLocation(where),
      _Choice.syncFolder => syncFolder == null ? null : () => _fromSyncFolder(syncFolder),
      _Choice.file => _fromBackupFile,
      _Choice.skip => _close,
    };
  }

  /// The ways on, as cards like the setup steps before this one.
  List<Widget> _choices(BackupLocalizations i18n, {required bool desktop}) {
    final where = _locationNames(i18n, _service);
    final options = [
      if (where != null)
        (
          _Choice.location,
          Icons.cloud_download_outlined,
          i18n.importFromLocation(where),
          i18n.importFromLocationNote(_locationNames(i18n, _service, short: true) ?? where),
        ),
      if (_syncFolder != null)
        (
          _Choice.syncFolder,
          Icons.folder_open_outlined,
          i18n.importFromSyncFolder,
          i18n.importFromSyncFolderNote,
        ),
      (_Choice.file, Icons.description_outlined, i18n.importFromFile, i18n.importFromFileNote),
      (_Choice.skip, Icons.arrow_forward, i18n.importNo, i18n.importNoNote),
    ];
    return [
      for (final (i, (choice, icon, title, note)) in options.indexed) ...[
        if (i > 0) SizedBox(height: desktop ? 10 : 9),
        if (desktop)
          OnboardingRadioCard(
            selected: _choice == choice,
            icon: icon,
            title: title,
            description: note,
            onTap: () => _pick(choice),
          )
        else
          ModeSelectCard(
            selected: _choice == choice,
            title: title,
            description: note,
            onTap: () => _pick(choice),
          ),
      ],
      if (_error != null) ...[
        const SizedBox(height: BrandSpacing.md),
        // Spoken as it appears.
        Semantics(
          container: true,
          liveRegion: true,
          child: Text(_error!, style: BrandText.body.copyWith(color: BrandColors.error)),
        ),
      ],
    ];
  }

  List<Widget> _working(String text) => [
    const SizedBox(height: BrandSpacing.xl),
    // The line under it says what is happening, and is spoken as it changes.
    const Center(child: ExcludeSemantics(child: CircularProgressIndicator())),
    const SizedBox(height: BrandSpacing.lg),
    Semantics(
      container: true,
      liveRegion: true,
      child: Text(text, style: BrandText.body, textAlign: TextAlign.center),
    ),
  ];

  List<Widget> _done(BackupLocalizations i18n) => [
    // The result, spoken as it appears.
    Semantics(
      container: true,
      liveRegion: true,
      child: SectionCard(
        label: i18n.importDoneTitle,
        icon: Icons.check_circle_outline,
        child: Text(
          _fromFile && _nothingNew
              ? i18n.backupImportNothingNew
              : i18n.backupRestoreFound(_payments, _contacts, _labels),
          style: BrandText.body,
        ),
      ),
    ),
    Padding(
      padding: const EdgeInsets.fromLTRB(4, BrandSpacing.sm, 4, 0),
      child: Text(
        _fromFile || _turnedOnAt == null
            ? i18n.importFileBackupNote
            : i18n.importLocationOn(_turnedOnAt!),
        style: BrandText.caption,
      ),
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final i18n = BackupLocalizations.of(context);
    // Back and Continue are the shared strings, looked up by locale so the
    // screen needs no delegate beyond the one that gives it its own strings.
    final ui = lookupWalletUiLocalizations(Localizations.localeOf(context));
    final desktop = widget.desktop ?? isDesktopLayout;
    final busy = _step == _Step.looking || _step == _Step.reading;
    final done = _step == _Step.done;
    final content = switch (_step) {
      _Step.choose => _choices(i18n, desktop: desktop),
      _Step.looking => _working(
        i18n.importLooking(_lookingIn ?? _locationNames(i18n, _service) ?? ''),
      ),
      _Step.reading => _working(i18n.importReading),
      _Step.done => _done(i18n),
    };
    // Once it is done, what to expect next.
    final about = done ? i18n.importScanNote : i18n.importIntro;
    final continueText = done ? i18n.importDone : ui.lwsSetupContinueButton;
    final onContinue = switch (_step) {
      _Step.choose => _go(i18n),
      _Step.looking || _Step.reading => null,
      _Step.done => _close,
    };
    return PopScope(
      canPop: !busy,
      child: desktop
          ? DesktopOnboardingScaffold(
              logo: widget.logo,
              title: i18n.importTitle,
              description: about,
              // After the numbered steps.
              step: 1,
              totalSteps: 1,
              showSteps: false,
              onBack: busy ? null : _close,
              continueLabel: continueText,
              continueEnabled: onContinue != null,
              onContinue: onContinue,
              content: ListView(
                // Where the cards of a numbered step start.
                padding: const EdgeInsets.only(top: 48),
                children: content,
              ),
            )
          : SetupStepView(
              onBack: busy ? () {} : _close,
              title: i18n.importTitle,
              subtitle: about,
              continueText: continueText,
              onContinue: onContinue,
              children: content,
            ),
    );
  }
}

/// The automatic locations by name ("iCloud", "Android Backup", or with
/// [short] "iCloud", "Android"), all of this platform's or those in [only];
/// null where there is none (desktop).
String? _locationNames(
  BackupLocalizations i18n,
  MetadataBackupService service, {
  Iterable<String>? only,
  bool short = false,
}) {
  final names = [
    for (final c in service.locations)
      if (only == null || only.contains(c.location.id))
        if (c.location.id == ICloudLocation.locationId)
          i18n.backupICloud
        else if (c.location.id == MetadataBackupSetup.autoBackupLocationId)
          short ? i18n.backupAndroidShort : i18n.backupAndroid,
  ];
  return names.isEmpty ? null : names.join(', ');
}
