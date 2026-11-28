#!/usr/bin/env python3
"""Ephemeral loopback fixture for provider redirect and cancellation checks."""
import http.server
import pathlib
import sys
import time

port_file, marker_dir = map(pathlib.Path, sys.argv[1:])

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path == '/redirect/models':
            self.send_response(302)
            self.send_header('Location', '/followed')
            self.end_headers()
        elif self.path == '/followed':
            (marker_dir / 'get-followed').touch()
            self.send_response(200)
            self.end_headers()
        elif self.path == '/v1/models':
            self.send_response(200 if self.headers.get('Authorization') == 'Bearer fixture-key' else 401)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(b'{"data":[]}')
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path == '/redirect':
            self.send_response(307)
            self.send_header('Location', '/post-followed')
            self.end_headers()
        elif self.path == '/post-followed':
            (marker_dir / 'post-followed').touch()
            self.send_response(200)
            self.end_headers()
        elif self.path == '/slow':
            time.sleep(1)
            self.send_response(200)
            self.end_headers()
            try:
                self.wfile.write(b'{}')
            except (BrokenPipeError, ConnectionResetError):
                pass
        else:
            self.send_error(404)

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
port_file.write_text(str(server.server_port))
server.serve_forever()
