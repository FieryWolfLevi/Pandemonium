"""Check rendered links, heading anchors, version placeholders and the starter mod."""
from html.parser import HTMLParser
from html import unescape
from zipfile import ZipFile
import json
from pathlib import Path
import re
import sys
from urllib.parse import unquote, urlsplit

from jsonschema import validate


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.path = path
        self.links = []
        self.ids = set()
        self.source = path.read_text()
        self.feed(self.source)

    def handle_starttag(self, tag, attrs):
        for name, value in attrs:
            if name in ("src", "href"):
                self.links.append(value)
            if name == "id":
                if value in self.ids:
                    errors.append(f"{self.path}: duplicate id {value}")
                self.ids.add(value)


root = Path(sys.argv[1] if len(sys.argv) > 1 else "_site").resolve()
errors = []
pages = {p: Page(p) for p in root.rglob("*.html")}
for path, page in pages.items():
    if "not affiliated" not in page.source or re.search(r"@[A-Z_]+@", page.source):
        errors.append(f"{path}: missing disclaimer or unexpanded placeholder")
    for href in page.links:
        url = urlsplit(href)
        if url.scheme or url.netloc:
            continue
        target = (path.parent / unquote(url.path)).resolve() if url.path else path
        if not target.is_relative_to(root) or not target.is_file():
            errors.append(f"{path}: missing {href}")
        elif url.fragment and (target not in pages or unquote(url.fragment) not in pages[target].ids):
            errors.append(f"{path}: missing anchor {href}")

index = pages[root / "docs/api/README.html"]
for source in Path("docs/api").glob("*.md"):
    name = source.with_suffix(".html").name
    if source.stem != "README" and name not in index.links:
        errors.append(f"Missing API index link for {name}")

guide = pages[root / "modding.html"].source
manifest = re.search(r"<pre><code>(\{.*?\})</code></pre>", guide, re.S)
validate(json.loads(manifest[1]), json.loads(Path("api/mod.schema.json").read_text()))
with ZipFile(root / "MyMod.zip") as archive:
    for filename in ("mod.json", "main.lua"):
        code = archive.read(f"MyMod/{filename}").decode().strip()
        if code not in unescape(guide) or code not in Path("docs/MODDING.md").read_text():
            errors.append(f"Starter {filename} differs from tutorial")
if ">Mod.ui.toast</code>" not in pages[root / "reference/index.html"].source:
    errors.append("Starter toast function missing from API search")
if errors:
    sys.exit("\n".join(errors))
print(f"Verified {len(pages)} pages, internal links, API index and starter manifest")
