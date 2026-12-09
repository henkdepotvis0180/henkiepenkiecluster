#!/usr/bin/env python3
"""Small P2P-only readiness endpoint for the local Distributed Llama worker."""

import argparse
import subprocess
from http.server import BaseHTTPRequestHandler, HTTPServer


def worker_ready(host, port):
    try:
        unit = subprocess.run(
            ["systemctl", "is-active", "--quiet", "computecluster-worker.service"],
            check=False,
            timeout=2,
        )
        if unit.returncode != 0:
            return False
        listeners = subprocess.run(
            ["ss", "-H", "-ltn", f"sport = :{port}"],
            check=False,
            capture_output=True,
            text=True,
            timeout=2,
        )
        if listeners.returncode != 0:
            return False
        expected = f"{host}:{port}"
        return any(len(line.split()) >= 5 and line.split()[3] == expected for line in listeners.stdout.splitlines())
    except (OSError, subprocess.TimeoutExpired):
        return False


class HealthHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/health":
            self.send_error(404)
            return
        healthy = worker_ready(self.server.worker_host, self.server.worker_port)
        body = b"healthy\n" if healthy else b"worker-unavailable\n"
        self.send_response(200 if healthy else 503)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, _format, *_args):
        return


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", required=True)
    parser.add_argument("--worker-port", type=int, default=9999)
    parser.add_argument("--port", type=int, default=9997)
    args = parser.parse_args()
    server = HTTPServer((args.host, args.port), HealthHandler)
    server.worker_host = args.host
    server.worker_port = args.worker_port
    server.serve_forever()


if __name__ == "__main__":
    main()
