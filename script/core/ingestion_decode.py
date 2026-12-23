"""One-shot Linux decoder. Read no untrusted data until the sandbox is active."""

import base64
import ctypes
import hashlib
import io
import json
import os
import resource
import sys
import warnings

from PIL import Image, ImageFile


def sandbox():
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    resource.setrlimit(resource.RLIMIT_AS, (512 << 20, 512 << 20))
    resource.setrlimit(resource.RLIMIT_CPU, (3, 3))
    resource.setrlimit(resource.RLIMIT_FSIZE, (351000, 351000))
    Image.MAX_IMAGE_PIXELS = 16_000_000
    ImageFile.LOAD_TRUNCATED_IMAGES = False
    warnings.simplefilter("error", Image.DecompressionBombWarning)
    Image.init()
    # Resolve plug-ins, codecs and the hashing backend before disabling opens.
    hashlib.sha256(b"").hexdigest()
    # Exercise only generated pixels before installing seccomp so Debian's
    # Pillow build resolves lazy GIF/PNG/WebP dependencies without filesystem
    # access during untrusted decoding.
    for format_name in ("JPEG", "PNG", "GIF", "WEBP"):
        sample = io.BytesIO()
        Image.new("RGB", (2, 2)).save(sample, format_name)
        decode(sample.getvalue())
    lib = ctypes.CDLL("libseccomp.so.2")
    lib.seccomp_init.restype = ctypes.c_void_p
    ctx = ctypes.c_void_p(lib.seccomp_init(0x80000000))  # SCMP_ACT_KILL_PROCESS
    if not ctx:
        raise RuntimeError
    allowed = (
        "read write close fstat newfstatat lseek brk mmap mremap munmap mprotect "
        "madvise clock_gettime getpid gettid futex rt_sigaction rt_sigprocmask "
        "rt_sigreturn sigaltstack exit exit_group getrandom"
    )
    for name in allowed.split():
        number = lib.seccomp_syscall_resolve_name(name.encode("ascii"))
        if number >= 0 and lib.seccomp_rule_add(ctx, 0x7FFF0000, number, 0) != 0:
            raise RuntimeError
    if lib.seccomp_load(ctx) != 0:
        raise RuntimeError


def decode(data):
    formats = {"JPEG": "jpg", "GIF": "gif", "PNG": "png", "WEBP": "webp"}
    stream = io.BytesIO(data)
    with Image.open(stream, formats=tuple(formats)) as image:
        width, height = image.size
        ext = formats[image.format]
        if not (1 <= width <= 8192 and 1 <= height <= 8192 and width * height <= 16_000_000):
            raise ValueError
        if ext == "jpg" and not data.endswith(b"\xff\xd9"):
            raise ValueError
        if ext == "gif" and not data.endswith(b";"):
            raise ValueError
        if ext == "png" and not data.endswith(b"\0\0\0\0IEND\xaeB`\x82"):
            raise ValueError
        if ext == "webp" and int.from_bytes(data[4:8], "little") + 8 != len(data):
            raise ValueError
        if getattr(image, "n_frames", 1) != 1 or getattr(image, "is_animated", False):
            raise ValueError
        image.verify()
    with Image.open(io.BytesIO(data), formats=tuple(formats)) as image:
        image.load()
        image.thumbnail((300, 300), Image.Resampling.LANCZOS)
        preview = io.BytesIO()
        rgb = image.convert("RGB")
        rgb.info.clear()
        rgb.save(preview, "JPEG", quality=85)
    raw = preview.getvalue()
    if not 0 < len(raw) <= 262144:
        raise ValueError
    return {
        "format": ext, "width": width, "height": height, "frames": 1,
        "preview": base64.b64encode(raw).decode("ascii"),
        "preview_sha256": hashlib.sha256(raw).hexdigest(),
    }


if __name__ == "__main__":
    max_bytes = min(max(int(os.environ.get("CORE_MAX_UPLOAD_BYTES", "16777216")), 1048576), 67108864)
    sandbox()
    try:
        body = sys.stdin.buffer.read(max_bytes + 1)
        if not 0 < len(body) <= max_bytes:
            raise ValueError
        print(json.dumps(decode(body), separators=(",", ":")))
    except (ValueError, OSError, SyntaxError, Image.DecompressionBombError, Image.DecompressionBombWarning):
        sys.exit(2)
