#!/usr/bin/env python3
"""Convert Markdown on stdin to an Atlassian Document Format (ADF) doc on stdout.

Usage: md2adf.py [--base-url URL] [--projects KEY,KEY] < body.md > body.json

Beyond plain Markdown:
  OWL-123                    a link to the ticket, for keys of the --projects given (needs --base-url)
  @[Ada Owl](<accountId>)    a mention that notifies Ada
  <https://...>              a smart link (Jira shows the page's title, and a ticket's status)
  :::info ... :::            a panel: info, note, warning, success or error
  :::expand Title ... :::    a collapsed section, top level only
  | a | b |                  a table; the first row is the header
  - [ ] item / - [x] item    a checkbox, open or ticked

A GitHub PR or issue link whose text is only its number (#812, repo #812) is labelled repo#812,
and a file:line link to a line range is labelled file:start-end.
Problems it can't fix (a bare #812, a date with no year, an @Name that notifies nobody) go to stderr.
"""
import argparse
import json
import re
import sys

PANELS = {"info", "note", "warning", "success", "error"}
GITHUB_REF = re.compile(r"^https://github\.com/[\w.-]+/([\w.-]+)/(?:pull|issues)/(\d+)(?:[/?#].*)?$")
REF_TEXT = re.compile(r"^(?:(?:[\w.-]+/)?[\w.-]+\s*)?#(\d+)$")
RANGE_HREF = re.compile(r"#L(\d+)-L(\d+)$")
LINE_TEXT = re.compile(r"^(.+):(\d+)$")

LIST_ITEM = re.compile(r"^( *)([-*+]|\d+[.)])\s+(.*)$")
TASK = re.compile(r"^\[([ xX])\]\s+(.*)$")
FENCE = re.compile(r"^ *(`{3,}|~{3,})\s*([\w+#.-]*)\s*$")
CONTAINER = re.compile(r"^:::\s*(\w+)\s*(.*?)\s*$")
HEADING = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
RULE = re.compile(r"^ {0,3}([-*_])(?:\s*\1){2,}\s*$")
TABLE_SEP = re.compile(r"^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)*\|?\s*$")

# Earliest match wins; at the same position, the first pattern listed wins
INLINE = [
    ("escape", re.compile(r"\\([\\`*_{}\[\]()#+\-.!|~<>@])")),
    ("code", re.compile(r"(`+)(.+?)\1")),
    ("mention", re.compile(r"@\[([^\]]+)\]\(([^)\s]+)\)")),
    ("link", re.compile(r"\[((?:[^\[\]]|\[[^\]]*\])+)\]\(([^)\s]+)\)")),
    ("card", re.compile(r"<(https?://[^>\s]+)>")),
    ("strong", re.compile(r"\*\*(.+?)\*\*|__(.+?)__")),
    ("strike", re.compile(r"~~(.+?)~~")),
    ("em", re.compile(r"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])|(?<!\w)_(?!\s)(.+?)(?<!\s)_(?!\w)")),
    ("url", re.compile(r"https?://[^\s<>()]+[^\s<>().,;:!?'\"]")),
]


