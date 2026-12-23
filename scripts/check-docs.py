#!/usr/bin/env python3
"""Validate local README targets and reject unreferenced documentation images."""
import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

root = Path(__file__).resolve().parent.parent
readmes = [root / name for name in ("README.md", "README.ko.md", "README.ja.md")]
images = set()
errors = []
github_routes = {"../../releases", "../../security/advisories/new"}
markdown = re.compile(r"(!?)\[[^\]\n]*\]\(([^\s)]+)\)")
html = re.compile(r'\b(src|href)="([^"]+)"')

for doc in readmes:
    content = doc.read_text(encoding="utf-8")
    links = [(mark == "!", href) for mark, href in markdown.findall(content)]
    links.extend((attribute == "src", href) for attribute, href in html.findall(content))
    for image, href in links:
        url = urlsplit(href)
        if url.scheme or url.netloc or not url.path or url.path in github_routes:
            continue
        path = (doc.parent / unquote(url.path)).resolve()
        if not path.is_relative_to(root) or not path.exists():
            errors.append(f"{doc.name}: missing or out-of-tree target {href}")
        elif image or path.parent == root / ".github/assets/screenshots":
            images.add(path)

for path in sorted((root / ".github/assets/screenshots").iterdir()):
    if path.is_file() and path.resolve() not in images:
        errors.append(f"Unreferenced screenshot: {path.relative_to(root)}")

if errors:
    raise SystemExit("\n".join(errors))
print(f"Documentation links and {len(images)} image references verified.")
