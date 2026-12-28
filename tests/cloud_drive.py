"""A stand-in CloudDrive: its gRPC API, and the provider's HTTP links with waits and limits."""

from __future__ import annotations

import threading
import time
from concurrent import futures
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import PurePosixPath
from urllib.parse import parse_qs, unquote, urlsplit

import grpc
from clouddrive2_client.proto import clouddrive_pb2 as pb
from clouddrive2_client.proto import clouddrive_pb2_grpc

PIECE = 64 * 1024


class FakeCloudDrive(clouddrive_pb2_grpc.CloudDriveFileSrvServicer):
    def __init__(self, files: dict[str, bytes], *, hashes: dict[str, dict[int, str]] | None = None,
                 previews: dict[str, bytes] | None = None) -> None:
        self.files = files
        self.hashes = hashes or {}
        self.previews = previews or {}
        self.link_wait = 0.0  # Seconds before a link arrives.
        self.speed: float | None = None  # Bytes each second, for each connection.
        self.connection_limit = 100
        self.drop_after: dict[int, int] = {}  # Range start: bytes sent before the connection ends.
        self.offline = False
        self.links = 0
        self.valid_links: set[str] = set()
        self.ranges: list[tuple[str, int, int]] = []
        self.sent = 0
        self.connections = self.peak_connections = 0
        self._lock = threading.Lock()

    def __enter__(self) -> FakeCloudDrive:
        cloud = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                cloud._serve(self)

            def log_message(self, *_: object) -> None:
                return None

        self._http = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._http.daemon_threads = True
        threading.Thread(target=self._http.serve_forever, args=(0.02,), daemon=True).start()
        self._grpc = grpc.server(futures.ThreadPoolExecutor(8))
        clouddrive_pb2_grpc.add_CloudDriveFileSrvServicer_to_server(self, self._grpc)
        self.endpoint = f"127.0.0.1:{self._grpc.add_insecure_port('127.0.0.1:0')}"
        self._grpc.start()
        return self

    def __exit__(self, *_: object) -> None:
        self._grpc.stop(0)
        self._http.shutdown()
        self._http.server_close()

    def expire_links(self) -> None:
        with self._lock:
            self.valid_links.clear()

    # The API that Latent calls.

    def FindFileByPath(self, request, context):
        self._check_online(context)
        path = request.path
        if path not in self.files:
            if any(name.startswith(path.rstrip("/") + "/") for name in self.files):
                return pb.CloudDriveFile(
                    id=path, name=PurePosixPath(path).name, fullPathName=path, isDirectory=True
                )
            context.abort(grpc.StatusCode.NOT_FOUND, "not found")
        remote = pb.CloudDriveFile(
            id=path, name=PurePosixPath(path).name, fullPathName=path, size=len(self.files[path])
        )
        for kind, value in self.hashes.get(path, {}).items():
            remote.fileHashes[kind] = value
        if path in self.previews:
            remote.previewUrl = self._url("preview", path)
        return remote

    def GetDownloadUrlPath(self, request, context):
        self._check_online(context)
        time.sleep(self.link_wait)
        with self._lock:
            self.links += 1
            link = str(self.links)
            self.valid_links.add(link)
        return pb.DownloadUrlPathInfo(
            directUrl=self._url("file", request.path) + f"&link={link}", expiresIn=900
        )

    def _check_online(self, context) -> None:
        if self.offline:
            context.abort(grpc.StatusCode.UNAVAILABLE, "offline")

    def _url(self, kind: str, path: str) -> str:
        from urllib.parse import quote

        return f"http://127.0.0.1:{self._http.server_port}/{kind}?path={quote(path)}"

    def _serve(self, handler: BaseHTTPRequestHandler) -> None:
        parsed = urlsplit(handler.path)
        query = parse_qs(parsed.query)
        path = unquote(query["path"][0])
        if parsed.path == "/preview":
            self._send(handler, 200, self.previews[path], {})
            return
        with self._lock:
            refused = query["link"][0] not in self.valid_links
            refused = refused or self.connections >= self.connection_limit
            if not refused:
                self.connections += 1
                self.peak_connections = max(self.peak_connections, self.connections)
        if refused:
            self._send(handler, 403, b"", {})
            return
        try:
            data = self.files[path]
            start, end = (int(n) for n in handler.headers["Range"][len("bytes="):].split("-"))
            with self._lock:
                self.ranges.append((path, start, end - start + 1))
                stop = self.drop_after.pop(start, None)
            self._send(
                handler, 206, data[start : end + 1],
                {"Content-Range": f"bytes {start}-{end}/{len(data)}"}, stop=stop,
            )
        finally:
            with self._lock:
                self.connections -= 1

    def _send(self, handler, status, body, headers, *, stop=None) -> None:
        handler.send_response(status)
        for name, value in {**headers, "Content-Length": str(len(body))}.items():
            handler.send_header(name, value)
        handler.end_headers()
        try:
            for offset in range(0, len(body if stop is None else body[:stop]), PIECE):
                piece = body[offset : min(offset + PIECE, len(body) if stop is None else stop)]
                handler.wfile.write(piece)
                with self._lock:
                    self.sent += len(piece)
                if self.speed:
                    time.sleep(len(piece) / self.speed)
        except (BrokenPipeError, ConnectionResetError):
            pass
        handler.close_connection = True
