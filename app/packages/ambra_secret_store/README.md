# ambra_secret_store

Ambra's own secret store on Android. It keeps the recovery phrase and the records that stand for
funds, so a single storage plugin's two modes never decide what a read returns. It also reads, once
and without writing anything, what the earlier storage plugin (flutter_secure_storage 9.2.4) left on
the phone, so the app can bring it over.

- **Keys.** One keystore AES-256-GCM key per store wraps one random 256-bit data key, kept in the
  store's directory with a check value. Values are sealed in the app's process with AES-256-GCM and a
  fresh IV each. The keystore key needs no user authentication and no unlocked device, because the
  background job runs while the phone is locked.
- **Directories.** Under the app's files directory, `secret_store/`: the current store is the highest
  `secure.<n>/`; every new store is built as `staging.<n>/` and renamed once its key, its check value
  and any imported values are written; a staging directory that was not renamed is discarded at the
  next start. A store set aside is `aside.<n>/`. A key is made only when its alias (`ambra.store.<n>`)
  is absent; an alias, a key file or a directory is never replaced.
- **Names.** A value's file is named by the hex SHA-256 of its name, so a name of any length or
  character fits. The name is sealed inside the value and checked at every read; two names that met
  under one file name would read as damaged, never as each other.
- **Writes.** Seal, write a uniquely named temporary file, sync it, read it back, rename it over the
  value's file, sync the directory, return. A returned write survives a kill and a power cut.
- **Reads.** The value, nothing, or an error told apart: *unavailable* (no key, the unwrap fails, the
  check value does not open, or any file or listing fails to read) or *damaged* (the file does not
  open under a key whose check value does). Only a file that does not exist is "nothing". A write or a
  delete over a value that read as damaged or unavailable is refused; a damaged value is only renamed
  aside, on the person's act, and the listing shows values set aside.
- **Several changes as one commit.** `commit` writes a journal of every write and delete (sealed, synced,
  read back, renamed: the rename is the commit), applies it, then removes it. Every read, write, listing
  and commit of any opening first applies a journal it finds, under the lock; a kill leaves all of the
  changes or none, and one that cannot be applied after unsealing leaves that opening closed and answers
  *commit pending* (as does a directory sync failure after a value rename; an unsealable journal stays
  *unavailable*), never half-applied.
- **One lock.** A process-wide lock and, inside it, an exclusive file lock on `secret_store/lock`, so
  neither two engines nor two processes interleave. While `secret_store/importing` exists, every call
  but the import's own is answered *not ready*.
- **Engines.** Every Flutter engine of the app registers the plugin. An engine that declares itself
  read-only (`SecretStoreReader.declare()`, the background job's) is refused every call that changes
  the store.
- **The earlier storage.** `readPluginFiles` parses the earlier plugin's two preference files as text
  (a whole main file, else its backup), decrypts their entries with the keystore keys they were sealed
  with (never making one), and reads the trade lists' plain files. Whatever does not read is returned
  as unread, never as absent; each readable-name entry says whether the earlier plugin's own next start
  would move it (its move stops at the first entry it cannot decode). `importCommit` then writes a copy of
  every one of those files, and the import's values, into a new store.
- **The earlier plugin never runs on Android.** It stays registered (the plugin list is shared with iOS),
  and any call of it in its encrypted mode runs its move, `checkAndMigrateToEncrypted`, which puts every
  entry of its fallback store over the encrypted value under the same name (ambra#300). `ReleasedPluginGate`
  answers every call on its channel with an error instead; each engine the app makes closes it right after
  its plugins are registered: `MainActivity` in `configureFlutterEngine`, right after
  `GeneratedPluginRegistrant.registerWith(flutterEngine)`, and `LeafSyncWorker` right after making its
  engine, before it calls `executeDartEntrypoint`. The import is then the only move, and where both copies of
  a setting or a record list read and differ it keeps the encrypted value live and the fallback one beside it
  (Dart, `value_rule.dart`).

Host tests run with `./gradlew :ambra_secret_store:testDebugUnitTest` from `app/android` (once
`flutter build apk --config-only` has made the Gradle wrapper). Debug builds carry a kill hook
(`src/debug`) used by the emulator proofs; release and profile builds carry a no-op of the same name.
