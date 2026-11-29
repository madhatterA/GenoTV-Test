#!/usr/bin/env python3
"""Query an installed Context7 MCP server without an npm registry fetch."""

import argparse
import json
import select
import shutil
import subprocess
from pathlib import Path


def server_command():
    installed = shutil.which("context7-mcp")
    if installed:
        return [installed]

    packages = (Path.home() / ".npm" / "_npx").glob(
        "*/node_modules/@upstash/context7-mcp/package.json"
    )
    node = shutil.which("node")
    for package in sorted(packages, key=lambda path: path.stat().st_mtime, reverse=True):
        entry = package.parent / json.loads(package.read_text())["bin"]["context7-mcp"]
        if node and entry.is_file():
            return [node, str(entry)]
    raise SystemExit("Context7 MCP or its cached npm package is required.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("library", help="Library name or Context7 ID starting with /")
    parser.add_argument("query", help="What to look up")
    args = parser.parse_args()
    server = subprocess.Popen(server_command(), stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def send(method, params=None, request_id=None):
        message = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            message["params"] = params
        if request_id is not None:
            message["id"] = request_id
        server.stdin.write((json.dumps(message) + "\n").encode())
        server.stdin.flush()

    def result():
        if not select.select([server.stdout], [], [], 20)[0]:
            raise SystemExit("Context7 did not respond within 20 seconds.")
        line = server.stdout.readline()
        if not line:
            raise SystemExit("Context7 closed the connection.")
        response = json.loads(line)
        if "error" in response:
            raise SystemExit(response["error"]["message"])
        return response["result"]

    try:
        send("initialize", {
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": {"name": "GenoTV Context7 lookup", "version": "1"},
        }, 1)
        result()
        send("notifications/initialized")
        if args.library.startswith("/"):
            name, field = "query-docs", "libraryId"
        else:
            name, field = "resolve-library-id", "libraryName"
        send("tools/call", {
            "name": name,
            "arguments": {field: args.library, "query": args.query},
        }, 2)
        answer = result()
        for content in answer.get("content", []):
            if content.get("type") == "text":
                print(content["text"])
        return 1 if answer.get("isError") else 0
    finally:
        server.terminate()
        server.wait(timeout=5)


if __name__ == "__main__":
    raise SystemExit(main())
