# ambra_secret_store

Ambra's own secret store on Android. It keeps the recovery phrase and the records that stand for
funds, so a single storage plugin's two modes never decide what a read returns.

- **Keys.** One keystore AES-256-GCM key per store wraps one random 256-bit data key, kept in the
  store's directory with a check value. Values are sealed in the app's process with AES-256-GCM, a
  fresh IV each, the value's name as associated data. The keystore key needs no user authentication
  and no unlocked device, because the background job runs while the phone is locked.
- **Directories.** Under the app's files directory, `secret_store/`: the current store is the highest
  `secure.<n>/`; every new store is built as `staging.<n>/` and renamed once its key and check value
  are written; a store set aside is `aside.<n>/`. A key is made only when its alias
  (`ambra.store.<n>`) is absent; an alias, a key file or a directory is never replaced.
- **Names.** A value's file is the lowercase hex of its name's bytes; a name is 1 to 100 bytes.
- **Writes.** Seal, write a uniquely named temporary file, sync it, read it back, rename it over the
  value's file, sync the directory, return. A returned write survives a kill and a power cut.
- **Reads.** The value, nothing, or an error told apart: *unavailable* (no key, the unwrap fails, the
  check value does not open, a file does not read) or *damaged* (the file does not open under a key
  whose check value does). A write or a delete over a value that read as damaged or unavailable is
  refused; a damaged value is only renamed aside, on the person's explicit act.
- **Engines.** Every Flutter engine of the app registers the plugin; the engines are threads of one
  process and share one lock and one opened store. Attaching to an engine touches nothing on disk.

The design, and what the import from the earlier storage does, is in the Ambra design notes. Host tests
of the core run with `./gradlew :ambra_secret_store:testDebugUnitTest` from `app/android`.
