#!/usr/bin/env python3
"""Losslessly recompress the PNG payloads inside an .icns file.

iconutil re-encodes PNGs with Apple's default settings, which roughly doubles
the icon size (453 KB -> 213 KB here). This rewrites the PNG chunks with Pillow's
optimized encoder while keeping every pixel and non-PNG chunk intact.

Usage: python3 Tools/optimize-icon.py [Resources/AppIcon.icns]
Requires Pillow (pip install pillow). Run after `swift Tools/make-icon.swift`.
"""
import io
import struct
import sys

from PIL import Image

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"


def optimize_png(payload: bytes) -> bytes:
    image = Image.open(io.BytesIO(payload)).convert("RGBA")
    buffer = io.BytesIO()
    image.save(buffer, format="PNG", optimize=True, compress_level=9)
    return buffer.getvalue()


def main(path: str) -> None:
    try:
        with open(path, "rb") as handle:
            data = handle.read()
    except OSError as error:
        raise SystemExit(f"{path}: {error}") from error
    if data[:4] != b"icns":
        raise SystemExit(f"{path}: not an icns file")
    chunks = []
    offset = 8
    while offset < len(data):
        kind = data[offset:offset + 4]
        length = struct.unpack(">I", data[offset + 4:offset + 8])[0]
        chunks.append((kind, data[offset + 8:offset + length]))
        offset += length

    cache = {}
    body = bytearray()
    for kind, payload in chunks:
        if payload.startswith(PNG_MAGIC):
            if payload not in cache:
                cache[payload] = optimize_png(payload)
            payload = cache[payload]
        body += kind + struct.pack(">I", len(payload) + 8) + payload

    result = b"icns" + struct.pack(">I", len(body) + 8) + bytes(body)
    try:
        with open(path, "wb") as handle:
            handle.write(result)
    except OSError as error:
        raise SystemExit(f"{path}: {error}") from error
    print(f"{path}: {len(data)} -> {len(result)} bytes")
if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "Resources/AppIcon.icns")