class Converter:
    def __init__(self, base_url, projects):
        self.base_url = (base_url or "").rstrip("/")
        self.key = re.compile(r"\b(?:%s)-\d+\b" % "|".join(map(re.escape, projects))) if projects and base_url else None
        self.warnings = []
        self.ids = 0

    def warn(self, msg):
        if msg not in self.warnings:
            self.warnings.append(msg)

    # Blocks

    def blocks(self, lines, top=True, offset=0):
        """offset is the line number of lines[0] in the whole input, minus one, for warnings."""
        out, i = [], 0
        while i < len(lines):
            line = lines[i]
            if not line.strip():
                i += 1
                continue
            m = FENCE.match(line)
            if m:
                i = self.code_block(lines, i, m, out)
                continue
            m = CONTAINER.match(line)
            if m and m.group(1).lower() != "end":
                i = self.container(lines, i, m, out, top, offset)
                continue
            m = HEADING.match(line)
            if m:
                out.append({"type": "heading", "attrs": {"level": len(m.group(1))}, "content": self.inline(m.group(2))})
                i += 1
                continue
            if RULE.match(line):
                out.append({"type": "rule"})
                i += 1
                continue
            if line.lstrip().startswith("|") and i + 1 < len(lines) and TABLE_SEP.match(lines[i + 1]):
                i = self.table(lines, i, out)
                continue
            if line.lstrip().startswith(">"):
                j = i
                while j < len(lines) and lines[j].lstrip().startswith(">"):
                    j += 1
                inner = [re.sub(r"^\s*>\s?", "", l) for l in lines[i:j]]
                out.append({"type": "blockquote", "content": self.blocks(inner, False, offset + i) or [self.para("")]})
                i = j
                continue
            if LIST_ITEM.match(line):
                i = self.list_block(lines, i, out, offset)
                continue
            j = i
            while j < len(lines) and lines[j].strip() and not self.starts_block(lines, j):
                j += 1
            j = max(j, i + 1)
            out.append(self.paragraph(lines[i:j]))
            i = j
        return out

    def starts_block(self, lines, j):
        line = lines[j]
        return bool(FENCE.match(line) or CONTAINER.match(line) or HEADING.match(line) or RULE.match(line)
                    or LIST_ITEM.match(line) or line.lstrip().startswith(">")
                    or (line.lstrip().startswith("|") and j + 1 < len(lines) and TABLE_SEP.match(lines[j + 1])))

    def code_block(self, lines, i, m, out):
        fence, lang = m.group(1), m.group(2)
        body, j = [], i + 1
        while j < len(lines) and not re.match(r"^ *%s%s*\s*$" % (re.escape(fence[0]), re.escape(fence)), lines[j]):
            body.append(lines[j])
            j += 1
        node = {"type": "codeBlock"}
        if lang:
            node["attrs"] = {"language": lang.lower()}
        text = "\n".join(body)
        if text:
            node["content"] = [{"type": "text", "text": text}]
        out.append(node)
        return j + 1

    def container(self, lines, i, m, out, top, offset):
        kind, title = m.group(1).lower(), m.group(2)
        depth, j = 1, i + 1
        while j < len(lines):
            c = CONTAINER.match(lines[j])
            if lines[j].strip() == ":::":
                depth -= 1
                if depth == 0:
                    break
            elif c:
                depth += 1
            j += 1
        if depth:
            self.warn(f":::{kind} at line {offset + i + 1} has no closing ::: line; it runs to the end")
        inner = self.blocks(lines[i + 1:j], False, offset + i + 1) or [self.para("")]
        if kind in PANELS:
            if title:
                inner.insert(0, self.paragraph([f"**{title}**"]))
            # Jira answers 400 INVALID_INPUT to a table, quote or panel inside a panel (tested Dec 2026)
            moved = [n for n in inner if n["type"] in ("table", "blockquote", "panel")]
            kept = [n for n in inner if n not in moved] or [self.para("")]
            if moved:
                self.warn(f":::{kind} at line {offset + i + 1} cannot hold a table, quote or panel; moved them after it")
            out.append({"type": "panel", "attrs": {"panelType": kind}, "content": kept})
            out.extend(moved)
        elif kind == "expand" and top:
            out.append({"type": "expand", "attrs": {"title": title}, "content": inner})
        else:
            why = "an expand only works at the top level" if kind == "expand" else "it is not a panel type or expand"
            self.warn(f":::{kind} at line {offset + i + 1} was dropped and its content kept: {why}")
            out.extend(inner)
        return j + 1

    def table(self, lines, i, out):
        rows, j = [], i
        while j < len(lines) and lines[j].lstrip().startswith("|"):
            if j != i + 1:
                rows.append(self.cells(lines[j]))
            j += 1
        width = max(len(r) for r in rows)
        content = []
        for n, row in enumerate(rows):
            cell = "tableHeader" if n == 0 else "tableCell"
            row = row + [""] * (width - len(row))
            content.append({"type": "tableRow", "content": [{"type": cell, "content": [self.para(c)]} for c in row]})
        out.append({"type": "table", "attrs": {"isNumberColumnEnabled": False, "layout": "default"}, "content": content})
        return j

    def cells(self, line):
        line = line.strip()
        line = line[1:] if line.startswith("|") else line
        line = line[:-1] if line.endswith("|") and not line.endswith("\\|") else line
        return [c.strip().replace("\\|", "|") for c in re.split(r"(?<!\\)\|", line)]

    def list_block(self, lines, i, out, offset):
        first = LIST_ITEM.match(lines[i])
        indent, ordered = len(first.group(1)), first.group(2)[0].isdigit()
        items, tasks, j = [], [], i
        while j < len(lines):
            m = LIST_ITEM.match(lines[j])
            if not m or len(m.group(1)) != indent or m.group(2)[0].isdigit() != ordered:
                break
            start, body = j, [m.group(3)]
            content_indent = indent + len(m.group(2)) + 1
            j += 1
            while j < len(lines):
                line = lines[j]
                if not line.strip():
                    nxt = next((l for l in lines[j + 1:] if l.strip()), "")
                    if len(nxt) - len(nxt.lstrip()) > indent:
                        body.append("")
                        j += 1
                        continue
                    break
                lead = len(line) - len(line.lstrip())
                if lead > indent:
                    body.append(line[min(lead, content_indent):])
                elif body[-1].strip() and not self.starts_block(lines, j):
                    body.append(line.strip())
                else:
                    break
                j += 1
            items.append({"type": "listItem", "content": self.blocks(body, False, offset + start) or [self.para("")]})
            tasks.append((TASK.match(body[0]), body[1:], offset + start))
        if not ordered and all(t[0] for t in tasks):
            out.append(self.task_list(tasks))
            return j
        node = {"type": "orderedList" if ordered else "bulletList", "content": items}
        if ordered and int(re.match(r"\d+", first.group(2)).group()) != 1:
            node["attrs"] = {"order": int(re.match(r"\d+", first.group(2)).group())}
        out.append(node)
        return j

    def task_list(self, tasks):
        """Jira rejects a taskList or taskItem without a localId unique in the document."""
        items = []
        for m, rest, line in tasks:
            if any(self.starts_block(rest, k) for k in range(len(rest)) if rest[k].strip()):
                self.warn(f"checkbox at line {line + 1} holds a list or block, kept as text: a checkbox holds one line")
            text = " ".join(l.strip() for l in [m.group(2)] + rest if l.strip())
            items.append({"type": "taskItem", "attrs": {"localId": self.next_id(), "state": "DONE" if m.group(1) in "xX" else "TODO"},
                          "content": self.inline(text)})
        return {"type": "taskList", "attrs": {"localId": self.next_id()}, "content": items}

    def next_id(self):
        self.ids += 1
        return f"md2adf-{self.ids}"

    def paragraph(self, lines):
        nodes = []
        for n, line in enumerate(lines):
            hard = line.endswith("  ") or line.endswith("\\")
            text = line[:-1] if line.endswith("\\") else line
            nodes.extend(self.inline(text.strip()))
            if n < len(lines) - 1:
                nodes.append({"type": "hardBreak"} if hard else {"type": "text", "text": " "})
        return {"type": "paragraph", "content": merge(nodes)}

    def para(self, text):
        return {"type": "paragraph", "content": self.inline(text)}

    # Inline

    def inline(self, s, marks=()):
        return merge(self._inline(s, list(marks)))

    def _inline(self, s, marks):
        out, pos = [], 0
        while pos < len(s):
            best = None
            for name, rx in INLINE:
                m = rx.search(s, pos)
                if m and (best is None or m.start() < best[1].start()):
                    best = (name, m)
            if not best:
                break
            name, m = best
            out.extend(self.plain(s[pos:m.start()], marks))
            out.extend(self.token(name, m, marks))
            pos = m.end()
        out.extend(self.plain(s[pos:], marks))
        return out

    def token(self, name, m, marks):
        if name == "escape":
            return [text_node(m.group(1), marks)]
        if name == "code":
            return [text_node(m.group(2).strip() or m.group(2), only_link(marks) + [{"type": "code"}])]
        if name == "mention":
            label = m.group(1) if m.group(1).startswith("@") else "@" + m.group(1)
            return [{"type": "mention", "attrs": {"id": m.group(2), "text": label}}]
        if name == "link":
            text, href = self.label(m.group(1), m.group(2)), m.group(2)
            return self._inline(text, marks + [{"type": "link", "attrs": {"href": href}}])
        if name == "card":
            return [{"type": "inlineCard", "attrs": {"url": m.group(1)}}]
        if name in ("strong", "strike", "em"):
            inner = m.group(1) if m.group(1) is not None else m.group(2)
            return self._inline(inner, marks + [{"type": name}])
        if name == "url":
            return [text_node(m.group(0), marks + [{"type": "link", "attrs": {"href": m.group(0)}}])]
        raise ValueError(name)

    def label(self, text, href):
        gh = GITHUB_REF.match(href)
        ref = REF_TEXT.match(text.strip())
        if gh and ref and ref.group(1) == gh.group(2):
            return f"{gh.group(1)}#{gh.group(2)}"
        rng, line = RANGE_HREF.search(href), LINE_TEXT.match(text.strip())
        if rng and line and line.group(2) == rng.group(1) and rng.group(1) != rng.group(2):
            return f"{line.group(1)}:{rng.group(1)}-{rng.group(2)}"
        return text

    def plain(self, s, marks):
        if not s:
            return []
        linked = any(mk["type"] == "link" for mk in marks)
        if not linked:
            self.lint(s)
        if linked or not self.key:
            return [text_node(s, marks)]
        out, pos = [], 0
        for m in self.key.finditer(s):
            out.append(text_node(s[pos:m.start()], marks))
            out.append(text_node(m.group(0), marks + [{"type": "link", "attrs": {"href": f"{self.base_url}/browse/{m.group(0)}"}}]))
            pos = m.end()
        out.append(text_node(s[pos:], marks))
        return [n for n in out if n["text"]]

    def lint(self, s):
        for m in re.finditer(r"(?<![\w/#&])#(\d{2,})\b", s):
            self.warn(f"#{m.group(1)} has no link: write it as [repo#{m.group(1)}](https://github.com/<org>/<repo>/pull/{m.group(1)})")
        for m in re.finditer(r"(?<![\w/.:-])(\d{1,2})/(\d{1,2})(?![\w/.:-])", s):
            if 1 <= int(m.group(1)) <= 12 and 1 <= int(m.group(2)) <= 31:
                self.warn(f"{m.group(0)} has no year: write the date as Dec 9, 2026")
        for m in re.finditer(r"(?<![\w@\[])@([A-Z][\w.-]*)", s):
            self.warn(f"@{m.group(1)} is plain text and notifies nobody: write @[Name](<accountId>)")


