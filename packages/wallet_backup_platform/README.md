# wallet_backup_platform

The metadata backup's platform side (see `wallet_backup` for the format).

The backup is opt-in: off until the user turns it on in Settings > Backup, and
each location below is off until the user turns that on too. Until then
nothing is written anywhere, on the device or off it.

- **iOS:** the app's own iCloud container (`ICloudLocation`, with the Swift
  half in `ios/Classes`). No picker and no setup; needs iCloud Drive on. Files
  sit outside the container's Documents folder, so the Files app does not show
  them.
- **One iCloud container per app.** Skylight uses
  `iCloud.org.magicgrants.skylightwallet` and Spice
  `iCloud.org.magicgrants.spicewallet`, so the same recovery phrase in both
  apps does not share a backup through iCloud; the backup file moves one
  between them. Keep them separate: changing containers after release would be
  a migration.
- **Android:** Auto Backup. The files go to `<app dir>/metadata_backup/`
  (`app_flutter/metadata_backup/`), the one folder the app's backup rules
  include, and only while the user has this location on. The phone's backup
  service copies it about once a day and puts it back on install, before the
  first launch: Google's to the user's Google account, or Seedvault
  (GrapheneOS, CalyxOS) to storage the user chose in it. What differs between
  the two, and what the user has to set up, is in `wallet_backup`'s README,
  "Android backup: where the copy goes". Seedvault presents every backup to
  Android as a device-to-device transfer, so the apps' `<device-transfer>` rules
  apply there and not `<cloud-backup>`: both have to name this one folder.
  Turning the location off stops adding files; what is there stays, and Android
  keeps carrying it. So does a copy Android
  restored: nothing reads it while the location is off, and nothing deletes it
  (not Skip on the import screen, saving or importing a file, turning the
  backup off or deleting the wallet). Turning Android backup on
  reads it in; only "Delete the Android Backup Copy", in its card while it is
  off, removes it. It restores; it does not sync: each phone has its own copy,
  put back only when the app is installed, so phones in use never see each
  other's changes (`wallet_backup`'s README, "Where the backup
  goes"). No Kotlin for this one.
- **Sync folder, on every platform** (`SyncFolderLocation`): a folder the user
  chooses, meant to be kept in step with their other devices by a folder sync
  app (Syncthing and the like) or to sit on a network drive. Files are written
  to it as changes happen, and the wallet's subfolder is watched for files
  other devices add (as well as checked every 5 minutes and on resume). Files
  there can be seen before they are whole, so one that fails to open is read
  again at the next sync (`retryUnreadable`). Payments are delayed as for
  iCloud. One folder per app, for all its wallets; two apps pointed at the same
  folder share the backup of a seed they both hold.
  - *Android* (Kotlin, `SyncFolderChannel.kt`): the system folder picker and a
    persisted grant, which reads every file in the folder whoever wrote it, so
    the app needs no permission. One `DocumentsContract` query per listing,
    after asking the provider to refresh. A file is created only after
    checking its name is free, with the `application/octet-stream` type (no
    extension added), and removed again if the provider stored it under
    another name; a start of the same bytes (an empty or cut-short file) is
    completed. Changes are reported through an open listing's observer. A
    folder that cannot take new files is refused when picked.
  - *iOS* (Swift, `SyncFolder.swift`): the Files folder picker and a bookmark.
    Every read and write is coordinated, which also downloads a file another
    app's file provider holds only as a placeholder. Changes are reported by
    a file-system watch on the folder.
  - *macOS*: file_selector's open panel, then a security-scoped bookmark
    (`macos/Classes`) to open the folder again at each launch; files are read
    and written from Dart, and watched with `Directory.watch`.
  - *Windows and Linux*: file_selector's folder dialog and a path; files and
    watching as on macOS.

  Turning it on asks for the folder (a cancelled pick leaves it off), "Change
  Folder" picks another while it is on (read in full and given every file;
  `locationChanged`), and turning it off forgets the folder and gives up its
  access, leaving its files.
- **Everywhere:** saving the whole backup as one file (the share sheet on a
  phone, a save dialog on a desktop OS) and importing one.
