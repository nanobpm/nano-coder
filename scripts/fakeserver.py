"""The HTTP server behind the test scripts' fake models."""
import socketserver
from http.server import ThreadingHTTPServer


class FakeServer(ThreadingHTTPServer):
    """A `ThreadingHTTPServer` that doesn't look up its own host name.

    `HTTPServer.server_bind` calls `socket.getfqdn`, a reverse DNS lookup that
    can take over 30 s on a macOS CI runner. Nothing here needs the name.
    """

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]
