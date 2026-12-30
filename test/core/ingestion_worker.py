"""Synthetic, offline protocol and sandbox tests. Run with python3 -B."""

import base64
import hashlib
import importlib.util
import io
import json
import random
import socket
import struct
import time
import unittest
from unittest.mock import patch

from PIL import Image


spec = importlib.util.spec_from_file_location("worker", "script/core/ingestion_worker.py")
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


def image(fmt, size=(31, 23), **options):
    stream = io.BytesIO()
    Image.new("RGB", size, "white").save(stream, fmt, **options)
    return stream.getvalue()


class WorkerTest(unittest.TestCase):
    def test_decode_bounded_static_formats(self):
        for fmt in ("JPEG", "GIF", "PNG", "WEBP"):
            with self.subTest(fmt=fmt):
                raw = image(fmt, (410, 320))
                result = worker.decode(raw)
                self.assertEqual(result["format"], worker.image_format(raw))
                self.assertEqual((result["width"], result["height"], result["frames"]), (410, 320, 1))
                preview = base64.b64decode(result["preview"], validate=True)
                self.assertEqual(hashlib.sha256(preview).hexdigest(), result["preview_sha256"])
                self.assertEqual(worker.image_format(preview), "jpg")
                self.assertLessEqual(max(Image.open(io.BytesIO(preview)).size), 300)

    def test_large_jpeg_respects_configured_byte_limit(self):
        # Exercise a real, high-entropy image around 2.7 MiB without committing media.
        size = 1776
        rgb = random.Random(42).randbytes(3 * size * size)
        stream = io.BytesIO()
        Image.frombytes("RGB", (size, size), rgb).save(stream, "JPEG", quality=90)
        raw = stream.getvalue()
        self.assertGreater(len(raw), 2 * 1024 * 1024)
        for limit in (2 * 1024 * 1024, len(raw) - 1, len(raw), len(raw) + 1, 16 * 1024 * 1024):
            with self.subTest(limit=limit), patch.object(worker, "MAX_UPLOAD_BYTES", limit):
                result = worker.decode(raw)
                if limit < len(raw):
                    self.assertIsNone(result)
                else:
                    self.assertEqual((size, size), (result["width"], result["height"]))
                    preview = base64.b64decode(result["preview"], validate=True)
                    with Image.open(io.BytesIO(preview)) as decoded:
                        decoded.load()
                        self.assertLessEqual(max(decoded.size), 300)

    def test_rejects_truncation_animation_and_dimension_overflow(self):
        animated = image("GIF", save_all=True, append_images=[Image.new("RGB", (31, 23), "black")])
        for data in (image("PNG")[:-1], animated, image("PNG", (8193, 1))):
            self.assertIsNone(worker.decode(data))

    def test_only_fresh_exact_clamd_success(self):
        raw = image("PNG")
        version = f"ClamAV 1.4.0/12345/{time.asctime()}\0".encode()
        with patch.object(worker, "clamd", side_effect=[version, b"stream: OK\0"]) as peer:
            self.assertEqual({}, worker.scan(raw))
            peer.assert_called_with(b"zINSTREAM\0", raw)
        with patch.object(worker, "clamd", side_effect=[version, b"stream: Synthetic FOUND\0"]):
            self.assertIsNone(worker.scan(raw))
        for bad in (b"stream: OK", b"stream: ERROR\0", b"unknown\0"):
            with patch.object(worker, "clamd", side_effect=[version, bad]), self.assertRaises(ValueError):
                worker.scan(raw)
        with patch.object(worker, "clamd", return_value=b"ClamAV 1.4.0/1/Sat Jan  1 00:00:00 2000\0"):
            with self.assertRaises(ValueError):
                worker.scan(raw)

    def test_frame_binding(self):
        raw = image("PNG")
        meta = {
            "id": "01010101-0101-4101-8101-010101010101", "role": "decode",
            "sha256": hashlib.sha256(raw).hexdigest(), "nonce": "0" * 32,
            "format": "png", "size": len(raw),
        }
        a, b = socket.socketpair()
        with a, b:
            a.settimeout(2)
            b.settimeout(2)
            header = json.dumps(meta).encode()
            request = struct.pack("!I", len(header)) + header + raw
            a.sendall(request)
            worker.handle(b, "decode")
            size, = struct.unpack("!I", worker.exact(a, 4))
            reply = json.loads(worker.exact(a, size))
            self.assertEqual("ok", reply["status"])
            self.assertEqual(meta, {k: reply[k] for k in meta})
            a.sendall(request[:-1] + b"0")
            with self.assertRaises(ValueError):
                worker.handle(b, "decode")


if __name__ == "__main__":
    unittest.main()