- **The screens:** Settings > Backup (`MetadataBackupScreen`): the automatic
  locations as toggles in one box (with the sync folder's folder, status and
  "Change Folder" in its row while on), and the backup file below them, usable at
  any time and alongside them. There is no switch of its own: the copy on this device
  is kept only while a location is on, and turning the last one off deletes it,
  leaving iCloud's, Android backup's, every saved file, the wallets and the
  address book. With none on, saving a file or importing one uses the copy for
  that step alone. The only deletes of a
  location's files are its own links, "Delete the iCloud Copy" and "Delete the
  Android Backup Copy", each shown in its row while that location is off. Then "Import Wallet Data" after
  a restore from the seed (`ImportWalletDataScreen`, shown by
  `scheduleImportWalletData`), with three choices:
  - *From iCloud / Android Backup:* looks there first without writing
    anything (`findBackups`). Only if a backup is found is the backup turned on,
    with the location(s) it was found in; otherwise a pop-up says none was
    found and OK returns to the same screen, nothing turned on.
  - *From a Sync Folder:* the user picks the folder, which is looked in the
    same way. Only if a backup is found there is the backup turned on, with
    the sync folder; otherwise the folder is forgotten again.
  - *From a Backup File:* imports a backup file: its contacts go into the
    address book and its payment details into the wallets (for Monero, the
    wallet file), synced yet or not. Nothing else is kept, and every automatic
    location stays off.
  - *Skip:* nothing is kept until turned on in Settings > Backup.

  Never shown for a legacy 25-word Monero seed or a polyseed with an offset
  passphrase: they have no backup, so nothing is derived or looked for. Desktop
  has no other automatic location, so it offers the sync folder, the file and
  Skip. Strings are in
  `lib/src/l10n` (`BackupLocalizations`; regenerate with `flutter gen-l10n`).

The device state (device id, next seq, Lamport clock, the address-book base)
lives in `<app dir>/metadata_backup_state/`, which iOS is told to leave out of
the phone's own backups and Android's rules never include, so a phone restored
from a backup starts a new device id.

iCloud and Auto Backup are run by the operating system, so they ignore the
app's Tor setting; the Backup screen says so. A sync folder is local to the
app: the sync app or network drive behind it does the networking, outside the
app's Tor.

## What an app does

1. In `main()`, on the UI isolate: `MetadataBackupSetup.install(...)` with the
   app's name, iCloud container and export file name. Background isolates do
   not install it.
2. Add `BackupLocalizations.delegate`, route to `MetadataBackupScreen` from
   Settings, and call `scheduleImportWalletData(context, logo: …)`, with the
   logo its setup screens show, just before a restore from the seed leaves for
   the home screen.
3. **iOS.** In `Runner.entitlements`:

   ```xml
   <key>com.apple.developer.icloud-container-identifiers</key>
   <array><string>iCloud.org.magicgrants.<app></string></array>
   <key>com.apple.developer.icloud-services</key>
   <array><string>CloudDocuments</string></array>
   <key>com.apple.developer.ubiquity-container-identifiers</key>
   <array><string>iCloud.org.magicgrants.<app></string></array>
   ```

   and in `Info.plist`, `NSUbiquitousContainers` with
   `NSUbiquitousContainerIsDocumentScopePublic` false. The container must also
   be created in the Apple Developer account and added to the app's App ID. Each
   app has its own container (see above); never point two apps at one.
4. **Android.** `android:allowBackup="true"` with `android:fullBackupContent`
   (Android 11 and earlier) and `android:dataExtractionRules` (12 and later),
   each including only `app_flutter/metadata_backup/` in every section: a
   section left out is fully enabled for all app data, which would carry the
   encrypted seed store and wallet files along. `disableIfNoEncryptionCapabilities`
   is not set: the files are sealed already.
5. **macOS.** `com.apple.security.files.user-selected.read-write` in both
   entitlements files, for the save and open dialogs and the sync folder, and
   `com.apple.security.files.bookmarks.app-scope`, so the sync folder opens
   again at the next launch.
6. **Android, iOS, Windows, Linux:** nothing more for the sync folder. Android
   needs no permission: the user grants the folder itself.

## Testing on a device

- Android: `adb shell bmgr backupnow <package>`, then reinstall and restore the
  seed. Check what was backed up with `adb shell bmgr list sets` or by
  inspecting the backup transport; only `app_flutter/metadata_backup/` should
  be there.
- iOS: two devices on one Apple ID; send from one, unlock the other.
- Sync folder: two devices sharing a folder through Syncthing (on Android,
  Syncthing-Fork); turn the sync folder on in both, pointed at the shared
  folder, send or edit a contact on one, and watch it arrive on the other
  while open.

Tried so far (2026-10-29, Skylight, one device each): the sync folder on an
Android 16 emulator and an iOS 26.5 simulator. Android's picker refused the
storage root and took `Documents/Skylight Backup`; the Files picker took a new
folder in On My iPhone. On both, a new contact's file appeared in the folder at
once, and a file sealed by a second install and dropped into the folder showed
up in the address book within seconds, through the folder watch. The macOS
half type-checks but has not run; none of the other checks has been run yet.
