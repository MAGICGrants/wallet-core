# wallet_backup

The seed-keyed metadata backup: who each Monero payment went to, its
transaction key, the address book and the address labels, saved as many small
encrypted files in every location the user chooses. Pure Dart; the platform
locations (iCloud) and the screens are in `wallet_backup_platform`.

## Keys

```
seed ──► M          wallet_domain's SeedSecret, SeedPurpose.metadata (polyseed or BIP39)
M    ──► K          H_32[M]("Monero metadata backup v1")
K    ──► k_enc(e)   H_32[K]("encryption key" ‖ IntToBytes16(e))     encrypts every file
     ──► k_name     H_32[K]("naming key")                           names at a location
     ──► t_lws(e)   H_32[K]("LWS write token" ‖ IntToBytes16(e))    for the LWS location, later
```

`H_32` is Carrot's keyed BLAKE2b ("Monero" personalisation, length-prefixed
domain). Every step is a hash, so a quantum computer that can compute the view
and spend keys from an address learns nothing here. **25-word seeds have
no backup**: they are the spend key. The strings are fixed: changing one would
move every backup to a new key and folder. The security-key (FHSE) seed is not derived from `M`: it
has a string of its own, and for BIP39 the app's own label, while `M` is the same in both apps.

The keys are derived at unlock (PBKDF2 for polyseed and BIP39, off the UI
isolate), held in memory while the wallet is open, and wiped on a lock.
They are never written to disk. A lock, a delete and turning the backup off take
effect at once, whatever a location is doing: what was under way stops when it comes
back. One call to a location counts as failed after two minutes.

## Files

```
file      = version (1) ‖ key_epoch (u16 BE) ‖ nonce (24) ‖ XChaCha20-Poly1305(k_enc, AD = header)
plaintext = body_len (u32 BE) ‖ deterministic CBOR body ‖ zero padding
body      = {0: device id (16 B), 1: seq, 2: lamport, 3: created (Unix seconds),
             4: seen ([device id, seq] pairs), 5: records}
```

Every integer in the body is 0 to 2^63 − 1, so it fits an int64_t, and is
written in CBOR's shortest unsigned form; a reader rejects a file with any
other.

Every file is one change from one device: a payment, or what one sync
recorded. Readers merge them all, and no file replaces another, so devices
never overwrite each other's writes.

Every file is at least 1 KiB, rounded up with PADMÉ, at most 64 KiB. A reader
rejects an unknown version or epoch, a failed decryption, non-zero padding and a
body that is not canonical CBOR, and uses a file whole or not at all. Unknown
record types are kept byte for byte.

Records written by this version (registry in `lib/src/records.dart`):

| Type | Content | Merge |
|---|---|---|
| 1 outgoing payment | txid, account, fee, and per destination: address kind, public keys, amount, tx key (`r` and any additional keys for a legacy transaction), payment ID | union on txid |
| 3 contact | id, name, coin → address, lamport, device id, deleted | last writer wins on (lamport, device id) |
| 4 address label | coin, address, label, lamport, device id, deleted | last writer wins on (lamport, device id), per (coin, address) |

Names: `c-<device>-<seq>` locally; elsewhere `b32(H_16[k_name]("file name" ‖ plain))`
inside a folder named `b32(H_16[k_name]("folder name"))`.

XChaCha20-Poly1305 is libsodium's `crypto_aead_xchacha20poly1305_ietf_*`, from
fhse_native (`wfhse.h`), the library wallet_fhse also uses. The tests check it
against draft-irtf-cfrg-xchacha's vector and libsodium's own outputs, and check
`M` against independently computed vectors. They need fhse_native built for the
host: run `dart run tool/build_host_library.dart` in `packages/wallet_fhse`
first, or set `WALLET_FHSE_LIBRARY` to a build of it.

## Service

`MetadataBackupService` is wallet_domain's `MetadataBackup` seam. The app
installs it (through `wallet_backup_platform`) on the UI isolate.

