# Restoring a library from a backup

Crates copies a database before it first changes it, and again at most once a day after that. The copies are
complete, checked when they are made, and never deleted or overwritten by Crates.

## Where the backups are

```
~/Library/Application Support/dev.filelibrary.desktop/
  backups/app-20261214-094156Z.db                      ← the list of libraries (app.db)
  libraries/<library id>/backups/library-20261214-094156Z.db   ← one library (library.db)
```

The name is the time the copy was made, in UTC (`YYYYMMDD-HHMMSS` then `Z`). A `-2`, `-3`… suffix marks a second copy in
the same second. Files ending in `.partial` are unfinished copies from an interrupted backup; ignore them.

## Restoring by hand

1. **Quit Crates, and the legacy Tauri app ("Library") if you still use it.** Neither may have the database open.
2. Open the library's folder (`libraries/<library id>/`; the id is in the `libraries` table of `app.db`, or pick the folder
   whose `backups` hold the time you want).
3. Make a folder such as `replaced-before-restore` and **move** these into it, all of them that exist:
   `library.db`, `library.db-wal`, `library.db-shm`.
   Moving the `-wal` and `-shm` files matters: left next to a restored `library.db`, SQLite would try to apply them to it.
4. **Copy** the backup you want (for instance `backups/library-20261214-094156Z.db`) into the library folder and rename the
   copy to `library.db`. Keep the original in `backups/`.
5. Start Crates. It opens the restored file for reading only; it backs it up again before its first change, and brings its
   schema up to date (after a backup) right away if the backup is older.

`app.db` is restored the same way, in the data folder itself, with `backups/app-…db`.

Nothing is deleted in these steps: the replaced files stay in `replaced-before-restore` until you remove them.

## Restoring from code

`DatabaseBackup.restore(_:to:)` in `CratesCore` does the same: it verifies the backup first, moves the current
database and its `-wal`/`-shm` files to `backups/replaced-<time>-<id>/`, then copies the backup into place.
The app doesn't offer it in its interface yet.
