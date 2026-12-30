import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart' as intl;

import 'backup_localizations_en.dart';
import 'backup_localizations_pt.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of BackupLocalizations
/// returned by `BackupLocalizations.of(context)`.
///
/// Applications need to include `BackupLocalizations.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'l10n/backup_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: BackupLocalizations.localizationsDelegates,
///   supportedLocales: BackupLocalizations.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the BackupLocalizations.supportedLocales
/// property.
abstract class BackupLocalizations {
  BackupLocalizations(String locale)
    : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static BackupLocalizations of(BuildContext context) {
    return Localizations.of<BackupLocalizations>(context, BackupLocalizations)!;
  }

  static const LocalizationsDelegate<BackupLocalizations> delegate = _BackupLocalizationsDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegate, GlobalCupertinoLocalizations.delegate,
  /// and GlobalWidgetsLocalizations.delegate.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
        delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[Locale('en'), Locale('pt')];

  /// No description provided for @backupTitle.
  ///
  /// In en, this message translates to:
  /// **'Backup'**
  String get backupTitle;

  /// No description provided for @backupSeedWarningBold.
  ///
  /// In en, this message translates to:
  /// **'This does NOT back up your recovery phrase, which you still need to do separately or you could lose your funds.'**
  String get backupSeedWarningBold;

  /// No description provided for @backupSeedWarning.
  ///
  /// In en, this message translates to:
  /// **'This backs up additional data not stored on the blockchain, like certain transaction data, your address book, and your address labels.'**
  String get backupSeedWarning;

  /// No description provided for @backupSecurityNote.
  ///
  /// In en, this message translates to:
  /// **'The backup files are secure with quantum resistant encryption. They are encrypted with keys derived from your recovery phrase, so you can restore any backups with it. If you store your backups on a cloud service, they cannot see the contents of the backups, but they can see certain metadata which you may consider sensitive.'**
  String get backupSecurityNote;

  /// No description provided for @backupLegacySeed.
  ///
  /// In en, this message translates to:
  /// **'Encrypted backups aren\'t available for 25-word recovery phrases.'**
  String get backupLegacySeed;

  /// No description provided for @backupLegacyStepsIntro.
  ///
  /// In en, this message translates to:
  /// **'Please follow these steps to migrate to a modern wallet, which we recommend doing with two devices:'**
  String get backupLegacyStepsIntro;

  /// No description provided for @backupLegacyStep1.
  ///
  /// In en, this message translates to:
  /// **'Create a new wallet with a modern recovery phrase on another device.'**
  String get backupLegacyStep1;

  /// No description provided for @backupLegacyStep2.
  ///
  /// In en, this message translates to:
  /// **'Send the funds from this legacy wallet to your modern wallet.'**
  String get backupLegacyStep2;

  /// No description provided for @backupLegacyStep3.
  ///
  /// In en, this message translates to:
  /// **'Export your wallet data from this legacy wallet in an unencrypted CSV. Save this in a secure location along with your legacy recovery phrase.'**
  String get backupLegacyStep3;

  /// No description provided for @backupLegacyStep4.
  ///
  /// In en, this message translates to:
  /// **'Restore the modern wallet on this device.'**
  String get backupLegacyStep4;

  /// No description provided for @backupExportCsv.
  ///
  /// In en, this message translates to:
  /// **'Export Unencrypted CSV'**
  String get backupExportCsv;

  /// No description provided for @backupCsvExported.
  ///
  /// In en, this message translates to:
  /// **'History exported'**
  String get backupCsvExported;

  /// No description provided for @backupCsvExportFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not export the history'**
  String get backupCsvExportFailed;

  /// No description provided for @backupUnsupportedPassphrase.
  ///
  /// In en, this message translates to:
  /// **'Backup isn\'t available yet for recovery phrases with an offset passphrase.'**
  String get backupUnsupportedPassphrase;

  /// No description provided for @backupLocked.
  ///
  /// In en, this message translates to:
  /// **'Unlock your wallet to see its backup.'**
  String get backupLocked;

  /// No description provided for @backupOpening.
  ///
  /// In en, this message translates to:
  /// **'Opening your backup…'**
  String get backupOpening;

  /// No description provided for @backupLastChecked.
  ///
  /// In en, this message translates to:
  /// **'Checked {time}'**
  String backupLastChecked(String time);

  /// Title of the box that says what the backup holds; shown while a backup is on. Title Case.
  ///
  /// In en, this message translates to:
  /// **'Backed Up'**
  String get backupBackedUp;

