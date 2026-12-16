#!/usr/bin/env python3
"""Build AppIcon.icns from native/Artwork, or render offscreen presence review images; never show UI."""
import argparse
from pathlib import Path
import platform
import struct
import subprocess
import tempfile
import zlib

ROOT = Path(__file__).resolve().parents[1]
ARTWORK = ROOT / 'native/Artwork/AppIcon-1024.png'


def _recompress_png_zlib9(png_bytes: bytes) -> bytes:
    if not png_bytes.startswith(b'\x89PNG\r\n\x1a\n'):
        return png_bytes
    pos = 8
    ihdr = None
    idats = bytearray()
    while pos + 12 <= len(png_bytes):
        length = struct.unpack('>I', png_bytes[pos:pos + 4])[0]
        ctype = png_bytes[pos + 4:pos + 8]
        cdata = png_bytes[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b'IHDR':
            ihdr = cdata
        elif ctype == b'IDAT':
            idats.extend(cdata)
    if ihdr is None or not idats:
        return png_bytes
    comp = zlib.compress(zlib.decompress(bytes(idats)), 9)

    def chunk(tag: bytes, payload: bytes) -> bytes:
        return struct.pack('>I', len(payload)) + tag + payload + struct.pack('>I', zlib.crc32(tag + payload) & 0xFFFFFFFF)

    candidate = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', ihdr) + chunk(b'IDAT', comp) + chunk(b'IEND', b'')
    return candidate if len(candidate) < len(png_bytes) else png_bytes


def _optimize_icns(icns_path: Path, scratch: Path) -> None:
    """Re-encode large PNG icon chunks as alpha-preserving JP2 (native macOS .icns)
    and recompress small PNG chunks with zlib-9, then verify via iconutil round-trip."""
    raw = icns_path.read_bytes()
    if len(raw) < 8 or raw[:4] != b'icns':
        return
    jp2_tags = {b'ic08', b'ic09', b'ic10', b'ic13', b'ic14'}
    pos = 8
    chunks = []
    while pos + 8 <= len(raw):
        tag = raw[pos:pos + 4]
        length = struct.unpack('>I', raw[pos + 4:pos + 8])[0]
        if length < 8 or pos + length > len(raw):
            return
        payload = raw[pos + 8:pos + length]
        pos += length
        if payload.startswith(b'\x89PNG\r\n\x1a\n'):
            best = _recompress_png_zlib9(payload)
            if tag in jp2_tags:
                src_png = scratch / f'{tag.decode("ascii")}.png'
                dst_jp2 = scratch / f'{tag.decode("ascii")}.jp2'
                src_png.write_bytes(payload)
                subprocess.run(
                    ['sips', '-s', 'format', 'jp2', '-s', 'formatOptions', '90', str(src_png), '--out', str(dst_jp2)],
                    check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                jp2_bytes = dst_jp2.read_bytes()
                if len(jp2_bytes) < len(best):
                    best = jp2_bytes
            chunks.append((tag, best))
        else:
            chunks.append((tag, payload))
    body = b''.join(tag + struct.pack('>I', len(data) + 8) + data for tag, data in chunks)
    optimized = b'icns' + struct.pack('>I', len(body) + 8) + body
    if len(optimized) >= len(raw):
        return
    candidate = scratch / 'AppIcon-optimized.icns'
    candidate.write_bytes(optimized)
    # Fail closed if Apple's iconutil cannot round-trip every resolution cleanly.
    subprocess.run(
        ['iconutil', '-c', 'iconset', str(candidate), '-o', str(scratch / 'verify.iconset')],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    icns_path.write_bytes(optimized)


def main():
    parser = argparse.ArgumentParser(description="Build optimized AppIcon.icns from native/Artwork; never show UI.")
    parser.add_argument('--icon', type=Path, required=True, help='Write AppIcon.icns at this path')
    args = parser.parse_args()
    cache = ROOT / '.cache'
    cache.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='presence-render-', dir=cache) as temporary:
        area = Path(temporary)
        iconset = area / 'AppIcon.iconset'
        iconset.mkdir()
        for size in [16, 32, 128, 256, 512]:
            for scale in [1, 2]:
                name = f'icon_{size}x{size}{"@2x" if scale == 2 else ""}.png'
                subprocess.run(['sips', '-z', str(size * scale), str(size * scale), str(ARTWORK),
                                '--out', str(iconset / name)], check=True, stdout=subprocess.DEVNULL)
        args.icon.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(['iconutil', '-c', 'icns', str(iconset), '-o', str(args.icon)], check=True)
        _optimize_icns(args.icon, area)


if __name__ == '__main__':
    main()
