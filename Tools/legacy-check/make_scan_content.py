#!/usr/bin/env python3
"""Generates a folder of made-up files for comparing the Swift and legacy Rust scanners.

    python3 -I make_scan_content.py <new-folder> [bulk-file-count]

Covers what decides which rows exist and what they hold: NFC and NFD names, other unusual names,
hidden files, junk files, a Windows recycle bin, packages, symbolic links, a hard link, an empty
file, files without or with odd extensions, times before 1970 and with millisecond precision, deep
nesting, and an optional bulk of ordinary files for timing. Names are created from bytes, so they
reach the disk exactly as written. Nothing outside <new-folder> is touched.
"""
import os
import sys


def write(root: bytes, rel: str | bytes, data: bytes = b"x", mtime: float | None = None) -> None:
    rel_bytes = rel if isinstance(rel, bytes) else rel.encode()
    path = os.path.join(root, rel_bytes)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    if mtime is not None:
        os.utime(path, (mtime, mtime))


def main() -> None:
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    root = os.fsencode(sys.argv[1])
    bulk = int(sys.argv[2]) if len(sys.argv) == 3 else 0
    if os.path.exists(root):
        sys.exit("refusing to use an existing folder")
    os.makedirs(root)

    # Unicode: the same visible name in both normal forms, in different folders.
    write(root, "Unicode/nfc/Café terrace.png".encode(), b"nfc" * 100)
    write(root, "Unicode/nfd/Café terrace.png".encode(), b"nfd" * 100)
    for name in ["日本語のファイル.txt", "emoji 🎞️ reel.mov", "Ελληνικά.PDF", "ß Straße.TXT",
                 "quote's \"double\".txt", "back\\slash.txt", "colon:name.txt", "percent %20.txt",
                 "-dash.txt", "trailing space .txt", "new\nline.txt", "tab\tname.txt", "x" * 251 + ".txt"]:
        write(root, "Unicode/other/" + name)

    # Extensions and kinds.
    for name in ["Photo.JPG", "archive.tar.gz", "README", "trailing.", "Makefile", "data.JSON",
                 "book.m4b", "page.webarchive", "model.usdz", "font.otf", "sheet.numbers.zip",
                 "x." + "a" * 16, "y." + "a" * 17, "..double"]:
        write(root, "Kinds/" + name, b"k" * 10)

    # Times: before 1970, millisecond precision, far future.
    write(root, "Times/before-1970.txt", b"old", mtime=-86_400 * 365)
    write(root, "Times/precise.txt", b"ms", mtime=1_700_000_000.987654)
    write(root, "Times/future.txt", b"later", mtime=4_102_444_800)
    write(root, "Times/empty.txt", b"")

    # What is not indexed, or indexed as one file.
    write(root, ".hidden.txt")
    write(root, ".git/config")
    write(root, "Junk/.DS_Store")
    write(root, "Junk/Thumbs.db")
    write(root, "Junk/desktop.ini")
    write(root, b"Junk/Icon\r")
    write(root, "Junk/.localized")
    write(root, "$RECYCLE.BIN/S-1-5-21/deleted.docx")  # the one known difference: Swift skips it
    write(root, "Packages/Library.photoslibrary/database/Photos.sqlite", b"p" * 5000)
    write(root, "Packages/Tool.app/Contents/Info.plist")
    write(root, "Packages/Notes.rtfd/TXT.rtf")
    write(root, "Packages/Plain.folder/inside.txt")
    os.makedirs(os.path.join(root, b"Links"))
    os.symlink(b"../Kinds/Photo.JPG", os.path.join(root, b"Links/link-to-file.jpg"))
    os.symlink(b"../Kinds", os.path.join(root, b"Links/link-to-folder"))
    write(root, "Links/original.txt", b"same inode")
    os.link(os.path.join(root, b"Links/original.txt"), os.path.join(root, b"Links/hard link.txt"))

    # Depth.
    write(root, "/".join(f"level{i}" for i in range(12)) + "/deep.txt")

    # Bulk, for timing.
    for i in range(bulk):
        write(root, f"Bulk/{i // 1000:03d}/{i % 100:02d}/file {i:07d}.{('jpg', 'txt', 'mov', 'pdf')[i % 4]}",
              (b"b" * (i % 7000)), mtime=1_600_000_000 + i)

    print(f"generated {sys.argv[1]}")


if __name__ == "__main__":
    main()
