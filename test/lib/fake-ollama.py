#!/usr/bin/env python3

import argparse
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


def pick_vector(text, mode, mapping):
    if mode == "fixed":
        return [1.0, 0.0]
    if mode == "map":
        for rule in mapping:
            if rule["contains"] in text:
                return rule["vec"]
        return [0.5, 0.5]
    raise AssertionError(mode)


class Handler(BaseHTTPRequestHandler):
    mode = "fixed"
    mapping = []
    log = None

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length).decode("utf-8", "replace")

        with open(self.log, "a", encoding="utf-8") as fp:
            fp.write(body + "\n")
            fp.flush()

        if self.path != "/api/embed":
            self.send_error(404)
            return

        try:
            request = json.loads(body)
        except json.JSONDecodeError:
            self.send_error(400)
            return

        if self.mode == "error":
            response = {"error": "model not found"}
        else:
            inputs = request.get("input", [])
            response = {"embeddings": [pick_vector(t, self.mode, self.mapping) for t in inputs]}

        data = json.dumps(response).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--mode", choices=("fixed", "map", "error"), default="fixed")
    parser.add_argument("--log", required=True)
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--map")
    args = parser.parse_args()

    mapping = []
    if args.map:
        with open(args.map, "r", encoding="utf-8") as fp:
            mapping = json.load(fp)

    Handler.mode = args.mode
    Handler.mapping = mapping
    Handler.log = args.log

    server = HTTPServer(("127.0.0.1", 0), Handler)
    with open(args.port_file, "w", encoding="utf-8") as fp:
        fp.write(str(server.server_port))
        fp.flush()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"fake-ollama: {exc}", file=sys.stderr)
        sys.exit(1)
