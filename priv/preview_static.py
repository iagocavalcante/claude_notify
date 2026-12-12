"""Serve a dedicated build directory without following symlinks or listing files."""
import http.server
import os
import stat
import sys
from urllib.parse import unquote, urlsplit


class Public(http.server.SimpleHTTPRequestHandler):
    def send_head(self):
        # Open each component relative to an already-open directory. Also check
        # the implicit index file, which SimpleHTTPRequestHandler opens itself.
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        fd = None
        try:
            path = unquote(urlsplit(self.path).path, errors="strict")
            parts = [name for name in path.split("/") if name]
            if any(name.startswith(".") for name in parts):
                raise ValueError()
            if not parts or path.endswith("/"):
                parts.append("index.html")

            fd = os.open(".", flags | os.O_DIRECTORY)
            for directory in parts[:-1]:
                child = os.open(directory, flags | os.O_DIRECTORY, dir_fd=fd)
                os.close(fd)
                fd = child
            file_fd = os.open(parts[-1], flags, dir_fd=fd)
            info = os.fstat(file_fd)
            if not stat.S_ISREG(info.st_mode):
                os.close(file_fd)
                raise ValueError()
        except (ValueError, OSError):
            self.send_error(404)
            return None
        finally:
            if fd is not None:
                os.close(fd)

        stream = os.fdopen(file_fd, "rb")
        try:
            self.send_response(200)
            self.send_header("Content-Type", self.guess_type(parts[-1]))
            self.send_header("Content-Length", str(info.st_size))
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            return stream
        except Exception:
            stream.close()
            raise


if __name__ == "__main__":
    http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Public).serve_forever()
