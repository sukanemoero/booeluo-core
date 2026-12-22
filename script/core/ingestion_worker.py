"""Fixed-role scan OR decode broker. Never run in the Rails trust domain."""

import hashlib
import json
import os
import re
import signal
import socket
import ssl
import struct
import subprocess
import sys
import time


def exact(stream, size):
    data = bytearray()
    while len(data) < size:
        part = stream.recv(size - len(data))
        if not part:
            raise EOFError
        data.extend(part)
    return bytes(data)


def clamd(command, payload=b""):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(3)
        client.connect("/run/clamd/clamd.sock")
        client.sendall(command)
        if payload:
            for offset in range(0, len(payload), 65536):
                chunk = payload[offset:offset + 65536]
                client.sendall(struct.pack("!I", len(chunk)) + chunk)
            client.sendall(b"\0" * 4)
        reply = bytearray()
        while len(reply) < 512:
            reply.extend(exact(client, 1))
            if reply.endswith(b"\0"):
                return bytes(reply)
        raise ValueError


def scan(data):
    # clamd and this broker must both use UTC. Refuse missing or stale DBs.
    version = clamd(b"zVERSION\0").decode("ascii")
    match = re.fullmatch(r"ClamAV [^/]+/[1-9][0-9]*/([^\0]+)\0", version)
    if not match:
        raise ValueError
    built = time.strptime(match[1], "%a %b %d %H:%M:%S %Y")
    if not 0 <= time.time() - time.mktime(built) <= 48 * 3600:
        raise ValueError
    reply = clamd(b"zINSTREAM\0", data)
    if reply == b"stream: OK\0":
        return {}
    if reply.startswith(b"stream: ") and reply.endswith(b" FOUND\0"):
        return None
    raise ValueError


MAX_UPLOAD_BYTES = min(max(int(os.environ.get("CORE_MAX_UPLOAD_BYTES", "16777216")), 1048576), 67108864)


def decode(data):
    # No inherited TLS/clamd descriptors, environment or executable input.
    # A memory-only output file is bounded by the child's hard file limit.
    with os.fdopen(os.memfd_create("preview"), "w+b") as out:
        child = subprocess.run(
            [sys.executable, "-I", "-B", os.path.join(os.path.dirname(__file__), "ingestion_decode.py")],
            env={"CORE_MAX_UPLOAD_BYTES": str(MAX_UPLOAD_BYTES)}, input=data, stdout=out, stderr=subprocess.DEVNULL,
            close_fds=True, timeout=10, check=False,
        )
        if child.returncode == 2:
            return None
        if child.returncode or not 1 <= out.tell() <= 351000:
            raise ValueError
        out.seek(0)
        result = json.loads(out.read(351000))
    if not isinstance(result, dict) or set(result) != {
        "format", "width", "height", "frames", "preview", "preview_sha256"
    }:
        raise ValueError
    return result


def image_format(data):
    if data.startswith(b"\xff\xd8\xff"):
        return "jpg"
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    if data.startswith((b"GIF87a", b"GIF89a")):
        return "gif"
    if data.startswith(b"RIFF") and data[8:12] == b"WEBP":
        return "webp"
    raise ValueError


def handle(stream, role):
    length, = struct.unpack("!I", exact(stream, 4))
    if not 0 < length <= 512:
        raise ValueError
    meta = json.loads(exact(stream, length))
    if not isinstance(meta, dict) or set(meta) != {"role", "size", "format", "id", "nonce", "sha256"}:
        raise ValueError
    if meta["role"] != role or type(meta["size"]) is not int or not 0 < meta["size"] <= MAX_UPLOAD_BYTES:
        raise ValueError
    if not re.fullmatch(r"[a-f0-9-]{36}", meta["id"]) or not re.fullmatch(r"[a-f0-9]{32}", meta["nonce"]):
        raise ValueError
    data = exact(stream, meta["size"])
    if hashlib.sha256(data).hexdigest() != meta["sha256"] or image_format(data) != meta["format"]:
        raise ValueError
    result = scan(data) if role == "scan" else decode(data)
    if result is None:
        meta["status"] = "rejected"
    else:
        if role == "decode" and result.pop("format") != meta["format"]:
            raise ValueError
        meta.update(result, status="ok")
    meta["at"] = int(time.time())
    body = json.dumps(meta, separators=(",", ":")).encode("ascii")
    stream.sendall(struct.pack("!I", len(body)) + body)


def deadline(*_):
    raise TimeoutError


def main(role):
    if role not in ("scan", "decode") or os.geteuid() == 0:
        raise RuntimeError
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.verify_mode = ssl.CERT_REQUIRED
    context.load_cert_chain("/run/identity/cert", "/run/identity/key")
    context.load_verify_locations("/run/identity/client_ca")
    os.umask(0o007)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    signal.signal(signal.SIGALRM, deadline)
    with socket.socket(socket.AF_UNIX) as server:
        path = "/run/worker/worker.sock"
        server.bind(path)
        server.listen(4)
        try:
            while True:
                client, _ = server.accept()
                with client:
                    client.settimeout(15)
                    try:
                        signal.alarm(18)
                        with context.wrap_socket(client, server_side=True) as stream:
                            if ("DNS", "rails.core.internal") not in stream.getpeercert().get("subjectAltName", ()):
                                continue
                            handle(stream, role)
                    except (OSError, EOFError, ValueError, TypeError, subprocess.TimeoutExpired):
                        # Never log untrusted input, scan signatures or worker output.
                        continue
                    finally:
                        signal.alarm(0)
        finally:
            os.unlink(path)


if __name__ == "__main__":
    main(sys.argv[1])
