"""Build the API reference pages from the LuaLS annotations in api/types/*.lua.

The annotations are what LuaLS and the API surface check already keep in step with the runtime, so the website's
reference is regenerated from them on every build instead of being maintained by hand. Called by render_site.py.
"""
import re
from html import escape
from pathlib import Path

TYPES = Path("api/types")
OPEN, CLOSE = "([<{", ")]>}"


def split_type(text):
    """Split '<type> <description>' where the type may contain spaces inside fun(...) and around | , :."""
    depth, i, n = 0, 0, len(text)
    while i < n:
        c = text[i]
        if c in OPEN:
            depth += 1
        elif c in CLOSE:
            depth -= 1
        elif c == " " and depth <= 0:
            before = text[:i].rstrip()
            after = text[i:].lstrip()
            if before.endswith(("|", ",", ":")) or after.startswith(("|", ":", ",")) or not before:
                i += 1
                continue
            return before, after.strip()
        i += 1
    return text.strip(), ""


def parse_file(path):
    lines = path.read_text(encoding="utf-8").split("\n")
    subject, guide = path.stem, None
    for line in lines[:6]:
        m = re.match(r"-- PandemoniumAPI: LuaLS annotations for (.*)\.$", line)
        if m:
            subject = m.group(1)
        m = re.match(r"-- Guide: (\S+)", line)
        if m:
            guide = m.group(1)
    def reset_pending():
        return {"params": [], "returns": [], "overloads": [], "deprecated": False}

    items, doc, pending, current = [], [], reset_pending(), None

    for raw in lines:
        line = raw.rstrip()
        if line.startswith("---@class "):
            name, _, parent = line[10:].strip().partition(":")
            current = {"kind": "class", "name": name.strip(), "parent": parent.strip(), "doc": doc, "fields": []}
            items.append(current)
            doc = []
        elif line.startswith("---@field "):
            body = line[10:].strip()
            m = re.match(r"(\[[^\]]+\]|[\w.]+)(\?)?\s+(.*)", body)
            if m and current is not None and current["kind"] == "class":
                typ, desc = split_type(m.group(3))
                current["fields"].append({"name": m.group(1), "optional": bool(m.group(2)), "type": typ,
                                          "desc": " ".join(doc + [desc]).strip()})
                doc = []
        elif line.startswith("---@alias "):
            body = line[10:].strip()
            name, _, typ = body.partition(" ")
            current = {"kind": "alias", "name": name, "type": typ.strip(), "doc": doc, "values": []}
            items.append(current)
            doc = []
        elif line.startswith("---|"):
            if current is not None and current["kind"] == "alias":
                body = line[4:].strip()
                m = re.match(r'("[^"]*"|\'[^\']*\'|\S+)\s*#?\s*(.*)', body)
                if m:
                    current["values"].append((m.group(1), m.group(2).strip()))
        elif line.startswith("---@param "):
            m = re.match(r"([\w.]+\??)\s+(.*)", line[10:].strip())
            if m:
                typ, desc = split_type(m.group(2))
                pending["params"].append((m.group(1), typ, desc))
        elif line.startswith("---@return "):
            typ, desc = split_type(line[11:].strip())
            pending["returns"].append((typ, desc))
        elif line.startswith("---@overload "):
            pending["overloads"].append(line[13:].strip())
        elif line.startswith("---@deprecated"):
            pending["deprecated"] = True
        elif line.startswith("---@"):
            continue  # @meta, @type, @operator, @diagnostic: nothing to show
        elif line.startswith("---"):
            text = line[3:]
            doc.append(text[1:] if text.startswith(" ") else text)
        else:
            m = re.match(r"function\s+([\w.:]+)\s*\(([^)]*)\)", line)
            if m:
                items.append({"kind": "function", "name": m.group(1), "args": m.group(2), "doc": doc, **pending})
            # any code or blank line ends the current doc comment, pending tags and class/alias
            doc, pending, current = [], reset_pending(), None
    return {"file": path.stem, "subject": subject, "guide": guide, "items": items}


