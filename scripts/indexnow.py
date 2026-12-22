#!/usr/bin/env python3
"""Tell Bing, Yandex and the other IndexNow search engines that the site's pages changed.

Run it after a change to the site has been pushed and GitHub Pages has deployed it:

    scripts/indexnow.py

It sends every address in docs/sitemap.xml. The key is public by design: the search
engines check it against docs/<key>.txt on the site to confirm the request is ours.
"""
import json
import re
import sys
import urllib.request
from pathlib import Path

KEY = "7657706a05f432d49ba27cc2c3d9cf33"
SITE = "https://cavoco.github.io/Preview3MF/"
DOCS = Path(__file__).resolve().parent.parent / "docs"


def main():
    addresses = re.findall(r"<loc>(.*?)</loc>", (DOCS / "sitemap.xml").read_text(encoding="utf-8"))
    body = json.dumps({
        "host": "cavoco.github.io",
        "key": KEY,
        "keyLocation": SITE + KEY + ".txt",
        "urlList": addresses,
    }).encode()
    request = urllib.request.Request(
        "https://api.indexnow.org/indexnow", data=body,
        headers={"Content-Type": "application/json; charset=utf-8"},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        print("sent %d addresses, answer %d" % (len(addresses), response.status))
    return 0


if __name__ == "__main__":
    sys.exit(main())