- **Opt-in.** Off until the user turns it on (`setEnabled`), and every location
  is off until the user turns that one on too. While off, nothing is written,
  not even the local copy or the device state, and no location is read; the
  service only holds the unlocked wallet's keys so it can be turned on without
  unlocking again. Turning it off turns every location off and deletes the
  local copy and the device state. The local copy is kept only while a
  location is on: the Backup screens turn the backup off again once the last
  location goes, and after saving or importing a file with none on. Deleting
  the wallet also forgets the switches. It is off by default because anyone
  with the seed and a copy can read who the user paid, a cost the user should
  choose.
- **Only the user deletes a backup.** The one way a location's files are
  deleted is the user's delete for that location (`deleteFromLocation`:
  "Delete the iCloud Copy", "Delete the Android Backup Copy"), or, for a sync
  folder, the user deleting them in the folder. Otherwise:
  - Turning a location on reads what is there and adds what it lacks. It
    never removes a file or replaces one (a different file under one of our
    names is left as it is).
  - Turning a location off only stops adding. Its files stay, and Android
    backup keeps carrying an on-device location's. A sync folder turned off is
    also forgotten (its access given up); its files stay in it.
  - Turning the whole backup off (also when the last location is turned
    off, and after saving or importing a file with none on) and deleting the
    wallet remove only the app's own local copy and device state, never a
    location's files, the wallets or the address book. That covers a copy
    Android restored to a location the user never turned on.
  - A saved backup file is the user's: it is written under a new name (the
    date and time) and never touched again, and importing one only reads it.
- **Writing.** Each write is one file: a payment, or everything one sync
  records (its address-book changes, or the payments a history scan
  backfills). The seq is saved first, the file goes to the local copy
  (temporary name, flushed, renamed), then to every enabled location. Payment
  files reach iCloud and the sync folder after a random delay of up to 10
  minutes.
- **Payments.** `MoneroWallet.commitTx` hands the payment over straight after
  the broadcast, with the key read from the wallet. A history scan also records
  every outgoing payment this wallet built that has no record yet, including
  ones from before the backup existed. monero_c does not give a pending
  transaction's keys, so the record is written right after the broadcast, not
  before it.
- **Address book: only changes made while syncing travel.** A device that is
  syncing merges three ways: what its address book held at the last sync is the
  base (in the device state), so an edit or deletion made here becomes a new
  version, which wins, and a change made elsewhere is applied here (through
  `ContactsSync`, which an open `ContactModel` takes in memory). A change
  that could not be stored here (the address book could not be written) stays
  out of the base and is applied again by the next sync, so it never reads as
  a deletion or edit made here. A device that
  *joins* (its first sync, a restore, or a location turned on when none was)
  has no base and cannot tell its own changes from a stale copy. It takes the backup's
  version of every contact the backup knows, deletions included, and adds only
  contacts the backup has never seen:

  | While this device was not syncing | After it joins |
  |---|---|
  | A contact was deleted or edited elsewhere (while that device synced) | Deleted or edited here too |
  | A contact was added here | Added to the backup |
  | A contact was deleted or edited here | Back as the backup has it |

  So every copy converges on what was synced, and a copy that was off can add
  contacts but never undo a synced change. The join waits until every enabled
  location has been read, so an unreachable location cannot make an old copy
  look new. Nothing is kept while the backup is off.

  With every location off but the backup on (only for the length of saving
  or importing a file), the address book does not sync: nothing changed here is
  recorded, so nothing can travel later, and the next location turned on joins.
  A saved file carries the address book as it is then, under a device id of its
  own and a Lamport clock kept in the preferences (`exportLamportPrefKey`), so a
  newer file's contacts win over an older one's; importing a file applies it as
  a join applies the backup.