def text_node(text, marks):
    node = {"type": "text", "text": text}
    if marks:
        node["marks"] = [dict(mk) for mk in marks]
    return node


def only_link(marks):
    """ADF lets the code mark sit only beside a link mark."""
    return [mk for mk in marks if mk["type"] == "link"]


def merge(nodes):
    out = []
    for n in nodes:
        if n["type"] == "text" and not n["text"]:
            continue
        if out and n["type"] == "text" and out[-1]["type"] == "text" and n.get("marks") == out[-1].get("marks"):
            out[-1] = dict(out[-1], text=out[-1]["text"] + n["text"])
        else:
            out.append(n)
    return out


def main():
    p = argparse.ArgumentParser(description="Markdown on stdin to an ADF doc on stdout")
    p.add_argument("--base-url", help="the Jira site, e.g. https://acme.atlassian.net; ticket keys link only with it")
    p.add_argument("--projects", default="", help="comma-separated project keys whose ticket keys become links")
    args = p.parse_args()
    projects = [k.strip().upper() for k in args.projects.split(",") if k.strip()]
    conv = Converter(args.base_url, projects)
    lines = sys.stdin.read().expandtabs(4).splitlines()
    doc = {"type": "doc", "version": 1, "content": conv.blocks(lines)}
    json.dump(doc, sys.stdout, ensure_ascii=False)
    sys.stdout.write("\n")
    for w in conv.warnings:
        print(f"md2adf: {w}", file=sys.stderr)


if __name__ == "__main__":
    main()
