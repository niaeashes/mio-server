"""Fetch one URL and print its main text as Markdown, as JSON on stdout.

usage: fetch.py URL [MAX_CHARS]
output: {"title": ..., "text": ...} or {"error": ...}
"""
import json
import sys

import trafilatura


def main() -> int:
    url = sys.argv[1]
    max_chars = int(sys.argv[2]) if len(sys.argv) > 2 else 6000
    html = trafilatura.fetch_url(url)
    if not html:
        print(json.dumps({"error": "fetch failed"}))
        return 0
    text = trafilatura.extract(
        html,
        url=url,
        output_format="markdown",
        include_comments=False,
        include_tables=True,
        include_links=False,
        include_images=False,
    ) or ""
    meta = trafilatura.extract_metadata(html)
    title = (meta.title if meta and meta.title else "") or ""
    print(json.dumps({"title": title, "text": text[:max_chars]}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
