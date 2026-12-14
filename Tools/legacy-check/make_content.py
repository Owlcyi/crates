"""Writes the made-up files the test fixture is scanned from: `python3 make_content.py <folder>`.

Fixture recipe (Packages/CratesCore/Tests/CratesCoreTests/Fixtures/tauri-v2):
    python3 make_content.py /tmp/x/content
    cargo run --release -- fixture /tmp/x/data /tmp/x/content
    then copy app.db and libraries/<id>/library.db (not -wal/-shm, which are empty) into the fixture.
"""
import os, sys, struct, zlib, unicodedata
root = sys.argv[1]
def png(path, w, h, rgb):
    raw = b''.join(b'\x00' + bytes(rgb) * w for _ in range(h))
    def chunk(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    data = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b'')
    open(path, 'wb').write(data)
def text(path, body): open(path, 'w', encoding='utf-8').write(body)
os.makedirs(f'{root}/Trips/2024 Coast', exist_ok=True)
os.makedirs(f'{root}/Work/Reports', exist_ok=True)
os.makedirs(f'{root}/Notes', exist_ok=True)
for i in range(1, 9):
    png(f'{root}/Trips/2024 Coast/beach-{i:02}.png', 16 * i, 9 * i, (30 * i % 256, 120, 200))
png(f'{root}/Trips/' + unicodedata.normalize('NFD', 'Café terrace.png'), 40, 30, (200, 150, 90))
png(f'{root}/Trips/山の写真.png', 20, 20, (90, 160, 90))
for i in range(1, 6):
    text(f'{root}/Work/Reports/report-q{i}.md', f'# Quarterly report {i}\n\nGenerated fixture text.\n')
text(f'{root}/Work/budget.csv', 'item,amount\npaper,12\nink,30\n')
for name in ['groceries.txt', 'ideas.txt', 'Read me first.txt', 'Ünïcödé nötes.txt']:
    text(f'{root}/Notes/{name}', f'{name}: generated fixture text.\n')
text(f'{root}/.hidden-file', 'should follow the legacy ignore rules\n')
