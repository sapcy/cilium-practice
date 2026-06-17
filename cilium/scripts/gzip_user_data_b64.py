#!/usr/bin/env python3
"""Terraform external data source: gzip + base64 for EC2 user_data (16KB limit workaround)."""
import base64
import gzip
import json
import sys


def main() -> None:
    query = json.load(sys.stdin)
    content = query.get("content", "")
    if not isinstance(content, str):
        raise SystemExit("content must be a string")
    compressed = gzip.compress(content.encode("utf-8"), compresslevel=9)
    encoded = base64.b64encode(compressed).decode("ascii")
    print(json.dumps({
        "base64": encoded,
        "raw_bytes": str(len(content)),
        "gzip_bytes": str(len(compressed)),
    }))


if __name__ == "__main__":
    main()