  /// In place of backupBackedUp while no place that is on has everything. Title Case.
  ///
  /// In en, this message translates to:
  /// **'Not Backed Up Yet'**
  String get backupNotYet;

  /// Label over the number of payments in the backup. Title Case; short, three fit side by side.
  ///
  /// In en, this message translates to:
  /// **'Payments'**
  String get backupPaymentsCount;

  /// Label over the number of contacts in the backup. Title Case.
  ///
  /// In en, this message translates to:
  /// **'Contacts'**
  String get backupContactsCount;

  /// Label over the number of address labels in the backup. Title Case.
  ///
  /// In en, this message translates to:
  /// **'Address Labels'**
  String get backupLabelsCount;

  /// No description provided for @backupICloud.
  ///
  /// In en, this message translates to:
  /// **'iCloud'**
  String get backupICloud;

  /// No description provided for @backupICloudDescription.
  ///
  /// In en, this message translates to:
  /// **'iCloud backups are performed by your operating system and are not protected with Tor.'**
  String get backupICloudDescription;

  /// No description provided for @backupAndroid.
  ///
  /// In en, this message translates to:
  /// **'Android Backup'**
  String get backupAndroid;

  /// No description provided for @backupAndroidDescription.
  ///
  /// In en, this message translates to:
  /// **'For restoring on a new phone or after reinstalling. Does not sync between devices. Not protected with Tor.'**
  String get backupAndroidDescription;

  /// No description provided for @backupAndroidShort.
  ///
  /// In en, this message translates to:
  /// **'Android'**
  String get backupAndroidShort;

  /// No description provided for @backupSyncFolder.
  ///
  /// In en, this message translates to:
  /// **'Sync Folder'**
  String get backupSyncFolder;

  /// No description provided for @backupSyncFolderDescription.
  ///
  /// In en, this message translates to:
  /// **'Saves backups to a folder and watches for changes. Pair with a manual folder backup or sync (e.g. Syncthing).'**
  String get backupSyncFolderDescription;

  /// No description provided for @backupSyncFolderDescriptionNas.
  ///
  /// In en, this message translates to:
  /// **'Saves backups to a folder and watches for changes. Pair with a manual folder backup or sync (e.g. Syncthing), or pick a location on a network drive (NAS).'**
  String get backupSyncFolderDescriptionNas;

  /// No description provided for @backupSyncFolderChange.
  ///
  /// In en, this message translates to:
  /// **'Change Folder'**
  String get backupSyncFolderChange;

  /// No description provided for @backupSyncFolderUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Can\'t reach this folder. If it was moved or removed, choose it again.'**
  String get backupSyncFolderUnavailable;

  /// No description provided for @backupSyncFolderReadOnly.
  ///
  /// In en, this message translates to:
  /// **'That folder can\'t take new files. Choose another one.'**
  String get backupSyncFolderReadOnly;

  /// No description provided for @backupLws.
  ///
  /// In en, this message translates to:
  /// **'Light Wallet Server'**
  String get backupLws;

  /// No description provided for @backupComingSoon.
  ///
  /// In en, this message translates to:
  /// **'Coming soon'**
  String get backupComingSoon;

  /// No description provided for @backupStatusUpToDate.
  ///
  /// In en, this message translates to:
  /// **'Up to date'**
  String get backupStatusUpToDate;

  /// No description provided for @backupStatusPending.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 change waiting to upload} other{{count} changes waiting to upload}}'**
  String backupStatusPending(int count);

  /// No description provided for @backupStatusAwaiting.
  ///
  /// In en, this message translates to:
  /// **'Handed to iCloud; waiting for it to upload'**
  String get backupStatusAwaiting;

  /// No description provided for @backupStatusUnavailable.
  ///
  /// In en, this message translates to:
  /// **'iCloud Drive is off'**
  String get backupStatusUnavailable;

  /// No description provided for @backupStatusError.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t save there; will retry'**
  String get backupStatusError;

  /// No description provided for @backupAndroidLarge.
  ///
  /// In en, this message translates to:
  /// **'Android\'s copy is getting close to its 25 MB limit.'**
  String get backupAndroidLarge;

  /// No description provided for @backupFileSection.
  ///
  /// In en, this message translates to:
  /// **'Backup File'**
  String get backupFileSection;

  /// No description provided for @backupExport.
  ///
  /// In en, this message translates to:
  /// **'Save'**
  String get backupExport;