- **Address labels: the address book's rules, per address.** A label is what
  the user called one of their own used receive addresses (a Monero
  subaddress, a Bitcoin receive address) on Receive's Labeled tab. Each is
  record type 4, identified by `(coin, address)` rather than an id, so two
  devices that label the same address converge on one label, and removing a
  label writes a deletion. They sync exactly as contacts do, with a base of
  their own in the device state (`labels`, `labelsJoined`): three-way while
  syncing, a join after a restore or with a location turned back on, nothing
  recorded with no location on, and a saved file carrying them as they are
  then. A device state written before labels existed has no label base, so
  that device joins: the backup's labels win, and it adds only ones the backup
  never saw. Applied labels go through `AddressLabelsSync` (an open
  `AddressLabelModel` takes them in memory); one longer than the app saves
  (`maxAddressLabelLength`) is cut to that, and a blank one is not applied, so
  the next sync records the removal. Labels are every coin's, as contacts are:
  they name addresses, not payments, and carry no key material.

  They are a new record type, not a field on another, so a wallet that
  predates them keeps every label record byte for byte and passes it on: a
  field it did not know on a record it did would be dropped the first time it
  wrote that record. The device state stays `v: 1`: its new keys default when
  missing, and an older wallet reading a newer state ignores them.
- **Reading.** On open, on resume, every 5 minutes, after every change, and a
  few seconds after a location that watches its folder (the sync folder)
  reports one: list each location, open anything new, merge, apply, upload
  what is missing. A file that fails to open is set aside until the next
  unlock, except at a location where files can show up before they are whole
  (`retryUnreadable`: a sync app's empty placeholder, a copy still arriving),
  where it is read again at every sync.
- **Restore.** A new device id, then every enabled location is read. With the
  backup off, nothing is read until the user chooses to import: after a
  restore, `findBackups` looks in each location without writing or turning
  anything on, and the backup is turned on only with the locations where one
  was found (`wallet_backup_platform`'s "Import Wallet Data" screen). A wallet's history
  takes destinations and keys from the backup for payments it lost
  (`CryptoWallet._withCarriedFields`). The report lists unreadable files,
  sequence gaps, and payments with two different records.
- **Export.** `exportBundle` gives every encrypted file in one file
  (`u32 length ‖ file`, repeated; no names, no magic) for anywhere else;
  `importBundle` reads one back. With no location on, the copy they use lasts
  only for that step: turning the backup on records every past payment from
  the wallets' history, so a saved file is complete. After an import,
  `carryImportIntoWallets` hands every payment to each wallet to keep
  (`CryptoWallet.keepPaymentDetails`): Monero keeps them in the wallet file as a
  cache attribute (`magic.keptPayments`, txid -> key and destinations), in node
  and LWS mode alike, and each payment shows them once the wallet has synced it.
  A TODO there notes the next step: handing the keys to wallet2 itself with a
  `set_tx_key` binding in monero_c.

## Where the backup goes

The user turns on one or more automatic locations, and can save a backup file
at any time. They do different jobs:

| | Keeps up with every change | Shares changes between devices in use | Restores a new or reinstalled device |
|---|---|---|---|
| **iCloud** (iOS) | Yes | Yes, between iPhones and iPads on one Apple ID | Yes |
| **Android backup** | About once a day, once the phone's own backup is set up | **No** | Yes |
| **Sync folder** (every platform) | Yes | Yes, once a sync app or a network drive shares the folder | Yes |
| **Backup file** (manual) | No: a snapshot | No | Yes, imported by hand |

### Android backup: where the copy goes

**The app uploads nothing itself.** It writes the encrypted backup files to a
specific folder on the phone. The phone's own backup service copies that folder,
so **the phone decides where the copy goes**, not the app. It makes no difference
whether the app came from Google Play, F-Droid or GitHub.

| | Most Android phones | GrapheneOS |
|---|---|---|
| **Backup service** | Google's | Seedvault, part of the system |
| **Where the copy goes** | The user's Google account | Where the user chose in Seedvault: a USB drive, a WebDAV server such as Nextcloud, or another storage app |
| **Does Google get it?** | Yes, encrypted | No. Google's backup cannot run there, even with sandboxed Google Play installed: Android accepts only a backup service built into the system |
| **Encrypted again by the service** | Yes, with the phone's screen lock (Android 9 and later) | Yes, with a 12-word recovery code that Seedvault makes |
| **When** | About once a day, when the phone is idle and on Wi-Fi | Once a day, while charging and not on mobile data, unless the user changes that; or at once with "Backup now" |
| **Backups kept** | Only the latest | Several: the last three days', and the newest of each of the last two weeks |
| **Size limit** | 25 MB for each app | 3 GiB for each app, so the app's warning about 25 MB does not apply |

If the phone's backup is off, **nothing leaves the phone**, even with Android
Backup on in the app: the files only wait in their folder. The app does not
check, so it cannot warn about this.

#### On GrapheneOS

1. **Set up Seedvault first:** the phone's Settings > System > Backup. It is off
   until the user does this. Choose where backups go, and write down the 12
   words.
2. **Turn on Android Backup in the app:** Settings > Backup.
3. **Check that it ran:** "Backup status" in Seedvault should show a recent
   backup of the app. "Backup now" runs one at once.

**There are two sets of words, and a restore needs both.** Seedvault's 12 words
get the files back onto a phone. The wallet's own recovery phrase opens them.

To restore:

- **The app was reinstalled on the same phone:** Seedvault puts the files back by
  itself if its "Automatic restore" is on and it can reach the storage (a USB
  drive has to be plugged in).
- **A new phone:** restore the Seedvault backup with its 12 words, during the
  phone's setup or later from Seedvault's menu.

Then restore the wallet in the app from its recovery phrase, and choose "From
Android Backup" when it offers to import wallet data.

This describes GrapheneOS's
[own version of Seedvault](https://github.com/GrapheneOS/platform_packages_apps_Seedvault)
as of December 2026. Other systems that use Seedvault, such as CalyxOS, can
differ in the details.

#### Deleting the copy

Turning Android Backup off in the app only stops adding files. "Delete the
Android Backup Copy", shown there once it is off, removes this wallet's files
from the folder on the phone, and the phone's next backup no longer has them:

- **Google's backup** keeps only the latest copy, so that next backup replaces
  the one with the files.
- **Seedvault** also keeps earlier backups, which still have the files until it
  removes them: within about two weeks, as long as backups keep running. To be
  rid of them sooner, delete Seedvault's backups where they are stored, which
  deletes the whole phone's backups there.

### Android backup restores; it does not sync

Android's Auto Backup is a backup of the app's files, not a sync service,
whichever service keeps it:

- Each phone has a **separate copy**.
- The app cannot make a backup run.
- A copy is **put back only when the app is installed**: on a new phone, or
  after a reinstall. A running app can never read another device's copy, and
  cannot ask for a restore.

So two Android phones in use at once never see each other's changes; the
second one gets them only when the app is installed on it again. It is a good
safety net (it brings everything back on a new phone, and where Google's backup
is already on there is nothing else to set up), but not a way to keep devices in
step. Android has no built-in equivalent of iCloud for apps; the sync folder is
the way here.

### The sync folder: what the user sets up

The app writes every change to a folder the user chooses and watches it for
files other devices add. The app does not copy the folder anywhere: on its own
it is just a second copy on the same device, lost with the device. It becomes
a backup once something else keeps it:

1. **Something that copies the folder off the device.** Either a folder sync
   app that syncs it, both ways, with the user's other devices (Syncthing,
   on Android Syncthing-Fork; or an app such as Dropsync, Autosync, FolderSync,
   MEGA or Synology Drive for a cloud or NAS), or, on a desktop OS, a folder
   on a network drive (NAS).
2. **The folder, chosen in the app:** Settings > Backup > Sync Folder. On
   Android, a folder such as `Documents/Skylight Backup` (not the storage
   root or `Download` itself, which Android does not offer). Each wallet's
   files go in a subfolder named from its seed; a file renamed there is no
   longer read.
3. **Each other device pointed at its copy of that folder** in the same way.
   After restoring a wallet, "Import Wallet Data" offers "From a Sync Folder".
4. **The sync app kept running:** on Android, with battery optimization off for
   it. Check how it handles deletions: some (FolderSync) do not sync them
   unless told to, so a file deleted on one device comes back.

Changes reach other devices as fast as the sync app brings them, while the
wallet is open there. The sync app or the NAS does the networking, outside the
app's Tor, and sees what any storage location sees (below); a closed-source
sync app with ads or analytics (Dropsync and Autosync include some) also
reports to those. Two apps pointed at the same folder share the backup of a
seed they both hold.

### Sync folder or backup file

- **The sync folder is automatic and continuous.** Every payment and contact
  change is written as it happens, and other devices' changes are read back,
  so the copy elsewhere is always current. It is what keeps devices in step,
  and it counts as an automatic backup for the security checklist.
- **The backup file is a one-time snapshot.** "Save a Backup File" puts
  everything the backup holds at that moment into one file, saved wherever the
  user picks (the share sheet on a phone, a save dialog on a desktop OS). It
  never updates: changes made after it are not in it, so it needs saving again
  to stay current. Nothing reads it until the user imports it. It suits an
  offline or archived copy, moving a backup between apps, and a device with no
  automatic location on.

They work together: the sync folder for everyday changes, a saved file now
and then for a copy kept apart from every device and sync service.

## What a storage location can see

The files are encrypted and their names hashed, so a location cannot read who
was paid, a transaction key or a contact; without the seed nothing in them
opens. Anyone with the seed and the files can read all of it. What a location
can still see:

- **Whose files they are.** iCloud and Google's Android backup keep them under
  the user's Apple or Google account, and the operating system uploads them
  outside Tor, from the device's own network address. Seedvault (GrapheneOS)
  uploads outside the app's Tor too when it backs up to a server; with a USB
  drive, nothing goes over a network. A sync folder's files are seen by the sync
  app and wherever it sends them (a cloud account, a NAS; Syncthing's relay and
  discovery servers see only which devices connect), and that traffic is outside
  Tor too.
- **Which app.** Each app has its own iCloud container and Android package, so
  Apple or Google knows Skylight or Spice is in use. A sync folder says so only
  through the name the user gives it. Seedvault encrypts app and file names along
  with everything else, so its storage sees only the sizes and times of its own
  encrypted files, for the whole phone together. Sizes can still hint at which
  apps are installed. The wallet's folder name and number of files, below, are
  not visible there.
- **That the files belong to one wallet.** The folder name comes from the seed,
  so it is the same on every device and never changes: the location can link a
  wallet's files across devices and over time, though not to its addresses.
- **How much happens.** Each sent payment is one file, and so is each sync
  that changed the address book (all its edits together) or backfilled
  payments. Files are deleted only when the user deletes them there, so their
  count roughly tracks payments and editing sessions.
- **Roughly when.** Upload times. A payment's file reaches iCloud or the sync
  folder after a random delay of up to 10 minutes; contact changes are not
  delayed. Android backup runs about once a day, which blurs timing there.
- **Roughly how much a file holds.** Files are padded to at least 1 KiB and
  rounded up with PADMÉ, so a size says only roughly how many records it
  carries.
- **A saved backup file** shows the same through its size, wherever it is
  kept.

A location can also **withhold files**: leave some out, or show an older set.
The encryption is authenticated, so it cannot forge or change a file, but a
device that restores or joins from it then misses what those files held:
payments, and newer versions of contacts, so its address book can show an older
version of a contact, or one deleted since. The restore report shows some of it:
a file missing from the middle of a device's run (a sequence gap), or past the
last one here that another device's files show it saw. Files a location
withholds from the end, before anyone saw them, cannot be told from files never
written; a second location holding the same files is the remedy.

## Not yet supported

- **Compaction.** The backups can be periodically compacted to reduce storage use.
- **Backup to LWS.** The intent is to support using a LWS as a backup location.
- **Transaction notes, incoming annotations, settings.**
- **Testnet and stagenet payments.** Only mainnet Monero payments are backed
  up; contacts and address labels are kept for every coin.
