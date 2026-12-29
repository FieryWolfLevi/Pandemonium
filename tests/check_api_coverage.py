#!/usr/bin/env python3
"""Report per-public-API coverage of LuaLS, docs, examples and Lua unit tests.

Usage: python3 tests/check_api_coverage.py [--root REPO] [--lua LUA]
       [--json] [--report FILE] [--fail-on-missing] [--self-test]

The inventory is built from the live facade probe in check_api_surface.py. Each
runtime callable, table, field, event and handle type receives four evidence
flags:

* luals     - an annotation exists in api/types/*.lua
* reference - the path/name appears in docs/api/*.md or docs/MODDING.md
* snippet   - the path/name is used in examples/*/main.lua or in an inline or
              fenced code snippet in the docs (docs_snippet is reported too)
* unit_test - a static reference inside a test callback in tests/test_*.lua

Unit-test mapping is static code-reference evidence, not proof that a callback
executed or that the game ran.  Only tokens inside a ``test(...)`` /
``T.test(...)`` callback count: comments, string data, titles, assignments,
unrelated/shadowed aliases and statements after the callback's ``end`` do not.
Genuine ``require`` module aliases, ``Mod.*`` chains, supported local aliases
and local test facade helpers are resolved to public paths.  Local helper
definitions use their own lexical definition scope, parameters and per-callback
identity: same-name helpers in separate tests cannot overwrite each other,
parameter bindings shadow outer names (including ``Mod``), test-callback
reassignment of ``Mod`` does not leak into later callbacks, and uncalled
helpers contribute no API or event evidence.  A table/field is covered when a
descendant is referenced.  Removing a test block or test file drops its
evidence on the next run.  Event evidence is a genuine short-string argument in
the event-name position of the corresponding event API (for example
``Mod.game.on``, ``Mod.events.on``/``emit``, ``Mod.net.on``,
``Mod.dialogue.react``, ``Mod.world.on``, ``Mod.effects.on``,
``Mod.endings.on``, ``Mod.game.souls.on``, ``Mod.game.famRules.on`` and the
lifecycle module's ``on``/``trigger``).  Channels, topics, payload data, peer
ids, unrelated receivers, shadowed receivers, generic buses and payload string
positions are ignored, including through ``pcall``.

Closure bindings are shared cells: reassigning a captured facade before a
helper call invalidates credit and helper mutations propagate.  Helper callback
parameters are lexically scoped and reassignment-checked: only a real call to
the parameter invokes a passed callback; local/non-local ``cb = function()``
reassignments and nested shadows do not credit the passed callback; forwarded
ignored callbacks reject while forwarded invoked callbacks credit.  Parallel,
chained, parenthesized, dotted, colon, indexed and function-definition
assignment targets are not API uses, including parenthesized prefixes followed by `.field`, `[index]` or
`:method`, whole parenthesized targets and genuine parenthesized-prefix calls.
Shadowed ``pcall``/``xpcall``/``require`` are resolved by lexical
binding: local functions/assignments/parameters with those names are not
builtins and do not construct facade roots.  Callback arguments count only
when the called helper invokes or registers them as an event handler;
``xpcall`` credits position 0 main but not the error handler, and ``pcall``
expected-failure calls do not credit event handlers.  Event obligations are
additionally gated per declaring receiver namespace (64 receiver/event pairs)
while the legacy 42 distinct-name summary is preserved.

The negative control (--self-test) copies the relevant tree to a temporary
directory, removes one example file, one test file and one test block, and
asserts that the report records the lost evidence and rejects false closure,
parallel, assignment-target, callback, xpcall, expected-failure, uncalled
helper and generic-bus evidence while preserving positive controls.
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import check_api_surface as surface  # noqa: E402

ROOT = HERE.parent
NAME = r"[A-Za-z_][A-Za-z0-9_]*"
PATH_RE = re.compile(r"(?<![\w.])Mod(?:\." + NAME + r")+(?![\w.])")
QUOTED_EVENT_RE = re.compile(r"""["']([A-Za-z_][A-Za-z0-9_]*?)["']""")

# Public roots exposed by implementation modules.  Internal modules that are
# merged into a public table list that table; callable roots (Mod.hook etc.)
# are matched directly by the module function name.
MODULE_ROOTS = {
    "api.util": ["Mod.util"],
    "api.timer": ["Mod.timer"],
    "api.keys": ["Mod.keys"],
    "api.hooks": ["Mod.hook", "Mod.onObject"],
    "api.objects": ["Mod.find", "Mod.findAll", "Mod.findByName", "Mod.isValid", "Mod.findWhenReady", "Mod.reflect"],
    "api.moddata": ["Mod.data"],
    "api.events": ["Mod.events", "Mod.export", "Mod.import"],
    "api.lang": ["Mod.lang"],
    "api.game_events": ["Mod.game"],
    "api.game": ["Mod.game"],
    "api.game_defs": ["Mod.game"],
    "api.game_settings": ["Mod.game.settings"],
    "api.game_drinks_ext": ["Mod.game.drinks", "Mod.game.rules", "Mod.addDrink", "Mod.nextDrinkModifier"],
    "api.game_cards_ext": ["Mod.game.tricks", "Mod.game.levels", "Mod.addCard"],
    "api.game_rules_ext": ["Mod.game.famRules", "Mod.game.fam", "Mod.addRule"],
    "api.game_souls": ["Mod.game.souls", "Mod.game.player", "Mod.game.keys", "Mod.addSoul"],
    "api.game_levels_ext": ["Mod.game.levels", "Mod.game.player"],
    "api.game_minigames": ["Mod.game.minigames"],
    "api.game_phases": ["Mod.game"],
    "api.coin_sources": ["Mod.game"],
    "api.battle": ["Mod.battle"],
    "api.battle_speed": ["Mod.battle", "Mod.anim"],
    "api.anim": ["Mod.anim"],
    "api.assets": ["Mod.assets"],
    "api.media": ["Mod.audio", "Mod.media"],
    "api.bridge": ["Mod.bridge"],
    "api.chobi_story": ["Mod.cutscene", "Mod.dialogue", "Mod.audio"],
    "api.cutscene": ["Mod.cutscene"],
    "api.debug": ["Mod.debug"],
    "api.dialogue": ["Mod.dialogue"],
    "api.dialogue_defs": ["Mod.dialogue"],
    "api.effects": ["Mod.effects"],
    "api.endings": ["Mod.endings"],
    "api.enum": ["Mod.enum"],
    "api.input": ["Mod.input"],
    "api.lifecycle": ["Mod.game"],
    "api.loader": ["Mod.loader"],
    "api.modes": ["Mod.modes"],
    "api.net": ["Mod.net"],
    "api.random": ["Mod.random"],
    "api.route": ["Mod.route"],
    "api.run_state": ["Mod.run"],
    "api.safe": ["Mod.safe"],
    "api.status": ["Mod.status"],
    "api.storage": ["Mod.storage"],
    "api.text": ["Mod.text"],
    "api.text_shaping": ["Mod.text"],
    "api.toast_queue": ["Mod.ui"],
    "api.trophies": ["Mod.trophies"],
    "api.ui_focus": ["Mod.ui.focus", "Mod.ui.buttonGuide"],
    "api.ui_overlay": ["Mod.ui"],
    "api.ui_toast": ["Mod.ui"],
    "api.ui_widgets": ["Mod.ui"],
    "api.world": ["Mod.world", "Mod.fx", "Mod.console"],
    "api.achievements": ["Mod.achievements"],
    "api.features": ["Mod.features", "Mod.hasFeature", "Mod.requireFeature"],
    "api.counters": ["Mod.counters"],
    "core.profiler": ["Mod.debug.profiler"],
    "core.profiles": ["Mod.loader.profiles"],
    "core.inspector": ["Mod.debug.inspector"],
    "core.event_logger": ["Mod.debug.eventLog"],
    "core.scenario": ["Mod.debug.scenario"],
    "core.loader": ["Mod.loader"],
    "core.console": ["Mod.console"],
}

# Stub field/global types do not carry return types for these four module
# methods because parse_stubs records class methods as "fun()".
HANDLE_RETURNERS = {
    "Pndm.HookHandle": ["Mod.hook"],
    "Pndm.ObjectHookHandle": ["Mod.onObject"],
    "Pndm.SafeHookHandle": ["Mod.safe.hook"],
    "Pndm.SafePatchHandle": ["Mod.safe.patchProperty"],
}

# Event-name vocabularies mirrored from the public runtime APIs.  Event evidence
# is only credited when a short string literal occupies the API's event argument
# position, not when a payload, channel, topic, peer or arbitrary string happens
# to equal a public event name.
GAME_EVENTS = {
    "gameStart", "roundChange", "turnStart", "drink", "coinsChanged", "dialogue",
    "trickUsed", "lifeLost", "levelChange", "phase", "alcoholChanged",
    "cardTierChanged", "ruleChanged", "battleEnd", "lineup", "reroll",
    "coinsChanging", "bunny", "soulAcquired",
}
DIALOGUE_REACTION_EVENTS = {
    "drink", "trick", "win", "lose", "draw", "ruleChange", "soul",
    "barTalk", "turnStart",
}
NET_EVENTS = {
    "lobbyCreated", "lobbyJoined", "memberJoined", "memberLeft",
    "lobbyDataUpdated", "sessionFailed",
}
WORLD_EVENTS = {"interact", "enterRoom"}
LIFECYCLE_EVENTS = {"newGame", "gameOver", "ending", "runReset"}
ENDING_EVENTS = {"ending"}
EFFECT_EVENTS = {"applied", "removed", "expired", "*"}
SOUL_EVENTS = {"swallow"}
FAMRULE_EVENTS = GAME_EVENTS | {"ruleChanged"}
MODULE_DIRECT_ROOTS = {
    "api.util": {"Mod.util"},
    "api.objects": {"Mod.find", "Mod.findAll", "Mod.findByName", "Mod.isValid"},
}
LUA_KEYWORDS = {
    "and", "break", "do", "else", "elseif", "end", "false", "for", "function",
    "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return",
    "then", "true", "until", "while",
}
LUA_TOKEN_NAME_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
LUA_TOKEN_NUMBER_RE = re.compile(r"0[xX][0-9A-Fa-f]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?")
LUA_TOKEN_LONG_OPEN_RE = re.compile(r"\[(=*)\[")
FENCE_RE = re.compile(r"^```[^\n]*\n(.*?)^```[ \t]*$", re.M | re.S)
INLINE_RE = re.compile(r"`([^`\n]+)`")


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def add_ancestors(paths, public):
    result = set(paths)
    for path in list(paths):
        parts = path.split(".")
        for index in range(2, len(parts)):
            ancestor = ".".join(parts[:index])
            if ancestor in public:
                result.add(ancestor)
    return result


def stub_has_any(path, stubs):
    """True when a public path has any LuaLS field/global annotation."""
    if path in stubs["globals"]:
        return True
    parts = path.split(".")[1:]
    candidates = {"Pndm.Mod"}
    for index, name in enumerate(parts):
        expanded, pending = set(), list(candidates)
        while pending:
            item = pending.pop()
            if item not in expanded:
                expanded.add(item)
                pending.extend(stubs["parents"].get(item, ()))
        types = [t for owner in expanded for t in stubs["classes"].get(owner, {}).get(name, [])]
        if not types:
            return False
        if index == len(parts) - 1:
            return True
        next_candidates = set()
        for kind in types:
            token = kind.split(None, 1)[0]
            next_candidates.update(re.findall(r"Pndm\.[A-Za-z_][\w.]*", token))
        candidates = next_candidates
    return False


def docs_files(root: Path):
    return [root / "docs/MODDING.md", *sorted((root / "docs/api").glob("*.md"))]


def example_files(root: Path):
    return sorted((root / "examples").glob("*/main.lua"))


def docs_snippet_text(root: Path) -> tuple[str, str]:
    """Return (fenced, inline) snippet text from docs/api and docs/MODDING."""
    fenced, inline = [], []
    for path in docs_files(root):
        if not path.is_file():
            continue
        text = read_text(path)
        for match in FENCE_RE.finditer(text):
            fenced.append(match.group(1))
        for match in INLINE_RE.finditer(text):
            inline.append(match.group(1))
    return "\n".join(fenced), "\n".join(inline)


def collect_examples(root: Path):
    """Return path -> sorted example relative paths; also per-example refs."""
    refs = defaultdict(set)
    for path in example_files(root):
        rel = str(path.relative_to(root))
        for ref in PATH_RE.findall(read_text(path)):
            refs[ref].add(rel)
    return refs


def event_in_text(event: str, text: str) -> bool:
    pattern = re.compile(r"(?<![\w])" + re.escape(event) + r"(?![\w])")
    return bool(pattern.search(text)) or ('"' + event + '"') in text or ("'" + event + "'") in text


def collect_snippet_refs(root: Path, public):
    """Evidence of API/event usage in examples and docs code snippets."""
    refs = {"example": defaultdict(set), "docs_snippet": defaultdict(set), "snippet": defaultdict(set)}
    for path in example_files(root):
        rel = str(path.relative_to(root))
        for ref in PATH_RE.findall(read_text(path)):
            for item in add_ancestors({ref}, public):
                refs["example"][item].add(rel)
                refs["snippet"][item].add(rel)
    fenced, inline = docs_snippet_text(root)
    snippet_text = fenced + "\n" + inline
    for path in docs_files(root):
        if not path.is_file():
            continue
        text = read_text(path)
        rel = str(path.relative_to(root))
        code = []
        for match in FENCE_RE.finditer(text):
            code.append(match.group(1))
        for match in INLINE_RE.finditer(text):
            code.append(match.group(1))
        for block in code:
            for ref in PATH_RE.findall(block):
                for item in add_ancestors({ref}, public):
                    refs["docs_snippet"][item].add(rel)
                    refs["snippet"][item].add(rel)
    # events are plain strings; match them inside code/example text
    return refs, snippet_text


def collect_event_snippets(root: Path):
    example_text = "\n".join(read_text(p) for p in example_files(root))
    fenced, inline = docs_snippet_text(root)
    return example_text, fenced + "\n" + inline


def match_chain(roots, chain, public):
    out = set()
    for root in roots:
        candidate_chain = chain
        tail = root.split(".")[-1]
        if candidate_chain == tail:
            candidate_chain = ""
        elif candidate_chain.startswith(tail + "."):
            candidate_chain = candidate_chain[len(tail) + 1:]
        candidate = root + ("." + candidate_chain if candidate_chain else "")
        if candidate in public:
            out.add(candidate)
        parts = candidate_chain.split(".") if candidate_chain else []
        for index in range(1, min(len(parts), 3) + 1):
            candidate = root + "." + ".".join(parts[:index])
            if candidate in public:
                out.add(candidate)
    return out


def public_prefixes(public):
    prefixes = set(public)
    for path in public:
        parts = path.split(".")
        for index in range(2, len(parts)):
            prefixes.add(".".join(parts[:index]))
    return prefixes


class LuaToken:
    __slots__ = ("kind", "value", "start", "end", "line")

    def __init__(self, kind, value, start, end, line):
        self.kind = kind
        self.value = value
        self.start = start
        self.end = end
        self.line = line


LUA_ESCAPES = {
    "a": "\a", "b": "\b", "f": "\f", "n": "\n", "r": "\r",
    "t": "\t", "v": "\v", "\\": "\\", '"': '"', "'": "'",
}


def decode_lua_string(raw: str) -> str:
    """Decode the common Lua short-string escapes without executing Lua."""
    body = raw[1:-1]
    out = []
    index = 0
    while index < len(body):
        char = body[index]
        if char != "\\":
            out.append(char)
            index += 1
            continue
        index += 1
        if index >= len(body):
            break
        char = body[index]
        if char in LUA_ESCAPES:
            out.append(LUA_ESCAPES[char])
            index += 1
        elif char == "z":
            index += 1
            while index < len(body) and body[index].isspace():
                index += 1
        elif char == "x":
            digits = re.match(r"[0-9A-Fa-f]{2}", body[index + 1:])
            if digits:
                out.append(chr(int(digits.group(), 16)))
                index += 1 + len(digits.group())
            else:
                out.append("x")
                index += 1
        elif char.isdigit():
            digits = re.match(r"[0-9]{1,3}", body[index:])
            out.append(chr(int(digits.group()) & 0xFF))
            index += len(digits.group())
        elif char == "u" and index + 1 < len(body) and body[index + 1] == "{":
            close = body.find("}", index + 2)
            if close >= 0:
                try:
                    out.append(chr(int(body[index + 2:close], 16)))
                except (ValueError, OverflowError):
                    pass
                index = close + 1
            else:
                index += 1
        elif char in "\r\n":
            out.append("\n")
            index += 1
        else:
            out.append(char)
            index += 1
    return "".join(out)


def lua_tokens(source: str) -> list[LuaToken]:
    """Tokenize enough Lua to mask comments/strings and resolve test scopes.

    Long brackets, long comments, short strings with escapes, identifiers,
    numbers and punctuation are kept as tokens.  Comments are discarded.  This
    is a lexer for static evidence, not a Lua parser or source validator.
    """
    import bisect
    newlines = [index for index, char in enumerate(source) if char == "\n"]

    def line_at(offset):
        return bisect.bisect_right(newlines, offset) + 1

    tokens = []
    index = 0
    length = len(source)
    while index < length:
        char = source[index]
        if char.isspace():
            index += 1
            continue
        if source.startswith("--", index):
            long_open = LUA_TOKEN_LONG_OPEN_RE.match(source, index + 2)
            if long_open:
                close = "]" + long_open.group(1) + "]"
                end = source.find(close, index + 2 + len(long_open.group(0)))
                index = length if end < 0 else end + len(close)
            else:
                end = source.find("\n", index + 2)
                index = length if end < 0 else end + 1
            continue
        if char == "[":
            long_open = LUA_TOKEN_LONG_OPEN_RE.match(source, index)
            if long_open:
                close = "]" + long_open.group(1) + "]"
                content_start = index + len(long_open.group(0))
                end = source.find(close, content_start)
                if end < 0:
                    value = source[content_start:]
                    cursor = length
                else:
                    value = source[content_start:end]
                    cursor = end + len(close)
                if value.startswith("\r\n"):
                    value = value[2:]
                elif value.startswith("\n"):
                    value = value[1:]
                tokens.append(LuaToken("long_string", value, index, cursor, line_at(index)))
                index = cursor
                continue
        if char in ('"', "'"):
            quote = char
            cursor = index + 1
            while cursor < length:
                current = source[cursor]
                if current == "\\":
                    cursor += 2
                elif current == quote:
                    cursor += 1
                    break
                else:
                    cursor += 1
            raw = source[index:cursor]
            value = decode_lua_string(raw) if len(raw) >= 2 and raw[-1] == quote else raw[1:]
            tokens.append(LuaToken("string", value, index, cursor, line_at(index)))
            index = cursor
            continue
        name = LUA_TOKEN_NAME_RE.match(source, index)
        if name:
            value = name.group()
            tokens.append(LuaToken("name", value, index, index + len(value), line_at(index)))
            index += len(value)
            continue
        number = LUA_TOKEN_NUMBER_RE.match(source, index)
        if number:
            value = number.group()
            tokens.append(LuaToken("other", value, index, index + len(value), line_at(index)))
            index += len(value)
            continue
        matched = False
        for operator in ("...", "..", "==", "~=", "<=", ">=", "::", "//", "<<", ">>"):
            if source.startswith(operator, index):
                tokens.append(LuaToken("punct", operator, index, index + len(operator), line_at(index)))
                index += len(operator)
                matched = True
                break
        if matched:
            continue
        tokens.append(LuaToken("punct", char, index, index + 1, line_at(index)))
        index += 1
    return tokens


class LuaTestBlock:
    __slots__ = ("name", "func_start", "end")

    def __init__(self, name, func_start, end):
        self.name = name
        self.func_start = func_start
        self.end = end


def find_block_end(tokens: list[LuaToken], start: int):
    """Return the token index closing the block opened at start, if any."""
    stack = []
    for index in range(start, len(tokens)):
        token = tokens[index]
        value = token.value
        if token.kind == "name" and value in ("function", "if", "for", "while", "repeat"):
            if value in ("for", "while"):
                stack.append({"type": value, "awaiting_do": True})
            else:
                stack.append(value)
        elif token.kind == "name" and value == "do":
            if stack and isinstance(stack[-1], dict) and stack[-1].get("awaiting_do"):
                stack[-1]["awaiting_do"] = False
            else:
                stack.append("do")
        elif token.kind == "name" and value == "end":
            if not stack:
                return None
            stack.pop()
            if not stack:
                return index
        elif token.kind == "name" and value == "until":
            if stack and stack[-1] == "repeat":
                stack.pop()
                if not stack:
                    return index
    return None


def lua_test_blocks(tokens: list[LuaToken]):
    """Yield test callbacks with their real titles; stop at each callback end."""
    index = 0
    while index < len(tokens):
        token = tokens[index]
        if token.kind == "name" and token.value == "test":
            qualified = (index >= 2 and tokens[index - 1].value == "."
                         and tokens[index - 2].value == "T")
            member = index >= 1 and tokens[index - 1].value == "."
            if not member or qualified:
                if (index + 4 < len(tokens)
                        and tokens[index + 1].value == "("
                        and tokens[index + 2].kind == "string"
                        and tokens[index + 3].value == ","
                        and tokens[index + 4].value == "function"):
                    end = find_block_end(tokens, index + 4)
                    if end is not None:
                        yield LuaTestBlock(tokens[index + 2].value, index + 4, end)
        index += 1


def split_top_level(tokens: list[LuaToken], separator: str = ","):
    parts, current, depth = [], [], 0
    for token in tokens:
        if token.value in ("(", "{", "["):
            depth += 1
        elif token.value in (")", "}", "]"):
            depth = max(0, depth - 1)
        if token.value == separator and depth == 0:
            parts.append(current)
            current = []
        else:
            current.append(token)
    if current or parts:
        parts.append(current)
    return parts


def strip_parentheses(tokens: list[LuaToken]):
    while len(tokens) >= 2 and tokens[0].value == "(" and tokens[-1].value == ")":
        depth = 0
        closes_at_end = True
        for index, token in enumerate(tokens):
            if token.value == "(":
                depth += 1
            elif token.value == ")":
                depth -= 1
                if depth == 0 and index != len(tokens) - 1:
                    closes_at_end = False
                    break
        if not closes_at_end:
            break
        tokens = tokens[1:-1]
    return tokens


class Binding:
    """A mutable lexical binding cell shared by closures that captured it."""
    __slots__ = ("roots", "fallback", "fields", "bundle")

    def __init__(self, roots=None, fallback=False, bundle=False):
        self.roots = set(roots or ())
        self.fallback = bool(fallback)
        self.fields = {}
        self.bundle = bool(bundle)


def lookup_cell(name: str, scopes):
    """Return the visible binding cell for name, or None for the Mod default."""
    for scope in reversed(scopes.stack):
        if name in scope:
            return scope[name]
    return None


def lookup_binding(name: str, scopes):
    """Return (root set, allow file-root fallback) for a visible binding."""
    if name == "Mod":
        cell = lookup_cell("Mod", scopes)
        if cell is not None:
            return set(cell.roots), cell.fallback
        return {"Mod"}, False
    cell = lookup_cell(name, scopes)
    if cell is not None:
        return set(cell.roots), cell.fallback
    return set(), False


def make_binding(binding):
    roots, fallback = binding[:2]
    bundle = binding[2] if len(binding) > 2 else False
    return Binding(roots, fallback, bundle)


def is_builtin_global(name, scopes):
    """True only when the name has no lexical local/parameter/helper binding."""
    return lookup_cell(name, scopes) is None


def clone_binding_cell(cell):
    copy = Binding(cell.roots, cell.fallback, cell.bundle)
    for field_name, field_cell in cell.fields.items():
        copy.fields[field_name] = clone_binding_cell(field_cell)
    return copy


def clone_binding_stack(stack):
    """Deep-copy binding cells for side-effect-free helper analysis."""
    return [{name: clone_binding_cell(cell) for name, cell in scope.items()} for scope in stack]


def assign_binding(name: str, binding, scopes, bundle=False):
    """Update the nearest captured binding cell in place (Lua closure semantics)."""
    roots, fallback = binding[:2]
    cell = lookup_cell(name, scopes)
    if cell is not None:
        cell.roots = set(roots)
        cell.fallback = fallback
        cell.fields = {}
        cell.bundle = bool(bundle)
        return
    if (scopes.frames and isinstance(scopes.frames[-1], dict)
            and scopes.frames[-1].get("isolated")):
        scopes.stack[-1][name] = Binding(roots, fallback, bundle)
        return
    scopes.stack[0][name] = Binding(roots, fallback, bundle)


def local_helper_functions(tokens):
    """Return names of local helper functions defined in a test file."""
    helpers = set()
    for index, token in enumerate(tokens):
        if token.kind == "name" and token.value == "local":
            if (index + 2 < len(tokens) and tokens[index + 1].value == "function"
                    and tokens[index + 2].kind == "name"):
                helpers.add(tokens[index + 2].value)
            elif (index + 4 < len(tokens) and tokens[index + 1].kind == "name"
                  and tokens[index + 2].value == "=" and tokens[index + 3].value == "function"):
                helpers.add(tokens[index + 1].value)
    return helpers


def function_body_tokens(tokens, func_index):
    end = find_block_end(tokens, func_index)
    if end is None:
        return None
    position = func_index + 1
    while position < len(tokens) and tokens[position].value != "(":
        if tokens[position].value in LUA_KEYWORDS and tokens[position].value != "function":
            return None
        position += 1
    if position >= len(tokens):
        return None
    depth = 0
    cursor = position
    while cursor < len(tokens):
        value = tokens[cursor].value
        if value == "(":
            depth += 1
        elif value == ")":
            depth -= 1
            if depth == 0:
                return tokens[cursor + 1:end]
        cursor += 1
    return None


class HelperDefinition:
    __slots__ = ("marker", "name", "params", "body", "closure_stack", "self_cell")

    def __init__(self, marker, name, params, body, closure_stack):
        self.marker = marker
        self.name = name
        self.params = params
        self.body = body
        self.closure_stack = closure_stack
        self.self_cell = None


class HelperResult:
    __slots__ = ("returns", "refs", "events")

    def __init__(self):
        self.returns = []
        self.refs = set()
        self.events = set()


def copy_binding_stack(stack):
    """Snapshot lexical scope maps but share the captured binding cells."""
    return [dict(scope) for scope in stack]


def is_helper_function_token(tokens, index):
    if tokens[index].value != "function":
        return False
    if index >= 1 and tokens[index - 1].value == "local":
        return True
    if (index >= 3 and tokens[index - 3].value == "local"
            and tokens[index - 2].kind == "name" and tokens[index - 1].value == "="):
        return True
    return False


def register_helper_definition(tokens, func_index, name, scopes, self_reference):
    """Register a local helper with its lexical definition environment."""
    func_token = tokens[func_index]
    marker = f"~helper:{func_token.start}:{name}"
    params = [tokens[p].value for p in function_parameters(tokens, func_index)]
    body = function_body_tokens(tokens, func_index)
    if body is None:
        body = []
    closure_stack = copy_binding_stack(scopes.stack)
    definition = HelperDefinition(marker, name, params, body, closure_stack)
    if self_reference:
        cell = Binding({marker}, False)
        closure_stack[-1][name] = cell
        definition.self_cell = cell
    scopes.helper_defs[marker] = definition
    return marker


def evaluate_lua_multi_expr(tokens, scopes):
    """Return the list of bindings produced by an expression/helper call."""
    tokens = strip_parentheses(tokens)
    if not tokens:
        return [(set(), False)]
    if (tokens[0].kind == "name" and len(tokens) >= 2 and tokens[1].value == "("):
        roots, _fallback = lookup_binding(tokens[0].value, scopes)
        markers = [root for root in roots if root.startswith("~helper:")]
        if markers:
            args = call_arguments(tokens, 1)
            results = helper_call_bindings(markers[0], args, scopes)
            return results or [(set(), False)]
    # modenv.create(...) returns env, Mod.
    opener = None
    depth = 0
    for index, token in enumerate(tokens):
        if token.value == "(" and depth == 0:
            opener = index
            break
        if token.value in ("{", "["):
            depth += 1
    if opener:
        segments = chain_from_tokens(tokens[:opener])
        if segments and segments[-1] == "create":
            base = segments[:-1]
            roots = set()
            if base:
                roots, _fallback = lookup_binding(base[0], scopes)
                for segment in base[1:]:
                    roots = {root + "." + segment for root in roots}
            if "~module:core.modenv" in roots:
                return [(set(), False), ({"Mod"}, False)]
    return [evaluate_lua_expr(tokens, scopes)]


def helper_call_bindings(marker, arg_groups, scopes):
    """Evaluate a local helper in its lexical definition scope and arguments."""
    return run_helper(marker, arg_groups, scopes, collect_effects=False).returns


def run_helper(marker, arg_groups, caller_scopes, collect_effects=False, call_observer=None):
    """Run a local helper statically in its closure scope with bound parameters."""
    result = HelperResult()
    if getattr(caller_scopes, "helper_depth", 0) >= 4:
        return result
    definition = getattr(caller_scopes, "helper_defs", {}).get(marker)
    if not definition:
        return result
    analysis = getattr(caller_scopes, "helper_analysis", False)
    helper_defs = dict(caller_scopes.helper_defs) if analysis else caller_scopes.helper_defs
    temp = LuaScopes(caller_scopes.public, caller_scopes.helpers,
                     caller_scopes.file_roots, helper_defs)
    temp.helper_depth = getattr(caller_scopes, "helper_depth", 0) + 1
    temp.helper_analysis = analysis
    temp.stack = (clone_binding_stack(definition.closure_stack) if analysis
                  else copy_binding_stack(definition.closure_stack))
    temp.frames = []
    parameter_frame = {}
    for index, parameter in enumerate(definition.params):
        binding = (set(), False)
        if index < len(arg_groups):
            values = evaluate_lua_multi_expr(arg_groups[index], caller_scopes)
            if values:
                binding = (set(values[0][0]), values[0][1])
        parameter_frame[parameter] = make_binding(binding)
    temp.stack.append(parameter_frame)
    sink = HelperEffectSink() if collect_effects else None
    returns = []
    walk_lua_tokens(definition.body, temp, sink, test_func_starts=frozenset(),
                    capture_returns=returns, scan_nested_functions=False,
                    call_observer=call_observer)
    result.returns = returns
    if sink is not None:
        result.refs = sink.refs
        result.events = sink.events
    return result


def evaluate_lua_expr(tokens, scopes):
    """Resolve simple require/alias/factory expressions to roots and fallback.

    Module namespaces, internal constructors/singletons and public facade
    instances are distinct: a direct module require only credits explicitly
    direct-public functions, ``forMod`` results credit facade paths, and
    ``new`` internal controllers do not credit facade APIs.
    """
    tokens = strip_parentheses(tokens)
    if not tokens:
        return set(), False
    first = tokens[0]
    if (first.kind == "name" and first.value == "require"
            and is_builtin_global("require", scopes)):
        if (len(tokens) >= 4 and tokens[1].value == "("
                and tokens[2].kind == "string" and tokens[3].value == ")"):
            module = tokens[2].value
            if module == "core.modenv":
                return {"~module:core.modenv"}, False
            module_marker = {"~module:" + module} if module in MODULE_ROOTS or module == "core.modenv" else set()
            rest = tokens[4:]
            if not rest:
                if module in MODULE_DIRECT_ROOTS:
                    return set(MODULE_DIRECT_ROOTS[module]) | module_marker, False
                return module_marker, False
            if (rest[0].value == "." and len(rest) >= 3 and rest[2].value == "("):
                if rest[1].value == "forMod":
                    if module == "api.loader":
                        return set(MODULE_ROOTS.get(module, [])), False
                    return set(MODULE_ROOTS.get(module, [])), False
                if rest[1].value == "new":
                    return {"~internal_instance"}, False
            return set(), False
        return set(), False
    if first.kind != "name":
        return set(), False
    roots, fallback = lookup_binding(first.value, scopes)
    field_cell = lookup_cell(first.value, scopes)
    position = 1
    while (field_cell is not None and position + 1 < len(tokens)
           and tokens[position].value == "." and tokens[position + 1].kind == "name"
           and tokens[position + 1].value in field_cell.fields):
        field_cell = field_cell.fields[tokens[position + 1].value]
        roots = set(field_cell.roots)
        fallback = field_cell.fallback
        position += 2
    if position == 1 and len(tokens) >= 2 and tokens[1].value == "(":
        markers = [root for root in roots if root.startswith("~helper:")]
        if markers:
            args = call_arguments(tokens, 1)
            results = helper_call_bindings(markers[0], args, scopes)
            return results[0] if results else (set(), False)
    while (position + 1 < len(tokens) and tokens[position].value == "."
           and tokens[position + 1].kind == "name"):
        segment = tokens[position + 1].value
        if (segment in ("forMod", "new") and position + 2 < len(tokens)
                and tokens[position + 2].value == "("):
            markers = [root[len("~module:"):] for root in roots if root.startswith("~module:")]
            if segment == "forMod":
                clean = set()
                for module in markers:
                    clean.update(MODULE_ROOTS.get(module, []))
                return clean, False
            return {"~internal_instance"}, False
        if (segment == "create" and position + 2 < len(tokens)
                and tokens[position + 2].value == "("
                and any(root == "~module:core.modenv" for root in roots)):
            return {"Mod"}, False
        roots = {root + "." + segment for root in roots}
        position += 2
    if position >= len(tokens):
        return roots, fallback
    return set(), False


class LuaScopes:
    def __init__(self, public, helpers, file_roots, helper_defs=None):
        self.public = public
        self.helpers = helpers
        self.file_roots = file_roots
        self.helper_defs = helper_defs or {}
        self.helper_depth = 0
        self.helper_analysis = False
        self.stack = [{}]  # first entry is the chunk scope
        self.frames = []

    def push(self, frame):
        self.stack.append({})
        self.frames.append(frame)

    def pop(self):
        if self.frames:
            self.frames.pop()
            self.stack.pop()


def parse_target_suffix(tokens, position):
    """Parse `.field`, `:method` and `[index]` suffixes from position."""
    while position < len(tokens):
        value = tokens[position].value
        if (value in (".", ":") and position + 1 < len(tokens)
                and tokens[position + 1].kind == "name"):
            position += 2
        elif value == "[":
            depth = 1
            position += 1
            while position < len(tokens) and depth:
                if tokens[position].value == "[":
                    depth += 1
                elif tokens[position].value == "]":
                    depth -= 1
                position += 1
            if depth:
                return None
        else:
            break
    return position


def closing_grouping_parens(tokens, chain_start, position):
    """Advance over `)` chars closing grouping parens that wrap chain_start."""
    while position < len(tokens) and tokens[position].value == ")":
        depth = 0
        opener = None
        for cursor in range(position, -1, -1):
            value = tokens[cursor].value
            if value == ")":
                depth += 1
            elif value == "(":
                depth -= 1
                if depth == 0:
                    opener = cursor
                    break
        if opener is None or opener >= chain_start:
            break
        previous = tokens[opener - 1] if opener > 0 else None
        if previous is not None:
            if previous.kind == "name" and previous.value not in LUA_KEYWORDS:
                break
            if previous.kind in ("string", "other") or previous.value == "]":
                break
            if previous.value == ")":
                param_opener = None
                depth = 0
                for back in range(opener - 1, -1, -1):
                    value = tokens[back].value
                    if value == ")":
                        depth += 1
                    elif value == "(":
                        depth -= 1
                        if depth == 0:
                            param_opener = back
                            break
                before_param = tokens[param_opener - 1] if param_opener is not None and param_opener > 0 else None
                is_function_params = (
                    before_param is not None
                    and ((before_param.kind == "name" and before_param.value == "function")
                         or (before_param.kind == "name"
                             and param_opener >= 2
                             and tokens[param_opener - 2].value == "function")))
                if not is_function_params:
                    break
        position += 1
    return position


def target_end_through_parens(tokens, index):
    """Return the end of a target path, including parenthesized prefixes/suffixes."""
    position = parse_assignment_target(tokens, index)
    if position is None:
        return None
    while True:
        closed = closing_grouping_parens(tokens, index, position)
        suffix = parse_target_suffix(tokens, closed)
        if suffix is None:
            return None
        if suffix == position:
            return position
        position = suffix


def is_assignment_target_reference(tokens, index):
    """True when the name chain at index is an assignment target path."""
    position = target_end_through_parens(tokens, index)
    if position is None:
        return False
    if position < len(tokens) and tokens[position].value == "=":
        return True
    if position < len(tokens) and tokens[position].value == ",":
        depth = 0
        for token in tokens[:index]:
            if token.value == "{":
                depth += 1
            elif token.value == "}":
                depth = max(0, depth - 1)
        if depth != 0:
            return False
        cursor = position
        while cursor < len(tokens) and tokens[cursor].value == ",":
            cursor += 1
            end = parse_assignment_target(tokens, cursor)
            if end is None:
                return False
            closed = closing_grouping_parens(tokens, cursor, end)
            suffix = parse_target_suffix(tokens, closed)
            if suffix is None:
                return False
            cursor = suffix
        return cursor < len(tokens) and tokens[cursor].value == "="
    return False


def collect_lua_references(tokens, scopes, index):
    """Return public-path candidates for the chain beginning at index."""
    token = tokens[index]
    if token.kind != "name":
        return set()
    if is_assignment_target_reference(tokens, index):
        # An assignment target (including chained/parenthesized paths) is not a reference.
        return set()
    if token.value == "require" and is_builtin_global("require", scopes):
        if (index + 3 < len(tokens) and tokens[index + 1].value == "("
                and tokens[index + 2].kind == "string" and tokens[index + 3].value == ")"):
            module = tokens[index + 2].value
            if module in MODULE_DIRECT_ROOTS:
                roots = set(MODULE_DIRECT_ROOTS[module])
            elif module == "api.loader":
                roots = set(MODULE_ROOTS.get(module, []))
            else:
                roots = {"~module:" + module}
            position = index + 4
            if (position + 2 < len(tokens) and tokens[position].value == "."
                    and tokens[position + 1].value == "forMod"
                    and tokens[position + 2].value == "("):
                return {root for root in MODULE_ROOTS.get(module, []) if root in scopes.public}
        else:
            return set()
    else:
        roots, fallback = lookup_binding(token.value, scopes)
        if fallback and token.value == "Mod":
            roots.add("Mod")
        if not roots:
            return set()
        binding_cell = lookup_cell(token.value, scopes)
        allow_duplicate = binding_cell is not None and binding_cell.bundle
        position = index + 1
    chain = []
    while position < len(tokens):
        value = tokens[position].value
        if (value in (".", ":") and position + 1 < len(tokens)
                and tokens[position + 1].kind == "name"):
            chain.append(tokens[position + 1].value)
            position += 2
        elif (value == "[" and position + 2 < len(tokens)
              and tokens[position + 1].kind == "string"
              and tokens[position + 2].value == "]"):
            chain.append(tokens[position + 1].value)
            position += 3
        elif value == ")":
            closed = closing_grouping_parens(tokens, index, position)
            if closed == position:
                break
            position = closed
        else:
            break
    found = set()
    if token.value == "require" and is_builtin_global("require", scopes):
        allow_duplicate = False
    for root in roots:
        tail = root.split(".")[-1]
        effective = list(chain)
        if allow_duplicate and effective and effective[0] == tail:
            effective = effective[1:]
        for length in range(0, len(effective) + 1):
            candidate = root + ("." + ".".join(effective[:length]) if length else "")
            if candidate in scopes.public:
                found.add(candidate)
    return found


def local_declaration(tokens, index):
    """Return (name token indexes, RHS expression token groups) for local."""
    names = []
    position = index + 1
    while position < len(tokens) and tokens[position].kind == "name":
        names.append(position)
        position += 1
        if position < len(tokens) and tokens[position].value == "<":
            close = position
            while close < len(tokens) and tokens[close].value != ">":
                close += 1
            position = close + 1
        if position < len(tokens) and tokens[position].value == ",":
            position += 1
            continue
        break
    if position >= len(tokens) or tokens[position].value != "=":
        return names, []
    rhs = []
    depth = 0
    base_line = tokens[position].line
    cursor = position + 1
    while cursor < len(tokens):
        token = tokens[cursor]
        if token.value in ("(", "{", "["):
            depth += 1
        elif token.value in (")", "}", "]"):
            depth = max(0, depth - 1)
        if depth == 0 and cursor > position + 1:
            if token.line != base_line or token.value == ";":
                break
            if token.value in ("local", "function", "if", "for", "while", "return",
                               "do", "repeat", "until", "end", "elseif", "else"):
                break
        rhs.append(token)
        cursor += 1
    return names, split_top_level(rhs)


def function_parameters(tokens, index):
    """Return parameter token indexes for the function starting at index."""
    position = index + 1
    while position < len(tokens) and tokens[position].value != "(":
        if tokens[position].value in ("end", ";", "local"):
            return []
        if tokens[position].line != tokens[index].line and tokens[position].value not in (".", ":"):
            return []
        position += 1
    if position >= len(tokens):
        return []
    depth = 0
    params = []
    cursor = position
    while cursor < len(tokens):
        token = tokens[cursor]
        if token.value == "(":
            depth += 1
        elif token.value == ")":
            depth -= 1
            if depth == 0:
                break
        elif depth == 1 and token.kind == "name":
            after = tokens[cursor + 1].value if cursor + 1 < len(tokens) else ""
            before = tokens[cursor - 1].value if cursor else ""
            if before in ("(", ",") and after in (",", ")", "="):
                params.append(cursor)
        cursor += 1
    return params


def statement_end(tokens, start, base_line):
    """Return the first token index after a single-line statement expression."""
    depth = 0
    cursor = start
    while cursor < len(tokens):
        token = tokens[cursor]
        if token.value in ("(", "{", "["):
            depth += 1
        elif token.value in (")", "}", "]"):
            depth = max(0, depth - 1)
        if depth == 0 and cursor > start:
            if token.line != base_line or token.value == ";":
                break
            if token.value in ("local", "function", "if", "for", "while", "return",
                               "do", "repeat", "until", "end", "elseif", "else"):
                break
        cursor += 1
    return cursor


def file_module_roots(tokens):
    roots = set()
    for index, token in enumerate(tokens):
        if (token.kind == "name" and token.value == "require"
                and index + 3 < len(tokens) and tokens[index + 1].value == "("
                and tokens[index + 2].kind == "string" and tokens[index + 3].value == ")"):
            roots.update(MODULE_ROOTS.get(tokens[index + 2].value, []))
    return roots


class LocalScanSink:
    def __init__(self, references=None, event_arguments=None):
        self.references = references
        self.event_arguments = event_arguments

    def reference(self, index, found, tokens):
        if self.references is not None and found:
            self.references.setdefault(index, set()).update(found)

    def event(self, index, event_token, name, receiver=None):
        if self.event_arguments is not None:
            self.event_arguments.setdefault(id(event_token), set()).add((receiver, name))


class HelperEffectSink:
    def __init__(self):
        self.refs = set()
        self.events = set()

    def reference(self, index, found, tokens):
        self.refs.update(found)

    def event(self, index, event_token, name, receiver=None):
        self.events.add((receiver, name))


def helper_marker_for_call(segments, scopes):
    if len(segments) != 1:
        return None
    roots, _fallback = lookup_binding(segments[0], scopes)
    for root in roots:
        if root.startswith("~helper:"):
            return root
    return None


def group_is_parameter(argument, parameter):
    tokens = strip_parentheses(argument)
    return len(tokens) == 1 and tokens[0].kind == "name" and tokens[0].value == parameter


def argument_binding_roots(argument, scopes):
    tokens = strip_parentheses(argument)
    if not tokens:
        return set()
    roots, _fallback = evaluate_lua_expr(tokens, scopes)
    return roots


def helper_parameter_is_invoked(marker, parameter_index, scopes, depth=0):
    """Conservatively prove that a helper calls callback parameter N lexically."""
    if getattr(scopes, "helper_depth", 0) + depth >= 5:
        return False
    definition = getattr(scopes, "helper_defs", {}).get(marker)
    if not definition or parameter_index < 0 or parameter_index >= len(definition.params):
        return False
    parameter_marker = f"~callback_param:{marker}:{parameter_index}"
    temp = LuaScopes(scopes.public, scopes.helpers, scopes.file_roots,
                     dict(scopes.helper_defs))
    temp.helper_depth = getattr(scopes, "helper_depth", 0) + depth + 1
    temp.helper_analysis = True
    temp.stack = clone_binding_stack(definition.closure_stack)
    parameter_frame = {}
    for index, name in enumerate(definition.params):
        parameter_frame[name] = Binding(
            {parameter_marker} if index == parameter_index else set(), False)
    temp.stack.append(parameter_frame)
    invoked = [False]

    def observer(segments, args, tokens, opener, current_scopes):
        if invoked[0]:
            return

        def argument_invokes_parameter(argument):
            return parameter_marker in argument_binding_roots(argument, current_scopes)

        def helper_via_arguments(target, argument_list, offset):
            if not target or len(target) != 1:
                return False
            nested = helper_marker_for_call(target, current_scopes)
            if not nested:
                return False
            for position in range(offset, len(argument_list)):
                if argument_invokes_parameter(argument_list[position]):
                    if helper_parameter_is_invoked(nested, position - offset,
                                                   current_scopes, depth + 1):
                        return True
            return False

        def event_via_arguments(target, argument_list, offset):
            allowed, event_positions, receiver, method = classify_event_call(
                target or [], current_scopes)
            if receiver is None or method not in ("on", "react"):
                return False
            if not event_argument_allowed(argument_list, offset, event_positions, allowed):
                return False
            for event_position in event_positions:
                handler_offset = offset + event_position + 1
                if (handler_offset < len(argument_list)
                        and argument_invokes_parameter(argument_list[handler_offset])):
                    return True
            return False

        if segments in (["pcall"], ["xpcall"]) and is_builtin_global(segments[0], current_scopes):
            if args and argument_invokes_parameter(args[0]):
                invoked[0] = True
                return
            if args:
                target = chain_from_tokens(args[0])
                offset = 1 if segments == ["pcall"] else 2
                if helper_via_arguments(target, args, offset):
                    invoked[0] = True
                    return
                if event_via_arguments(target, args, offset):
                    invoked[0] = True
                    return
            return
        if len(segments) == 1:
            roots, _fallback = lookup_binding(segments[0], current_scopes)
            if parameter_marker in roots:
                invoked[0] = True
                return
        allowed, event_positions, receiver, method = classify_event_call(
            segments, current_scopes)
        if receiver is not None and method in ("on", "react"):
            if not event_argument_allowed(args, 0, event_positions, allowed):
                return
            for event_position in event_positions:
                handler_index = event_position + 1
                if (handler_index < len(args)
                        and argument_invokes_parameter(args[handler_index])):
                    invoked[0] = True
                    return
        if method in ("on", "react") and receiver is None:
            paths = receiver_paths(segments[:-1], current_scopes)
            if any(path in ("Mod.events",) for path in paths):
                for position, argument in enumerate(args):
                    if position >= 1 and argument_invokes_parameter(argument):
                        invoked[0] = True
                        return
    sink = LocalScanSink()
    walk_lua_tokens(definition.body, temp, sink, test_func_starts=frozenset(),
                    capture_returns=None, scan_nested_functions=True,
                    call_observer=observer)
    return invoked[0]


def function_is_live_callback(tokens, func_index, test_func_starts, scopes):
    if func_index in test_func_starts:
        return True
    previous = tokens[func_index - 1] if func_index else None
    if previous is None or previous.value not in ("(", ","):
        return False
    opener = None
    if previous.value == "(":
        opener = func_index - 1
    else:
        depth = 0
        cursor = func_index - 2
        while cursor >= 0:
            value = tokens[cursor].value
            if value in (")", "]", "}"):
                depth += 1
            elif value in ("(", "[", "{"):
                if depth > 0:
                    depth -= 1
                elif value == "(":
                    opener = cursor
                    break
                else:
                    return False
            elif depth == 0 and value in ("local", "function", "then", "do", "end",
                                           "return", "elseif", "else", "="):
                return False
            cursor -= 1
    if opener is None:
        return False
    segments = callee_chain(tokens, opener)
    if not segments:
        return False
    args = call_arguments(tokens, opener)
    positions = [offset for offset, group in enumerate(args)
                 if group and group[0] is tokens[func_index]]
    if segments == ["pcall"] and is_builtin_global("pcall", scopes):
        if 0 in positions:
            return True
        if args:
            target = chain_from_tokens(args[0])
            if target and len(target) == 1:
                roots, _fallback = lookup_binding(target[0], scopes)
                markers = [root for root in roots if root.startswith("~helper:")]
                if markers:
                    for position in positions:
                        if position >= 1 and helper_parameter_is_invoked(
                                markers[0], position - 1, scopes):
                            return True
            else:
                allowed, event_positions, receiver, method = classify_event_call(target or [], scopes)
                if receiver is not None and method in ("on", "react"):
                    if not event_argument_allowed(args, 1, event_positions, allowed):
                        return False
                    for event_position in event_positions:
                        nested_handler = event_position + 1
                        for position in positions:
                            if position >= 1 and position - 1 == nested_handler:
                                return True
        return False
    if segments == ["xpcall"] and is_builtin_global("xpcall", scopes):
        if 0 in positions:
            return True
        if 1 in positions:
            return False
        if args:
            target = chain_from_tokens(args[0])
            if target and len(target) == 1:
                roots, _fallback = lookup_binding(target[0], scopes)
                markers = [root for root in roots if root.startswith("~helper:")]
                if markers:
                    for position in positions:
                        if position >= 2 and helper_parameter_is_invoked(
                                markers[0], position - 2, scopes):
                            return True
            else:
                allowed, event_positions, receiver, method = classify_event_call(target or [], scopes)
                if receiver is not None and method in ("on", "react"):
                    if not event_argument_allowed(args, 2, event_positions, allowed):
                        return False
                    for event_position in event_positions:
                        nested_handler = event_position + 1
                        for position in positions:
                            if position >= 2 and position - 2 == nested_handler:
                                return True
        return False
    if len(segments) == 1:
        roots, _fallback = lookup_binding(segments[0], scopes)
        markers = [root for root in roots if root.startswith("~helper:")]
        if markers:
            for position in positions:
                if helper_parameter_is_invoked(markers[0], position, scopes):
                    return True
    allowed, event_positions, receiver, method = classify_event_call(segments, scopes)
    if receiver is not None and method in ("on", "react"):
        if not event_argument_allowed(args, 0, event_positions, allowed):
            return False
        for event_position in event_positions:
            handler_index = event_position + 1
            if handler_index < len(args):
                argument = args[handler_index]
                if argument and argument[0] is tokens[func_index]:
                    return True
    return False


def scan_lua_scopes(tokens, public, event_arguments=None):
    """Walk lightweight Lua scopes and collect references/event arguments."""
    helpers = local_helper_functions(tokens)
    scopes = LuaScopes(public, helpers, file_module_roots(tokens))
    references = {}
    sink = LocalScanSink(references, event_arguments)
    test_func_starts = {block.func_start for block in lua_test_blocks(tokens)}
    walk_lua_tokens(tokens, scopes, sink, test_func_starts=test_func_starts,
                    capture_returns=None, scan_nested_functions=True)
    return references


def parse_assignment_target(tokens, start):
    if start >= len(tokens):
        return None
    token = tokens[start]
    if token.value == "(":
        depth = 0
        position = start
        while position < len(tokens):
            if tokens[position].value == "(":
                depth += 1
            elif tokens[position].value == ")":
                depth -= 1
                if depth == 0:
                    inner = parse_assignment_target(tokens, start + 1)
                    if inner == position and position > start + 1:
                        return parse_target_suffix(tokens, position + 1)
                    return None
            position += 1
        return None
    if token.kind != "name" or token.value in LUA_KEYWORDS:
        return None
    return parse_target_suffix(tokens, start + 1)


def span_direct_name(tokens, start, end):
    while end - start >= 2 and tokens[start].value == "(" and tokens[end - 1].value == ")":
        start += 1
        end -= 1
    if end == start + 1 and tokens[start].kind == "name":
        return tokens[start].value
    return None


def span_dotted_chain(tokens, start, end):
    while end - start >= 2 and tokens[start].value == "(" and tokens[end - 1].value == ")":
        start += 1
        end -= 1
    span = tokens[start:end]
    if (len(span) >= 3 and len(span) % 2 == 1
            and all(token.kind == "name" if index % 2 == 0 else token.value == "."
                    for index, token in enumerate(span))):
        return span
    return None


def parse_assignment_targets(tokens, start):
    """Parse `target1, target2 =` assignment LHS without evaluating RHS."""
    spans = []
    cursor = start
    while True:
        target_end = parse_assignment_target(tokens, cursor)
        if target_end is None:
            return None
        spans.append((cursor, target_end))
        if target_end >= len(tokens):
            return None
        value = tokens[target_end].value
        if value == ",":
            cursor = target_end + 1
            if cursor >= len(tokens):
                return None
            continue
        if value == "=":
            return spans, target_end + 1
        return None


def assignment_rhs_groups(tokens, rhs_start):
    if rhs_start >= len(tokens):
        return [[]]
    base_line = tokens[rhs_start - 1].line
    end = statement_end(tokens, rhs_start, base_line)
    return split_top_level(tokens[rhs_start:end])


def evaluate_assignment_bindings(groups, scopes):
    if len(groups) == 1:
        return evaluate_lua_multi_expr(groups[0], scopes)
    bindings = []
    for offset, expression in enumerate(groups):
        values = evaluate_lua_multi_expr(expression, scopes)
        if offset == len(groups) - 1:
            bindings.extend(values)
        else:
            bindings.append(values[0] if values else (set(), False))
    return bindings


BUNDLE_FOR_MOD_MODULES = {
    "api.world", "api.media", "api.game_drinks_ext", "api.game_rules_ext",
    "api.game_souls", "api.game_levels_ext", "api.game_cards_ext", "api.ui_focus",
}


def expression_returns_bundle(tokens, scopes, depth=0):
    """True for module-scoped ``moduleAlias.forMod(...)`` results exposing bundle fields."""
    if depth > 4:
        return False
    tokens = strip_parentheses(tokens)
    if not tokens:
        return False
    if (len(tokens) >= 4 and tokens[0].kind == "name"
            and tokens[0].value not in LUA_KEYWORDS
            and tokens[1].value == "." and tokens[2].value == "forMod"
            and tokens[3].value == "("):
        roots, _fallback = lookup_binding(tokens[0].value, scopes)
        modules = [root[len("~module:"):] for root in roots if root.startswith("~module:")]
        if any(module in BUNDLE_FOR_MOD_MODULES for module in modules):
            return True
    markers = []
    if (tokens[0].kind == "name" and len(tokens) >= 2
            and tokens[1].value == "("):
        roots, _fallback = lookup_binding(tokens[0].value, scopes)
        markers = [root for root in roots if root.startswith("~helper:")]
    elif len(tokens) == 1 and tokens[0].kind == "name":
        cell = lookup_cell(tokens[0].value, scopes)
        if cell is not None and cell.bundle:
            return True
    if markers and helper_returns_bundle(markers[0], scopes, depth + 1):
        return True
    return False


def helper_returns_bundle(marker, scopes, depth=0):
    if depth > 4:
        return False
    definition = getattr(scopes, "helper_defs", {}).get(marker)
    if not definition:
        return False
    temp = LuaScopes(scopes.public, scopes.helpers, scopes.file_roots,
                     scopes.helper_defs)
    temp.stack = [dict(scope) for scope in definition.closure_stack]
    body = definition.body
    for index, token in enumerate(body):
        if token.kind == "name" and token.value == "return":
            end = statement_end(body, index + 1, token.line)
            expression = body[index + 1:end]
            if expression and expression_returns_bundle(expression, temp, depth + 1):
                return True
    return False


def walk_lua_tokens(tokens, scopes, sink, test_func_starts=frozenset(),
                    capture_returns=None, scan_nested_functions=True,
                    call_observer=None):
    positions = {id(token): index for index, token in enumerate(tokens)}
    skip_assignment = set()
    brace_depth = []
    depth = 0
    for token in tokens:
        if token.value == "}":
            depth = max(0, depth - 1)
        brace_depth.append(depth)
        if token.value == "{":
            depth += 1
    index = 0
    while index < len(tokens):
        token = tokens[index]
        value = token.value
        if token.kind == "punct" and value == "(":
            segments = callee_chain(tokens, index)
            if segments:
                args = call_arguments(tokens, index)
                if call_observer is not None:
                    call_observer(segments, args, tokens, index, scopes)
                if sink is not None:
                    for event_token, event_name, receiver in event_call_matches(segments, args, scopes):
                        sink.event(index, event_token, event_name, receiver)
                    marker = helper_marker_for_call(segments, scopes)
                    if marker:
                        result = run_helper(marker, args, scopes, collect_effects=True,
                                            call_observer=call_observer)
                        for path in result.refs:
                            sink.reference(index, {path}, tokens)
                        for receiver, event_name in result.events:
                            sink.event(index, tokens[index], event_name, receiver)
        if token.kind == "name" and value == "local":
            if index + 1 < len(tokens) and tokens[index + 1].value == "function":
                if index + 2 < len(tokens) and tokens[index + 2].kind == "name":
                    name = tokens[index + 2].value
                    func_index = index + 1
                    marker = register_helper_definition(tokens, func_index, name, scopes, True)
                    self_cell = scopes.helper_defs[marker].self_cell or Binding({marker}, False)
                    scopes.stack[-1][name] = self_cell
                    end = find_block_end(tokens, func_index)
                    index = len(tokens) if end is None else end + 1
                    continue
            else:
                name_indexes, rhs = local_declaration(tokens, index)
                skip_assignment.update(name_indexes)
                for name_index in name_indexes:
                    scopes.stack[-1][tokens[name_index].value] = Binding(set(), False)
                function_token = None
                if (len(name_indexes) == 1 and len(rhs) == 1 and rhs[0]
                        and rhs[0][0].value == "function"):
                    function_token = rhs[0][0]
                if function_token is not None:
                    func_index = positions.get(id(function_token))
                    if func_index is not None:
                        name = tokens[name_indexes[0]].value
                        marker = register_helper_definition(tokens, func_index, name, scopes, False)
                        scopes.stack[-1][name] = Binding({marker}, False)
                        end = find_block_end(tokens, func_index)
                        index = len(tokens) if end is None else end + 1
                        continue
                if len(rhs) == 1:
                    expr = rhs[0]
                    bindings = evaluate_lua_multi_expr(expr, scopes)
                    bundle = expression_returns_bundle(expr, scopes)
                    for offset, name_index in enumerate(name_indexes):
                        binding = bindings[offset] if offset < len(bindings) else (set(), False)
                        cell = make_binding(binding)
                        cell.bundle = bundle
                        scopes.stack[-1][tokens[name_index].value] = cell
                elif rhs:
                    bindings = evaluate_assignment_bindings(rhs, scopes)
                    flags = [expression_returns_bundle(expr, scopes) for expr in rhs]
                    for offset, name_index in enumerate(name_indexes):
                        binding = bindings[offset] if offset < len(bindings) else (set(), False)
                        cell = make_binding(binding)
                        if offset < len(flags):
                            cell.bundle = flags[offset]
                        elif flags:
                            cell.bundle = flags[-1]
                        scopes.stack[-1][tokens[name_index].value] = cell
        elif token.kind == "name" and value == "function":
            named_definition = index + 1 < len(tokens) and tokens[index + 1].value != "("
            if named_definition:
                target_cursor = index + 1
                while target_cursor < len(tokens) and tokens[target_cursor].value != "(":
                    skip_assignment.add(target_cursor)
                    target_cursor += 1
                live = False
            else:
                live = function_is_live_callback(tokens, index, test_func_starts, scopes)
            if scan_nested_functions and live:
                callback_mod = lookup_binding("Mod", scopes) if index in test_func_starts else None
                isolated = index in test_func_starts or is_helper_function_token(tokens, index)
                scopes.push({"type": "function", "isolated": isolated})
                if callback_mod is not None:
                    scopes.stack[-1]["Mod"] = make_binding(callback_mod)
                for param_index in function_parameters(tokens, index):
                    name = tokens[param_index].value
                    scopes.stack[-1][name] = Binding(set(), False)
                    skip_assignment.add(param_index)
            else:
                end = find_block_end(tokens, index)
                index = len(tokens) if end is None else end + 1
                continue
        elif token.kind == "name" and value == "if":
            scopes.push("if")
        elif token.kind == "name" and value in ("for", "while"):
            scopes.push({"type": value, "awaiting_do": True})
            if value == "for":
                cursor = index + 1
                while cursor < len(tokens) and tokens[cursor].kind == "name":
                    scopes.stack[-1][tokens[cursor].value] = Binding(set(), False)
                    skip_assignment.add(cursor)
                    cursor += 1
                    if cursor < len(tokens) and tokens[cursor].value == ",":
                        cursor += 1
                        continue
                    break
        elif token.kind == "name" and value == "do":
            if (scopes.frames and isinstance(scopes.frames[-1], dict)
                    and scopes.frames[-1].get("awaiting_do")):
                scopes.frames[-1]["awaiting_do"] = False
            else:
                scopes.push("do")
        elif token.kind == "name" and value == "repeat":
            scopes.push("repeat")
        elif token.kind == "name" and value in ("elseif", "else"):
            if scopes.frames and scopes.frames[-1] == "if":
                scopes.stack[-1] = {}
        elif token.kind == "name" and value == "end":
            scopes.pop()
        elif token.kind == "name" and value == "until":
            if scopes.frames and scopes.frames[-1] == "repeat":
                scopes.pop()
        elif (index not in skip_assignment and brace_depth[index] == 0
              and ((token.kind == "name" and value not in LUA_KEYWORDS)
                   or (token.kind == "punct" and value == "("))):
            previous = tokens[index - 1].value if index else ""
            if previous not in (".", ":", "=", "local", "function", "for", "in", "return",
                                "{", ",", "(", "["):
                chain = []
                cursor = index
                while True:
                    parsed = parse_assignment_targets(tokens, cursor)
                    if parsed is None:
                        break
                    spans, rhs_start = parsed
                    chain.append(spans)
                    if rhs_start <= cursor:
                        break
                    cursor = rhs_start
                if chain:
                    final_rhs_start = cursor
                    for group_spans in chain:
                        for span_start, span_end in group_spans:
                            for position in range(span_start, span_end):
                                skip_assignment.add(position)
                    groups = assignment_rhs_groups(tokens, final_rhs_start)
                    bindings = evaluate_assignment_bindings(groups, scopes)
                    flags = [expression_returns_bundle(expr, scopes) for expr in groups]
                    for group_spans in chain:
                        for offset, (span_start, span_end) in enumerate(group_spans):
                            binding = (bindings[offset] if offset < len(bindings)
                                       else (bindings[0] if bindings else (set(), False)))
                            bundle = (flags[offset] if offset < len(flags)
                                      else (flags[-1] if flags else False))
                            direct_name = span_direct_name(tokens, span_start, span_end)
                            if direct_name is not None:
                                assign_binding(direct_name, binding, scopes, bundle)
                            else:
                                span_tokens = span_dotted_chain(tokens, span_start, span_end)
                                if span_tokens is not None:
                                    base = lookup_cell(span_tokens[0].value, scopes)
                                    if base is None:
                                        base = Binding(set(), False)
                                        scopes.stack[-1][span_tokens[0].value] = base
                                    for field_token in span_tokens[2::2]:
                                        if field_token.value not in base.fields:
                                            base.fields[field_token.value] = Binding(set(), False)
                                        base = base.fields[field_token.value]
                                    base.roots = set(binding[0])
                                    base.fallback = binding[1]
                                    base.bundle = bundle
                    index = final_rhs_start
                    continue
        if capture_returns is not None and token.kind == "name" and value == "return":
            expressions = []
            depth = 0
            base_line = token.line
            cursor = index + 1
            while cursor < len(tokens):
                current = tokens[cursor]
                if current.value in ("(", "{", "["):
                    depth += 1
                elif current.value in (")", "}", "]"):
                    depth = max(0, depth - 1)
                if depth == 0 and cursor > index + 1:
                    if current.line != base_line or current.value == ";":
                        break
                    if current.value in ("end", "local", "function", "if", "for", "while",
                                         "return", "repeat", "until", "elseif", "else"):
                        break
                expressions.append(current)
                cursor += 1
            groups = split_top_level(expressions) if expressions else [[]]
            for offset, group in enumerate(groups):
                if not group:
                    capture_returns.append((set(), False))
                    continue
                row = evaluate_lua_multi_expr(group, scopes)
                if offset == len(groups) - 1:
                    capture_returns.extend(row)
                else:
                    capture_returns.append(row[0] if row else (set(), False))
            break
        if sink is not None and token.kind == "name" and index not in skip_assignment:
            if index == 0 or tokens[index - 1].value not in (".", ":"):
                if value == "Mod" or index + 1 >= len(tokens) or tokens[index + 1].value != "=":
                    found = collect_lua_references(tokens, scopes, index)
                    if found:
                        sink.reference(index, found, tokens)
        index += 1


def collect_test_coverage(root: Path, public):
    """Map public paths to static references in test callbacks.

    This is lexical/static test-body evidence, not proof that a callback executed
    or that the game ran.  Comments, string data, titles, unrelated/shadowed
    aliases and statements outside the callback are not references.
    """
    prefixes = public_prefixes(public)
    covered = defaultdict(set)
    for path in sorted((root / "tests").glob("test_*.lua")):
        source = read_text(path)
        tokens = lua_tokens(source)
        references = scan_lua_scopes(tokens, public)
        for block in lua_test_blocks(tokens):
            found = set()
            for index in range(block.func_start, block.end + 1):
                found.update(references.get(index, ()))
            for item in add_ancestors(found, public):
                covered[item].add(f"{path.name}: {block.name}")
    return covered


def callee_chain(tokens, opener):
    """Return name segments of the callee chain ending at opener-1, if any."""
    position = opener - 1
    start = opener
    while position >= 0:
        token = tokens[position]
        if token.line != tokens[opener].line:
            break
        if token.kind == "name":
            if token.value in LUA_KEYWORDS:
                break
            start = position
            position -= 1
        elif token.value in (".", ":"):
            start = position
            position -= 1
        else:
            break
    chain_tokens = tokens[start:opener]
    while chain_tokens and chain_tokens[0].value in (".", ":"):
        chain_tokens = chain_tokens[1:]
    if not chain_tokens:
        return []
    segments = []
    expect_name = True
    for token in chain_tokens:
        if expect_name:
            if token.kind != "name" or token.value in LUA_KEYWORDS:
                return []
            segments.append(token.value)
            expect_name = False
        else:
            if token.value not in (".", ":"):
                return []
            expect_name = True
    if expect_name:
        return []
    return segments


def chain_from_tokens(tokens):
    """Parse a simple dotted/colon callee chain expression, e.g. Mod.net.send."""
    tokens = strip_parentheses(tokens)
    if not tokens:
        return None
    segments = []
    expect_name = True
    for token in tokens:
        if expect_name:
            if token.kind != "name" or token.value in LUA_KEYWORDS:
                return None
            segments.append(token.value)
            expect_name = False
        else:
            if token.value not in (".", ":"):
                return None
            expect_name = True
    if expect_name or not segments:
        return None
    return segments


def call_arguments(tokens, opener):
    """Split one call's top-level argument token lists."""
    args = []
    current = []
    depth = 0
    cursor = opener
    while cursor < len(tokens):
        token = tokens[cursor]
        value = token.value
        if value in ("(", "{", "["):
            depth += 1
            if depth > 1:
                current.append(token)
        elif value in (")", "}", "]"):
            depth -= 1
            if depth == 0:
                break
            current.append(token)
        elif value == "," and depth == 1:
            args.append(current)
            current = []
        else:
            current.append(token)
        cursor += 1
    if current or args:
        args.append(current)
    return args


def receiver_paths(segments, scopes):
    """Resolve a receiver chain to candidate public API path strings."""
    if not segments:
        return set()
    first = segments[0]
    tail = segments[1:]
    roots, fallback = lookup_binding(first, scopes)
    field_cell = lookup_cell(first, scopes)
    while (field_cell is not None and tail and tail[0] in field_cell.fields):
        field_cell = field_cell.fields[tail[0]]
        roots = set(field_cell.roots)
        fallback = field_cell.fallback
        tail = tail[1:]
    if first == "Mod" and not roots and not fallback:
        # A shadowing local Mod is an empty binding, not the public facade.
        return set()
    if fallback and not roots and first == "Mod":
        roots.add("Mod")
    allow_duplicate = field_cell is not None and field_cell.bundle
    paths = set()
    for root in roots:
        candidates = [list(tail)]
        if allow_duplicate and tail and tail[0] == root.split(".")[-1]:
            candidates.append(list(tail[1:]))
        for effective in candidates:
            paths.add(root + ("." + ".".join(effective) if effective else ""))
    if first == "Mod" and "Mod" in roots:
        paths.add(".".join(segments))
    return paths


def classify_event_call(segments, scopes):
    """Return (allowed events or None, event positions, receiver, method)."""
    if len(segments) < 2:
        return None, (), None, None
    method = segments[-1]
    receiver = segments[:-1]
    if segments == ["pcall"]:
        return None, (), None, None
    paths = receiver_paths(receiver, scopes)
    if not paths:
        return None, (), None, None
    if "~module:api.lifecycle" in paths:
        if method in ("on", "trigger"):
            return LIFECYCLE_EVENTS, (0,), "api.lifecycle", method
        return None, (), None, None
    if any(path.startswith("~module:") or path == "~generic_bus" for path in paths):
        return None, (), None, None
    if "Mod.game.souls" in paths:
        if method == "on":
            return SOUL_EVENTS, (0,), "Mod.game.souls", method
        return None, (), None, None
    if "Mod.game.famRules" in paths:
        if method == "on":
            return FAMRULE_EVENTS, (0,), "Mod.game.famRules", method
        return None, (), None, None
    if "Mod.dialogue" in paths:
        if method in ("react", "emit"):
            return DIALOGUE_REACTION_EVENTS, (0,), "Mod.dialogue", method
        return None, (), None, None
    if "Mod.world" in paths:
        if method == "on":
            return WORLD_EVENTS, (0,), "Mod.world", method
        return None, (), None, None
    if "Mod.effects" in paths:
        if method == "on":
            return EFFECT_EVENTS, (0,), "Mod.effects", method
        return None, (), None, None
    if "Mod.endings" in paths:
        if method == "on":
            return ENDING_EVENTS, (0,), "Mod.endings", method
        return None, (), None, None
    if "Mod.net" in paths:
        if method == "on":
            return NET_EVENTS, (0,), "Mod.net", method
        return None, (), None, None
    if "Mod.game" in paths:
        if method == "on":
            return GAME_EVENTS, (0,), "Mod.game", method
        return None, (), None, None
    return None, (), None, None


def argument_may_be_callable(argument):
    """Conservative check for an obviously non-callable handler argument."""
    tokens = strip_parentheses(argument)
    if not tokens:
        return False
    first = tokens[0]
    if len(tokens) == 1 and first.kind in ("string", "other"):
        return False
    if first.kind == "name" and first.value in ("nil", "true", "false"):
        if len(tokens) == 1:
            return False
    if first.value == "{":
        return False
    return True


def event_argument_allowed(argument_list, base, event_positions, allowed):
    """Require an allowed string event literal at the event argument position."""
    for event_position in event_positions:
        index = base + event_position
        if index >= len(argument_list):
            continue
        argument = argument_list[index]
        if len(argument) != 1 or argument[0].kind != "string":
            continue
        if allowed is None or argument[0].value in allowed:
            return True
    return False


def event_call_matches(segments, args, scopes, depth=0):
    """Return (token, event, receiver) pairs for real string event arguments."""
    matches = []
    if not segments or depth > 3:
        return matches
    if segments == ["pcall"] and is_builtin_global("pcall", scopes):
        if args:
            target = chain_from_tokens(args[0])
            if target:
                matches.extend(event_call_matches(target, args[1:], scopes, depth + 1))
        return matches
    if segments == ["xpcall"] and is_builtin_global("xpcall", scopes):
        if args:
            target = chain_from_tokens(args[0])
            if target:
                matches.extend(event_call_matches(target, args[2:], scopes, depth + 1))
        return matches
    allowed, positions, receiver, method = classify_event_call(segments, scopes)
    if receiver is None:
        return matches
    needs_handler = method in ("on", "react")
    for position in positions:
        if position >= len(args):
            continue
        argument = args[position]
        if len(argument) != 1:
            continue
        token = argument[0]
        if token.kind != "string":
            continue
        if allowed is not None and token.value not in allowed:
            continue
        if needs_handler:
            handler_index = position + 1
            if handler_index >= len(args):
                continue
            if not argument_may_be_callable(args[handler_index]):
                continue
        matches.append((token, token.value, receiver))
    return matches


def collect_event_receiver_test_blocks(root: Path):
    """Map (declaring receiver, event literal) to test callbacks using it."""
    covered = defaultdict(set)
    for path in sorted((root / "tests").glob("test_*.lua")):
        source = read_text(path)
        tokens = lua_tokens(source)
        event_arguments = {}
        scan_lua_scopes(tokens, set(), event_arguments)
        if not event_arguments:
            continue
        positions = {id(token): index for index, token in enumerate(tokens)}
        hits = defaultdict(set)
        for token_id, values in event_arguments.items():
            position = positions.get(token_id)
            if position is not None:
                hits[position].update(values)
        for block in lua_test_blocks(tokens):
            names = set()
            for index in range(block.func_start, block.end + 1):
                names.update(hits.get(index, ()))
            for pair in names:
                covered[pair].add(f"{path.name}: {block.name}")
    return {pair: sorted(names) for pair, names in covered.items()}


def collect_event_test_blocks(root: Path):
    """Legacy distinct-name event summary aggregated across all receivers."""
    covered = defaultdict(set)
    for (receiver, event), names in collect_event_receiver_test_blocks(root).items():
        covered[event].update(names)
    return {event: sorted(names) for event, names in covered.items()}


def event_test_blocks(root: Path, event: str):
    """Return legacy distinct-name test callbacks for an event literal."""
    return collect_event_test_blocks(root).get(event, [])


def event_receiver_test_blocks(root: Path, receiver: str, event: str):
    """Return test callbacks using an event literal with its declaring receiver."""
    return collect_event_receiver_test_blocks(root).get((receiver, event), [])


def stub_types_for(path: str, stubs, public):
    """Return the raw LuaLS type strings attached to a public path."""
    if path in stubs["globals"]:
        return []
    parts = path.split(".")[1:]
    candidates = {"Pndm.Mod"}
    for index, name in enumerate(parts):
        expanded, pending = set(), list(candidates)
        while pending:
            item = pending.pop()
            if item not in expanded:
                expanded.add(item)
                pending.extend(stubs["parents"].get(item, ()))
        types = [t for owner in expanded for t in stubs["classes"].get(owner, {}).get(name, [])]
        if not types:
            return []
        if index == len(parts) - 1:
            return types
        next_candidates = set()
        for kind in types:
            token = kind.split(None, 1)[0]
            next_candidates.update(re.findall(r"Pndm\.[A-Za-z_][\w.]*", token))
        candidates = next_candidates
    return []


def handle_returners(root: Path, public, stubs, handles):
    """Map each handle type to public API callables documented as returning it."""
    names = set(handles) | {name.split(".")[-1] for name in handles}
    mapping = defaultdict(set)
    for handle in handles:
        mapping[handle].update(HANDLE_RETURNERS.get(handle, ()))
    for path in public:
        types = stub_types_for(path, stubs, public)
        for kind in types:
            for handle in names:
                short = handle.split(".")[-1]
                key = handle if handle.startswith("Pndm.") else "Pndm." + handle
                if re.search(r"Pndm\." + re.escape(short) + r"(?!\w)", kind):
                    mapping[key].add(path)
    return mapping


def audit_coverage(root: Path, lua: str, inventory=None):
    if inventory is None:
        inventory = surface.audit(root, lua)
    stubs = surface.parse_stubs(sorted((root / "api/types").glob("*.lua")))
    public_callables = set(inventory["runtime_callable"])
    public_tables = set(inventory["runtime_tables"])
    public_values = set(inventory["runtime_values"])
    public = public_callables | public_tables | public_values
    events = list(inventory["events"])
    handles = inventory["handles"]

    docs_text = "\n".join(read_text(p) for p in docs_files(root) if p.is_file())
    doc_references = add_ancestors(set(surface.explicit_paths(docs_text)), public)
    snippet_refs, snippet_text = collect_snippet_refs(root, public)
    example_text, docs_snippet_text_value = collect_event_snippets(root)
    tests_text = "\n".join(read_text(p) for p in sorted((root / "tests").glob("test_*.lua")))
    test_covered = collect_test_coverage(root, public)
    event_tests = collect_event_test_blocks(root)
    receiver_tests = collect_event_receiver_test_blocks(root)
    event_obligations = surface.event_receiver_obligations(stubs)
    handle_map = handle_returners(root, public_callables, stubs, handles)

    items = {}

    def add_item(item_id, kind, luals, reference, example, docs_snippet, unit_test, evidence):
        items[item_id] = {
            "kind": kind,
            "luals": bool(luals),
            "reference": bool(reference),
            "example": bool(example),
            "docs_snippet": bool(docs_snippet),
            "snippet": bool(example or docs_snippet),
            "unit_test": bool(unit_test),
            "evidence": evidence,
        }

    for kind, paths in (
        ("callable", public_callables),
        ("table", public_tables),
        ("field", public_values),
    ):
        for path in sorted(paths):
            luals = stub_has_any(path, stubs)
            reference = path in doc_references
            example = bool(snippet_refs["example"].get(path))
            docs_snippet = bool(snippet_refs["docs_snippet"].get(path))
            tests = sorted(test_covered.get(path, ()))
            evidence = {
                "reference": path if reference else None,
                "examples": sorted(snippet_refs["example"].get(path, ()))[:8],
                "docs_snippets": sorted(snippet_refs["docs_snippet"].get(path, ()))[:8],
                "tests": tests[:8],
            }
            add_item(path, kind, luals, reference, example, docs_snippet, bool(tests), evidence)

    for event in sorted(events):
        doc_pattern = re.compile(r"(?<![\w])" + re.escape(event) + r"(?![\w])")
        reference = bool(doc_pattern.search(docs_text)) or ('"' + event + '"') in docs_text or ("'" + event + "'") in docs_text
        example = event_in_text(event, example_text)
        docs_snippet = event_in_text(event, docs_snippet_text_value)
        tests = event_tests.get(event, [])
        reference_evidence = event if reference else None
        add_item(
            "event:" + event,
            "event",
            event in stubs["events"],
            reference,
            example,
            docs_snippet,
            bool(tests),
            {
                "reference": reference_evidence,
                "examples": ["examples"] if example else [],
                "docs_snippets": ["docs"] if docs_snippet else [],
                "tests": tests[:8],
            },
        )

    for handle in sorted(handles):
        short = handle.split(".")[-1]
        fields = handles[handle]
        reference = bool(re.search(r"(?<![\w])" + re.escape(short) + r"(?![\w])", docs_text))
        example = bool(re.search(r"(?<![\w])" + re.escape(short) + r"(?![\w])", example_text))
        docs_snippet = bool(re.search(r"(?<![\w])" + re.escape(short) + r"(?![\w])", docs_snippet_text_value))
        tests = set()
        for api_path in handle_map.get(handle, set()):
            tests.update(test_covered.get(api_path, ()))
        add_item(
            handle,
            "handle",
            handle in stubs["classes"],
            reference,
            example,
            docs_snippet,
            bool(tests),
            {
                "fields": fields,
                "returning_apis": sorted(handle_map.get(handle, set())),
                "tests": sorted(tests)[:8],
            },
        )

    kinds = defaultdict(lambda: {"items": 0, "luals": 0, "reference": 0, "snippet": 0, "unit_test": 0, "complete": 0})
    missing = {key: [] for key in ("luals", "reference", "snippet", "unit_test")}
    for item_id, item in sorted(items.items()):
        row = kinds[item["kind"]]
        row["items"] += 1
        complete = True
        for key in ("luals", "reference", "snippet", "unit_test"):
            if item[key]:
                row[key] += 1
            else:
                missing[key].append(item_id)
                complete = False
        if complete:
            row["complete"] += 1
    total = len(items)
    obligation_rows = {}
    obligation_missing = []
    for receiver, event_names in sorted(event_obligations.items()):
        for event in event_names:
            pair = receiver + ":" + event
            tests = receiver_tests.get((receiver, event), [])
            obligation_rows[pair] = {
                "receiver": receiver,
                "event": event,
                "unit_test": bool(tests),
                "tests": tests[:8],
            }
            if not tests:
                obligation_missing.append(pair)
    summary = {
        "items": total,
        "complete": sum(1 for item in items.values() if all(item[key] for key in ("luals", "reference", "snippet", "unit_test"))),
        "missing": {key: len(value) for key, value in missing.items()},
        "by_kind": dict(kinds),
        "event_obligations": {
            "items": len(obligation_rows),
            "fully_covered": len(obligation_rows) - len(obligation_missing),
            "missing": len(obligation_missing),
        },
    }
    return {
        "root": str(root),
        "summary": summary,
        "missing": missing,
        "event_obligations": {
            "summary": summary["event_obligations"],
            "missing": obligation_missing,
            "items": obligation_rows,
        },
        "items": items,
    }


def print_summary(report):
    summary = report["summary"]
    print(f"Public API items: {summary['items']} (fully covered: {summary['complete']})")
    print(
        "Covered: "
        f"LuaLS {summary['items'] - summary['missing']['luals']}/{summary['items']}, "
        f"reference {summary['items'] - summary['missing']['reference']}/{summary['items']}, "
        f"snippet {summary['items'] - summary['missing']['snippet']}/{summary['items']}, "
        f"unit-test {summary['items'] - summary['missing']['unit_test']}/{summary['items']}"
    )
    print(
        "Missing: "
        f"LuaLS {summary['missing']['luals']}, reference {summary['missing']['reference']}, "
        f"snippet {summary['missing']['snippet']}, unit-test {summary['missing']['unit_test']}"
    )
    obligations = summary["event_obligations"]
    print(
        "Event receiver obligations: "
        f"{obligations['fully_covered']}/{obligations['items']} covered "
        f"(legacy distinct names: {summary['by_kind'].get('event', {}).get('items', 0)})"
    )
    if report["event_obligations"]["missing"]:
        print("Missing event receiver obligations:")
        for pair in report["event_obligations"]["missing"][:80]:
            print("  " + pair)
    for kind, row in sorted(summary["by_kind"].items()):
        print(
            f"  {kind:8s} {row['items']:3d} items: "
            f"LuaLS {row['luals']}, reference {row['reference']}, "
            f"snippet {row['snippet']}, unit-test {row['unit_test']}"
        )
    for key in ("luals", "reference", "snippet", "unit_test"):
        values = report["missing"][key]
        if values:
            print(f"\nMissing {key} ({len(values)}):")
            for item in values[:60]:
                print("  " + item)
            if len(values) > 60:
                print(f"  ... {len(values) - 60} more (use --json for the full list)")


def copy_for_self_test(root: Path, target: Path):
    for name in ("loader", "api", "docs", "examples", "tests"):
        source = root / name
        if source.exists():
            shutil.copytree(source, target / name)
    changelog = root / "CHANGELOG.md"
    if changelog.is_file():
        shutil.copyfile(changelog, target / "CHANGELOG.md")


def self_test(root: Path, lua: str):
    with tempfile.TemporaryDirectory(prefix="pndm-api-coverage-") as temp:
        copy = Path(temp)
        copy_for_self_test(root, copy)
        baseline = audit_coverage(copy, lua)
        # Remove one example file: at least one item must lose example evidence.
        example = copy / "examples/PirateSpeak/main.lua"
        if not example.is_file():
            raise RuntimeError("negative control: examples/PirateSpeak/main.lua is missing")
        removed_example = str(example.relative_to(copy))
        example_paths = [
            item for item, data in baseline["items"].items()
            if removed_example in data["evidence"].get("examples", [])
        ]
        if not example_paths:
            raise RuntimeError("negative control: no API is evidenced by " + removed_example)
        example.unlink()
        after_example = audit_coverage(copy, lua)
        lost_example = [
            item for item in example_paths
            if not after_example["items"][item]["example"]
        ]
        if not lost_example:
            raise RuntimeError("negative control: removing an example was not reported")
        # Remove one test file: unit-test coverage must drop and be reported.
        test_file = copy / "tests/test_bridge.lua"
        if not test_file.is_file():
            raise RuntimeError("negative control: tests/test_bridge.lua is missing")
        before_tests = {item: data["unit_test"] for item, data in after_example["items"].items()}
        test_file.unlink()
        after_test = audit_coverage(copy, lua)
        lost_tests = [
            item for item, was_covered in before_tests.items()
            if was_covered and not after_test["items"][item]["unit_test"]
        ]
        if not lost_tests:
            raise RuntimeError("negative control: removing a test file was not reported")
        # Remove one test block (not the whole file) and prove its API loses coverage.
        dialogue_test = copy / "tests/test_dialogue.lua"
        dialogue_source = read_text(dialogue_test)
        start = dialogue_source.find('test("dialogue: react maps win/lose/draw')
        end = dialogue_source.find('test("dialogue: react on trick', start)
        if start < 0 or end < 0:
            raise RuntimeError("negative control: dialogue reaction test block is missing")
        dialogue_test.write_text(dialogue_source[:start] + dialogue_source[end:], encoding="utf-8")
        after_block = audit_coverage(copy, lua)
        if after_block["items"]["event:draw"]["unit_test"]:
            raise RuntimeError("negative control: removing one test block was not reported")
        # False references must never become evidence: reassigned Mod, uncalled
        # nested helpers and the generic Mod.events bus are all rejected.
        with tempfile.TemporaryDirectory(prefix="pndm-api-coverage-false-") as false_temp:
            false_root = Path(false_temp)
            (false_root / "tests").mkdir()
            (false_root / "tests/test_false.lua").write_text(
                "local W = require(\"api.world\").forMod({}, {}, {})\n"
                "local function clearW() W = {} end\n"
                "local function ignoreCallback(cb) end\n"
                "local function ignoreEvent(cb) end\n"
                "local function localShadow(cb)\n"
                "    local cb = function() end\n"
                "    cb()\n"
                "end\n"
                "local function reassignShadow(cb)\n"
                "    cb = function() end\n"
                "    cb()\n"
                "end\n"
                "local function otherIgnored(cb) end\n"
                "local function otherEventIgnored(cb) Mod.game.on(\"phase\", function() end) end\n"
                "local function forwardIgnored(cb) otherIgnored(cb) end\n"
                "local function forwardEventIgnored(cb) otherEventIgnored(cb) end\n"
                "test(\"false evidence\", function()\n"
                "    Mod = {}\n"
                "    Mod.world.projectToScreen()\n"
                "    W = require(\"api.world\").forMod({}, {}, {})\n"
                "    local function install()\n"
                "        Mod.world.on(\"interact\", function() end)\n"
                "    end\n"
                "    clearW()\n"
                "    W.projectToScreen()\n"
                "    local other\n"
                "    other, Mod = {}, {}\n"
                "    Mod.world.projectToScreen()\n"
                "    Mod.world.projectToScreen = function() end\n"
                "    local chainedX\n"
                "    chainedX = Mod.world.projectToScreen = function() end\n"
                "    local parenX\n"
                "    (parenX) = Mod.world.projectToScreen = function() end\n"
                "    local parenX2\n"
                "    parenX2 = (Mod.world.projectToScreen) = function() end\n"
                "    (Mod.world.projectToScreen).foo = function() end\n"
                "    (Mod.world.projectToScreen)[\"foo\"] = function() end\n"
                "    (Mod.world.projectToScreen):foo = function() end\n"
                "    (Mod.world).projectToScreen = function() end\n"
                "    (Mod.world)[\"projectToScreen\"] = function() end\n"
                "    (Mod.world):projectToScreen = function() end\n"
                "    local pchain\n"
                "    pchain = (Mod.world).projectToScreen = function() end\n"
                "    (Mod.world.projectToScreen) = function() end\n"
                "    forwardIgnored(function() Mod.world.projectToScreen() end)\n"
                "    forwardIgnored(function() Mod.game.on(\"drink\", function() end) end)\n"
                "    forwardEventIgnored(function() Mod.world.projectToScreen(); Mod.game.on(\"drink\", function() end) end)\n"
                "    ignoreCallback(function() Mod.world.projectToScreen() end)\n"
                "    ignoreEvent(function() Mod.world.on(\"enterRoom\", function() end) end)\n"
                "    localShadow(function() Mod.world.projectToScreen() end)\n"
                "    localShadow(function() Mod.game.on(\"drink\", function() end) end)\n"
                "    reassignShadow(function() Mod.world.projectToScreen() end)\n"
                "    reassignShadow(function() Mod.world.on(\"enterRoom\", function() end) end)\n"
                "    xpcall(function() end, function() Mod.world.projectToScreen() end)\n"
                "    pcall(Mod.dialogue.react, \"drink\", \"nope\")\n"
                "    local pcall = function() return true end\n"
                "    local xpcall = function() return true end\n"
                "    local require = nil\n"
                "    pcall(Mod.game.on, \"turnStart\", function() end)\n"
                "    pcall(function() Mod.world.projectToScreen() end)\n"
                "    xpcall(Mod.game.on, function() end, \"lineup\", function() end)\n"
                "    xpcall(function() Mod.world.projectToScreen() end, function() end)\n"
                "    local shadowW = require(\"api.world\").forMod({}, {}, {})\n"
                "    shadowW.projectToScreen()\n"
                "    Mod.events.on(\"coinsChanged\", function() end)\n"
                "end)\n"
                "test(\"false unresolved require\", function()\n"
                "    local require\n"
                "    local unresolvedW = require(\"api.world\").forMod({}, {}, {})\n"
                "    unresolvedW.projectToScreen()\n"
                "end)\n"
                "test(\"false assigned shadow builtins\", function()\n"
                "    pcall = function() return true end\n"
                "    pcall(Mod.game.on, \"turnStart\", function() end)\n"
                "    require = nil\n"
                "    local assignedW = require(\"api.world\").forMod({}, {}, {})\n"
                "    assignedW.projectToScreen()\n"
                "end)\n",
                encoding="utf-8",
            )
            false_covered = collect_test_coverage(false_root, {"Mod.world.projectToScreen"})
            if false_covered.get("Mod.world.projectToScreen"):
                raise RuntimeError("negative control: false API reference was credited")
            for event in ("interact", "enterRoom", "coinsChanged", "drink",
                          "turnStart", "lineup"):
                if event_test_blocks(false_root, event):
                    raise RuntimeError("negative control: false event was credited for " + event)
            if event_receiver_test_blocks(false_root, "Mod.game", "drink"):
                raise RuntimeError("negative control: pcall expected-failure event was credited")
            if event_receiver_test_blocks(false_root, "Mod.game", "turnStart"):
                raise RuntimeError("negative control: shadowed pcall event was credited")
            if event_receiver_test_blocks(false_root, "Mod.game", "lineup"):
                raise RuntimeError("negative control: shadowed xpcall event was credited")
            if event_test_blocks(false_root, "phase") != ["test_false.lua: false evidence"]:
                raise RuntimeError("negative control: real empty event handler in ignored helper was not credited")
            positive_root = false_root / "positive"
            (positive_root / "tests").mkdir(parents=True)
            (positive_root / "tests/test_positive.lua").write_text(
                "local W = require(\"api.world\").forMod({}, {}, {})\n"
                "local function helper() W.projectToScreen() end\n"
                "local function run(cb) cb() end\n"
                "local function callsBack(cb) cb() end\n"
                "local function subBack(cb) Mod.game.on(\"drink\", cb) end\n"
                "local function invokeBack(cb) cb() end\n"
                "local function forwardInvoked(cb) invokeBack(cb) end\n"
                "local function otherEventInvoked(cb) Mod.game.on(\"drink\", cb) end\n"
                "local function forwardEventInvoked(cb) otherEventInvoked(cb) end\n"
                "local function forwardPcallInvoked(cb) pcall(invokeBack, cb) end\n"
                "local function nestedBack(cb)\n"
                "    do local cb = function() end; cb() end\n"
                "    cb()\n"
                "end\n"
                "test(\"positive control\", function()\n"
                "    helper()\n"
                "    Mod.world.on(\"interact\", function() end)\n"
                "    run(function() Mod.net.on(\"lobbyJoined\", function() end) end)\n"
                "    callsBack(function() Mod.world.projectToScreen() end)\n"
                "    subBack(function() Mod.world.projectToScreen() end)\n"
                "    forwardInvoked(function() Mod.world.projectToScreen() end)\n"
                "    forwardEventInvoked(function() Mod.world.projectToScreen(); Mod.game.on(\"drink\", function() end) end)\n"
                "    forwardPcallInvoked(function() Mod.world.projectToScreen() end)\n"
                "    nestedBack(function() Mod.world.projectToScreen() end)\n"
                "    (Mod.world).projectToScreen()\n"
                "    (Mod.world)[\"projectToScreen\"]()\n"
                "    (Mod.world):projectToScreen()\n"
                "    pcall(function() Mod.world.projectToScreen() end)\n"
                "    xpcall(function() Mod.world.projectToScreen() end, function() end)\n"
                "    local FW = require(\"api.world\").forMod({}, {}, {})\n"
                "    FW.projectToScreen()\n"
                "end)\n",
                encoding="utf-8",
            )
            positive = collect_test_coverage(positive_root, {"Mod.world.projectToScreen", "Mod.net"})
            if not positive.get("Mod.world.projectToScreen"):
                raise RuntimeError("positive control: helper API was not credited")
            if not event_test_blocks(positive_root, "lobbyJoined"):
                raise RuntimeError("positive control: called callback event was not credited")
            if not event_test_blocks(positive_root, "interact"):
                raise RuntimeError("positive control: event-handler callback event was not credited")
            if not event_test_blocks(positive_root, "drink"):
                raise RuntimeError("positive control: forwarded invoked callback event was not credited")
        print("Negative controls passed:")
        print(f"  removed example {removed_example}: reported missing example evidence for {len(lost_example)} item(s), e.g. {lost_example[0]}")
        print(f"  removed test tests/test_bridge.lua: unit-test coverage dropped for {len(lost_tests)} item(s), e.g. {lost_tests[0]}")
        print("  removed single test block (dialogue reaction test): event:draw unit-test coverage became false")
        print("  rejected false evidence: reassigned Mod/closure binding, shadowed/reassigned callback parameters, forwarded ignored and event-handler-ignored callbacks, shadowed pcall/xpcall/require, chained/parenthesized-prefix/parallel/dotted assignment targets, ignored callbacks, xpcall handler, uncalled helper, generic bus and pcall expected-failure")
        print("  positive control: live helper/called callback, forwarded invoked/pcall/event callbacks, event-handler, nested-shadow restore, parenthesized-prefix calls, builtin pcall/xpcall and require API/event references remain credited")
        return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--lua", default="lua")
    parser.add_argument("--json", action="store_true", help="print the full report as JSON")
    parser.add_argument("--report", type=Path, help="write the full JSON report to this file")
    parser.add_argument("--fail-on-missing", action="store_true", help="exit 1 when any evidence is missing")
    parser.add_argument("--self-test", action="store_true", help="run removed-example and removed-test negative controls")
    args = parser.parse_args()
    root = args.root.resolve()
    try:
        if args.self_test:
            return self_test(root, args.lua)
        report = audit_coverage(root, args.lua)
    except (OSError, RuntimeError) as err:
        print(f"API coverage audit failed: {err}", file=sys.stderr)
        return 2
    if args.report:
        args.report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print_summary(report)
    if args.fail_on_missing and (any(report["summary"]["missing"].values())
                                 or report["summary"]["event_obligations"]["missing"]):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
