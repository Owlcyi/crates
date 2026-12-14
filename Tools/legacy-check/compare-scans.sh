#!/bin/zsh
# Compares the Swift scanner with the legacy Rust scanner on the same generated folder.
#
#   Tools/legacy-check/compare-scans.sh <new-work-folder> [bulk-file-count]
#
# 1. Generates content with make_scan_content.py.
# 2. Scans it into a new library.db with each scanner.
# 3. Compares the rows byte for byte (paths, names, extension, size, times, file ID, status)
#    and lists kind differences separately.
# 4. Each scanner rescans the other's database; both should find nothing to change.
# Everything happens inside <new-work-folder>. Requires `cargo build --release` in this folder.
set -euo pipefail

work=${1:?usage: compare-scans.sh <new-work-folder> [bulk-file-count]}
bulk=${2:-0}
here=${0:A:h}
package=$here/../../Packages/CratesCore
check=$here/target/release/legacy-check
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
# Optimised like the Rust side (cargo --release); -enable-testing lets the tests reach internal API.
swift_flags=(-c release -Xswiftc -enable-testing)

[[ -e $work ]] && { echo "refusing to use an existing folder: $work"; exit 2; }
mkdir -p $work/rust $work/swift $work/rust-rescans-swift $work/swift-rescans-rust
work=${work:A}

python3 -I $here/make_scan_content.py $work/content $bulk
# Built before timing, so the Swift time below is the scan, not the compiler.
(cd $package && swift build --build-tests $swift_flags >/dev/null)

echo "\n== Rust scan"
$check scan $work/rust/library.db $work/content

echo "\n== Swift scan"
(cd $package && CRATES_SCAN_DB=$work/swift/library.db CRATES_SCAN_CONTENT=$work/content \
    swift test $swift_flags --skip-build --filter scansAFolderIntoANewLibraryDatabase >/dev/null)
cat $work/swift/library.db.report

compare() {
    sqlite3 $1 <<SQL
ATTACH '$2' AS other;
SELECT 'only in $3: ' || quote(rel_path) FROM main.files a
    WHERE NOT EXISTS (SELECT 1 FROM other.files b WHERE b.rel_path = a.rel_path);
SELECT 'only in $4: ' || quote(rel_path) FROM other.files b
    WHERE NOT EXISTS (SELECT 1 FROM main.files a WHERE a.rel_path = b.rel_path);
SELECT 'differs: ' || quote(a.rel_path) || ' $3=' || quote(a.name) || ',' || quote(a.ext) || ',' || quote(a.size) || ','
       || quote(a.mtime) || ',' || quote(a.btime) || ',' || quote(a.fs_file_id) || ',' || a.status
       || ' $4=' || quote(b.name) || ',' || quote(b.ext) || ',' || quote(b.size) || ','
       || quote(b.mtime) || ',' || quote(b.btime) || ',' || quote(b.fs_file_id) || ',' || b.status
    FROM main.files a JOIN other.files b ON b.rel_path = a.rel_path
    WHERE a.name IS NOT b.name OR a.ext IS NOT b.ext OR a.size IS NOT b.size OR a.mtime IS NOT b.mtime
       OR a.btime IS NOT b.btime OR a.fs_file_id IS NOT b.fs_file_id OR a.status IS NOT b.status;
SELECT 'kind: ' || quote(a.rel_path) || ' $3=' || quote(a.kind) || ' $4=' || quote(b.kind) || ' uti=' || quote(b.uti)
    FROM main.files a JOIN other.files b ON b.rel_path = a.rel_path WHERE a.kind IS NOT b.kind;
SELECT 'rows: $3=' || (SELECT count(*) FROM main.files) || ' $4=' || (SELECT count(*) FROM other.files)
       || ', identical: ' || (SELECT count(*) FROM main.files a JOIN other.files b ON b.rel_path = a.rel_path
           WHERE a.name IS b.name AND a.ext IS b.ext AND a.size IS b.size AND a.mtime IS b.mtime
             AND a.btime IS b.btime AND a.fs_file_id IS b.fs_file_id AND a.status IS b.status);
SELECT 'roots: $3=' || (SELECT group_concat(quote(rel_path)) FROM main.roots) || ' $4=' || (SELECT group_concat(quote(rel_path)) FROM other.roots);
SQL
}

echo "\n== Rows (Rust vs Swift)"
compare $work/rust/library.db $work/swift/library.db rust swift

echo "\n== Rust rescans the Swift database"
cp $work/swift/library.db $work/rust-rescans-swift/library.db
[[ -e $work/swift/library.db-wal ]] && cp $work/swift/library.db-wal $work/rust-rescans-swift/library.db-wal
$check rescan $work/rust-rescans-swift/library.db

echo "\n== Swift rescans the Rust database"
cp $work/rust/library.db $work/swift-rescans-rust/library.db
[[ -e $work/rust/library.db-wal ]] && cp $work/rust/library.db-wal $work/swift-rescans-rust/library.db-wal
(cd $package && CRATES_RESCAN_DB=$work/swift-rescans-rust/library.db \
    swift test $swift_flags --skip-build --filter rescansAnExistingLibraryDatabase >/dev/null)
cat $work/swift-rescans-rust/library.db.report

echo "\n== Integrity after cross rescans"
for db in $work/rust-rescans-swift/library.db $work/swift-rescans-rust/library.db; do
    echo "$db: $(sqlite3 $db 'PRAGMA integrity_check') fts=$(sqlite3 $db "INSERT INTO fts_names(fts_names) VALUES('integrity-check'); SELECT 'ok';")" \
         "rows=$(sqlite3 $db 'SELECT count(*) FROM files') fts_rows=$(sqlite3 $db 'SELECT count(*) FROM fts_names')"
done
