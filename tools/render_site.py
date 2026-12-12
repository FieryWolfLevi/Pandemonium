"""Generate the static project site and reference pages from the public docs."""
import re
import shutil
import sys
from html import escape
from pathlib import Path

from markdown_it import MarkdownIt

out, owner, name = sys.argv[1:]
dest = Path(out).resolve()
source = Path("site")
repo = f"https://github.com/{owner}/{name}"
site = f"https://{owner.lower()}.github.io/{name}"
api = re.fullmatch(r'\s*return\s+"([^"]+)"\s*', Path(
    "loader/PandemoniumLoader/Scripts/core/version.lua").read_text()).group(1)
layout = (source / "layout.html").read_text()
nav = {"mods.html": "Add mods", "modding.html": "Make mods",
       "reference/index.html": "API reference"}
pages = {"index.html": "Home", **{k: v for k, v in nav.items() if "/" not in k}, "brand.html": "Brand kit", "404.html": "Page not found"}
md = MarkdownIt("commonmark", {"html": False}).enable("table")


def document(path):
    # The shared layout already carries the brand. Exclude the Markdown banner.
    text = re.sub(r'^<p align="center">.*?</p>', '', path.read_text(), count=1, flags=re.S)
    tokens = md.parse(text)
    title = path.stem
    ids = set()
    for i, token in enumerate(tokens):
        if token.type == "heading_open":
            heading = tokens[i + 1].content.replace("`", "")
            if token.tag == "h1":
                title = heading
            slug = re.sub(r"[^\w -]", "", heading.lower()).replace(" ", "-")
            anchor = slug
            n = 0
            while anchor in ids:
                n += 1
                anchor = f"{slug}-{n}"
            ids.add(anchor)
            token.attrSet("id", anchor)
        for child in token.children or []:
            if child.type == "link_open":
                href = child.attrGet("href")
                if ":" not in href:
                    href = re.sub(r"\.md(?=#|$)", ".html", href)
                    # the annotations folder is shown on the site as the generated API reference
                    child.attrSet("href", re.sub(r"(^|/)api/types/?$", r"\1reference/index.html", href))
    return title, md.renderer.render(tokens, md.options, {})


def render(path, title, body):
    root = "../" * (len(path.parts) - 1)
    if path.name == "404.html":
        root = site + "/"
    active = str(path) if path.parent == Path(".") else (
        "reference/index.html" if path.parts[0] == "reference" else "modding.html")
    links = []
    for url, label in nav.items():
        current = ' aria-current="page"' if active == url else ""
        links.append(f'<a href="{root}{url}"{current}>{label}</a>')
    html = layout.replace("@TITLE@", escape(title)).replace("@NAV@", "\n  ".join(links))
    html = html.replace("@CONTENT@", body).replace("@ROOT@", root)
    html = html.replace("@SITE@", site).replace("@REPO@", repo)
    html = html.replace("@API@", api)  # only the starter manifest's "api" range uses it
    if "@WORDMARK@" in html:  # inline so the page CSS can animate its layers (border, title, banner-scroll, subtitle)
        svg = Path("brand/wordmark.svg").read_text()
        svg = svg[svg.index("<svg"):].replace("<svg ", '<svg class="crest" ', 1)
        html = html.replace("@WORDMARK@", svg)
    target = dest / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(html)


if dest.exists() and any(dest.iterdir()):
    if not (dest / ".pandemonium-site").is_file() or dest == Path.cwd() or dest in Path.cwd().parents:
        sys.exit(f"Refusing to overwrite an unrelated directory: {dest}")
    shutil.rmtree(dest)
dest.mkdir(parents=True, exist_ok=True)
(dest / ".pandemonium-site").touch()
shutil.copytree(source / "fonts", dest / "fonts")
for file in ("style.css", ".nojekyll"):
    if (source / file).exists():
        shutil.copy2(source / file, dest)
shutil.copytree("brand", dest / "brand", ignore=shutil.ignore_patterns("fonts"))
for page, title in pages.items():
    render(Path(page), title, (source / page).read_text())
docs = [Path("api/README.md"), *Path("docs").rglob("*.md")]
for doc in docs:
    render(doc.with_suffix(".html"), *document(doc))
    shutil.copy2(doc, dest / doc)
import render_reference  # noqa: E402  (tools/ is on sys.path when run as a script)
reference = render_reference.build(md)
for page, title, body in reference:
    render(page, title, body)
print(f"Built {len(reference)} reference pages from api/types")
print(f"Built {len(pages)} site pages and {len(docs)} documentation pages in {dest}")