  /// No description provided for @backupExported.
  ///
  /// In en, this message translates to:
  /// **'Backup file saved'**
  String get backupExported;

  /// No description provided for @backupImport.
  ///
  /// In en, this message translates to:
  /// **'Import'**
  String get backupImport;

  /// No description provided for @backupImported.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{Imported 1 new change} other{Imported {count} new changes}}'**
  String backupImported(int count);

  /// No description provided for @backupImportNothingNew.
  ///
  /// In en, this message translates to:
  /// **'Nothing new in that file.'**
  String get backupImportNothingNew;

  /// No description provided for @backupImportWrongWallet.
  ///
  /// In en, this message translates to:
  /// **'That file isn\'t a backup of this wallet'**
  String get backupImportWrongWallet;

  /// No description provided for @backupFailed.
  ///
  /// In en, this message translates to:
  /// **'Something went wrong: {error}'**
  String backupFailed(String error);

  /// No description provided for @backupUnrecorded.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 sent payment has no backup record: it was sent from another wallet, or before backup was available.} other{{count} sent payments have no backup record: they were sent from another wallet, or before backup was available.}}'**
  String backupUnrecorded(int count);

  /// No description provided for @backupRestoreTitle.
  ///
  /// In en, this message translates to:
  /// **'Last Restore'**
  String get backupRestoreTitle;

  /// No description provided for @backupRestoreSummary.
  ///
  /// In en, this message translates to:
  /// **'{payments, plural, =1{Found 1 payment} other{Found {payments} payments}}; {contacts, plural, =1{restored 1 contact} other{restored {contacts} contacts}} and {labels, plural, =1{1 address label} other{{labels} address labels}}.'**
  String backupRestoreSummary(int payments, int contacts, int labels);

  /// No description provided for @backupRestoreUnreadable.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 file couldn\'t be read.} other{{count} files couldn\'t be read.}}'**
  String backupRestoreUnreadable(int count);

  /// No description provided for @backupRestoreGaps.
  ///
  /// In en, this message translates to:
  /// **'Some changes made on another device are missing. Open the wallet on that device so it can upload them.'**
  String get backupRestoreGaps;

  /// No description provided for @backupRestoreConflicts.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 payment has two different records; both are kept.} other{{count} payments have two different records; both are kept.}}'**
  String backupRestoreConflicts(int count);

  /// No description provided for @backupDeleteICloud.
  ///
  /// In en, this message translates to:
  /// **'Delete the iCloud Copy'**
  String get backupDeleteICloud;

  /// No description provided for @backupDeleteICloudBody.
  ///
  /// In en, this message translates to:
  /// **'Removes this wallet\'s backup from iCloud. The wallet and address book on this device are not affected.'**
  String get backupDeleteICloudBody;

  /// No description provided for @backupDeleteAndroid.
  ///
  /// In en, this message translates to:
  /// **'Delete the Android Backup Copy'**
  String get backupDeleteAndroid;

  /// No description provided for @backupDeleteAndroidBody.
  ///
  /// In en, this message translates to:
  /// **'Removes this wallet\'s files from Android backup on this device, so Android\'s next backup no longer carries them.'**
  String get backupDeleteAndroidBody;

  /// No description provided for @backupDeletedAndroid.
  ///
  /// In en, this message translates to:
  /// **'Android backup copy deleted'**
  String get backupDeletedAndroid;

  /// No description provided for @backupCancel.
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get backupCancel;

  /// No description provided for @backupDeleted.
  ///
  /// In en, this message translates to:
  /// **'iCloud copy deleted'**
  String get backupDeleted;

  /// No description provided for @backupRestoreFound.
  ///
  /// In en, this message translates to:
  /// **'Restored {payments, plural, =1{1 payment} other{{payments} payments}}, {contacts, plural, =1{1 contact} other{{contacts} contacts}}, and {labels, plural, =1{1 address label} other{{labels} address labels}} from your backup.'**
  String backupRestoreFound(int payments, int contacts, int labels);

  /// No description provided for @backupEnable.
  ///
  /// In en, this message translates to:
  /// **'Back Up Payment Details'**
  String get backupEnable;

  /// No description provided for @backupAutomaticSection.
  ///
  /// In en, this message translates to:
  /// **'Automatic (Recommended)'**
  String get backupAutomaticSection;

  /// No description provided for @backupManualSection.
  ///
  /// In en, this message translates to:
  /// **'Manual'**
  String get backupManualSection;

  /// No description provided for @backupFileDescription.
  ///
  /// In en, this message translates to:
  /// **'Manually save a snapshot anywhere you want.'**
  String get backupFileDescription;