def build(md):
    """Return [(page path, title, html body)] for the reference index and one page per annotation file."""
    files = [parse_file(p) for p in sorted(TYPES.glob("*.lua"))]
    where = {}  # type name -> page
    for f in files:
        for item in f["items"]:
            if item["kind"] in ("class", "alias"):
                where.setdefault(item["name"], f["file"])

    def inline(text):
        return md.renderInline(text) if text else ""

    def typ(text, here):
        out = escape(text)

        def link(m):
            name = m.group(0)
            page = where.get(name)
            if not page:
                return name
            href = f"#{anchor(name)}" if page == here else f"{page}.html#{anchor(name)}"
            return f'<a href="{href}">{name}</a>'
        return "<code>" + re.sub(r"\b(?:Pndm|Script|Remote|Unreal)[\w.]*\b|\b[A-Z]\w*Delegate\b", link, out) + "</code>"

    def anchor(name):
        return re.sub(r"[^\w-]", "-", name)

    # Follow the same typed fields an author sees after typing "Mod.".
    classes = {item["name"]: item for f in files for item in f["items"] if item["kind"] == "class"}
    paths = {"Pndm.Mod": "Mod"}
    pending = ["Pndm.Mod"]
    while pending:
        name = pending.pop()
        for field in classes[name]["fields"]:
            child = field["type"]
            if child in classes and child not in paths:
                paths[child] = paths[name] + "." + field["name"]
                pending.append(child)

    pages = []
    rows = []
    results = []
    for f in files:
        here = f["file"]
        title = re.sub(r"`", "", f["subject"])
        title = title[:1].upper() + title[1:]
        body = ['<p class="eyebrow"><a href="index.html">← Search API reference</a></p>', f"<h1>{escape(title)}</h1>"]
        intro = f"Generated from <code>api/types/{here}.lua</code>."
        if f["guide"]:
            guide = f["guide"].replace(".md", ".html")
            intro += f' Examples and notes: <a href="../{guide}">the guide</a>.'
        body.append(f"<p>{intro}</p>")
        for item in f["items"]:
            name = item["name"]
            results.append((name, f"{here}.html#{anchor(name)}"))
            if item["kind"] == "class":
                head = escape(name) + (f' <span class="meta">extends {typ(item["parent"], here)}</span>' if item["parent"] else "")
                body.append(f'<h2 id="{anchor(name)}" class="ref">{head}</h2>')
                if item["doc"]:
                    body.append(md.render("\n".join(item["doc"])))
                if item["fields"]:
                    body.append("<table><tr><th>Field</th><th>Type</th><th>Description</th></tr>")
                    for fld in item["fields"]:
                        opt = "?" if fld["optional"] else ""
                        field_id = anchor(name + "." + fld["name"])
                        results.append((paths.get(name, name) + "." + fld["name"], f"{here}.html#{field_id}"))
                        body.append(f'<tr id="{field_id}"><td><code>{escape(fld["name"])}{opt}</code></td><td>{typ(fld["type"], here)}</td>'
                                    f"<td>{inline(fld['desc'])}</td></tr>")
                    body.append("</table>")
            elif item["kind"] == "alias":
                body.append(f'<h3 id="{anchor(name)}" class="ref">{escape(name)}</h3>')
                if item["doc"]:
                    body.append(md.render("\n".join(item["doc"])))
                if item["type"]:
                    body.append(f"<p>{typ(item['type'], here)}</p>")
                if item["values"]:
                    body.append("<table><tr><th>Value</th><th>Meaning</th></tr>")
                    for value, desc in item["values"]:
                        body.append(f"<tr><td>{typ(value, here)}</td><td>{inline(desc)}</td></tr>")
                    body.append("</table>")
            else:
                sig = f"{name}({item['args']})"
                dep = ' <span class="meta">deprecated</span>' if item["deprecated"] else ""
                body.append(f'<h3 id="{anchor(name)}" class="ref"><code>{escape(sig)}</code>{dep}</h3>')
                if item["doc"]:
                    body.append(md.render("\n".join(item["doc"])))
                if item["params"] or item["returns"]:
                    body.append("<table><tr><th></th><th>Type</th><th>Description</th></tr>")
                    for pname, ptype, pdesc in item["params"]:
                        body.append(f"<tr><td><code>{escape(pname)}</code></td><td>{typ(ptype, here)}</td><td>{inline(pdesc)}</td></tr>")
                    for rtype, rdesc in item["returns"]:
                        body.append(f'<tr><td><span class="meta">returns</span></td><td>{typ(rtype, here)}</td><td>{inline(rdesc)}</td></tr>')
                    body.append("</table>")
                for o in item["overloads"]:
                    body.append(f"<p><span class=\"meta\">also</span> {typ(o, here)}</p>")
        pages.append((Path("reference") / f"{here}.html", title, "\n".join(body)))
        rows.append(f'<tr><td><a href="{here}.html">{escape(title)}</a></td><td><code>{here}.lua</code></td></tr>')
    links = [f'<li><a href="{url}"><code>{escape(label)}</code></a></li>'
             for label, url in sorted(results, key=lambda pair: pair[0].lower())]
    index = ['<img class="api-logo" src="@ROOT@brand/wordmark-api.svg" alt="PandemoniumAPI">', "<h1>API reference</h1>",
             '<div hidden><label for="api-search">Find a function, field or type</label>'
             '<input type="search" id="api-search" placeholder="Try Mod.ui.toast, addDrink or Pndm.Keys" '
             'aria-controls="api-results" autocomplete="off">'
             '<p role="status" id="api-count"></p><ul id="api-results" hidden>', *links, '</ul></div>',
             '<h2>Browse by area</h2>',
             "<p>Every class, field and function of the mod API, generated from the editor annotations in "
             '<a href="@REPO@/tree/main/api/types"><code>api/types</code></a> on each release of the site. '
             'For examples and explanations, read the <a href="../docs/MODDING.html">modding guide</a> and the '
             '<a href="../docs/api/README.html">API guides</a>.</p>',
             "<table><tr><th>Area</th><th>Source</th></tr>", *rows, "</table>"]
    pages.insert(0, (Path("reference/index.html"), "API reference", "\n".join(index)))
    return pages