  /// No description provided for @importTitle.
  ///
  /// In en, this message translates to:
  /// **'Import Wallet Data'**
  String get importTitle;

  /// No description provided for @importIntro.
  ///
  /// In en, this message translates to:
  /// **'If you have a backup file, you can restore it here. You can change these behaviors later in settings.'**
  String get importIntro;

  /// No description provided for @importFromLocation.
  ///
  /// In en, this message translates to:
  /// **'From {where}'**
  String importFromLocation(String where);

  /// No description provided for @importFromLocationNote.
  ///
  /// In en, this message translates to:
  /// **'If found, this also enables automatic {where} backups, which you can disable in settings.'**
  String importFromLocationNote(String where);

  /// No description provided for @importFromFile.
  ///
  /// In en, this message translates to:
  /// **'From a Backup File'**
  String get importFromFile;

  /// No description provided for @importFromFileNote.
  ///
  /// In en, this message translates to:
  /// **'This will not turn on automatic backups, which we suggest enabling in settings.'**
  String get importFromFileNote;

  /// No description provided for @importFromSyncFolder.
  ///
  /// In en, this message translates to:
  /// **'From a Sync Folder'**
  String get importFromSyncFolder;

  /// No description provided for @importFromSyncFolderNote.
  ///
  /// In en, this message translates to:
  /// **'If found, the same folder will be used for automatic backups, which you can disable in settings.'**
  String get importFromSyncFolderNote;

  /// No description provided for @importNo.
  ///
  /// In en, this message translates to:
  /// **'Skip'**
  String get importNo;

  /// No description provided for @importNoNote.
  ///
  /// In en, this message translates to:
  /// **'You can restore from automatic or manual backups later.'**
  String get importNoNote;

  /// No description provided for @importLooking.
  ///
  /// In en, this message translates to:
  /// **'Looking in {where}…'**
  String importLooking(String where);

  /// No description provided for @importReading.
  ///
  /// In en, this message translates to:
  /// **'Reading the backup file…'**
  String get importReading;

  /// No description provided for @importNotFoundTitle.
  ///
  /// In en, this message translates to:
  /// **'No backup found'**
  String get importNotFoundTitle;

  /// No description provided for @importOk.
  ///
  /// In en, this message translates to:
  /// **'OK'**
  String get importOk;

  /// No description provided for @importNotFound.
  ///
  /// In en, this message translates to:
  /// **'No backup of this wallet in {where}.'**
  String importNotFound(String where);

  /// No description provided for @importUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t reach {where}. Check that it\'s on for this device, then try again.'**
  String importUnavailable(String where);

  /// No description provided for @importDoneTitle.
  ///
  /// In en, this message translates to:
  /// **'Wallet Data Imported'**
  String get importDoneTitle;

  /// No description provided for @importScanNote.
  ///
  /// In en, this message translates to:
  /// **'Each payment\'s details appear as the wallet finishes scanning.'**
  String get importScanNote;

  /// No description provided for @importLocationOn.
  ///
  /// In en, this message translates to:
  /// **'Backup to {where} is on. You can turn it off in Settings > Backup.'**
  String importLocationOn(String where);

  /// No description provided for @importFileBackupNote.
  ///
  /// In en, this message translates to:
  /// **'Automatic backups are off. Save a backup file from Settings > Backup to keep a copy.'**
  String get importFileBackupNote;

  /// No description provided for @importDone.
  ///
  /// In en, this message translates to:
  /// **'Done'**
  String get importDone;
}

class _BackupLocalizationsDelegate extends LocalizationsDelegate<BackupLocalizations> {
  const _BackupLocalizationsDelegate();

  @override
  Future<BackupLocalizations> load(Locale locale) {
    return SynchronousFuture<BackupLocalizations>(lookupBackupLocalizations(locale));
  }

  @override
  bool isSupported(Locale locale) => <String>['en', 'pt'].contains(locale.languageCode);

  @override
  bool shouldReload(_BackupLocalizationsDelegate old) => false;
}

BackupLocalizations lookupBackupLocalizations(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return BackupLocalizationsEn();
    case 'pt':
      return BackupLocalizationsPt();
  }

  throw FlutterError(
    'BackupLocalizations.delegate failed to load unsupported locale "$locale". This is likely '
    'an issue with the localizations generation tool. Please file an issue '
    'on GitHub with a reproducible sample app and the gen-l10n configuration '
    'that was used.',
  );
}
