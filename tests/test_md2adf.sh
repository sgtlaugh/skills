#!/usr/bin/env bash
# Tests for jira/md2adf.py: the ADF it builds from Markdown, its link fixes and the problems it reports
DIR="$(cd "$(dirname "$0")" && pwd)"
M="$DIR/../skills/jira/md2adf.py"
T=$(mktemp -d)
pass=0; fail=0
assert() {
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; pass=$((pass+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; fail=$((fail+1)); fi
}
conv() { python3 "$M" --base-url https://owlpost.atlassian.net --projects OWL,MOON > "$T/out.json" 2> "$T/err"; }
# Texts of the nodes carrying a mark of type $1, joined with |
marked() { jq -r --arg t "$1" '[.. | objects | select(.type? == "text" and any(.marks[]?; .type == $t)) | .text] | join("|")' "$T/out.json"; }
href() { jq -r --arg x "$1" '[.. | objects | select(.type? == "text" and .text == $x) | .marks[]? | select(.type == "link") | .attrs.href][0] // "none"' "$T/out.json"; }

echo "=== md2adf.py ==="
conv <<'EOF'
Owl sightings at night return a 500 for OWL-412, seen 54 times.
Second line joins the first.

### Cause
- Lookup reads the wrong team: [moon.py:31](https://github.com/acme/owlpost/blob/3f9c2d1/src/moon.py#L31-L36).
- One-line range stays: [moon.py:40](https://github.com/acme/owlpost/blob/3f9c2d1/src/moon.py#L40-L40).
- [#812](https://github.com/acme/owlpost/pull/812) and [nest-api #77](https://github.com/acme/nest-api/pull/77) and [hoot#9](https://github.com/acme/hoot/issues/9) and [the cache PR](https://github.com/acme/owlpost/pull/813).
  - Nested under the third, mentions MOON-7 and not UTF-8 or SENTRY-12.

3. Third first
4. Then fourth

Keys stay plain in `OWL-1` code and in [OWL-2](https://example.com/x) links; a **bold `code`** loses bold.
Set `apply to all assets`, keep snake_case_name, *em*, ~~gone~~, \*not em\*, https://example.com/owls.
Ask @[Ada Owl](5b10ac8d82e05b22cc7d4ef5) and see <https://owlpost.atlassian.net/browse/OWL-9>.

:::warning Heads up
Panels hold blocks.
:::

:::expand Evidence
| Org size | Skipped |
|---|---|
| 21,240 | 1,240 \| some |

```python
for owl in owls:
    hoot(owl)
```
:::

> Quoted owl.

---
EOF
assert "it exits 0 and prints one doc" "0:doc:1" "$?:$(jq -r .type "$T/out.json"):$(jq .version "$T/out.json")"
assert "the top level is paragraph, heading, list, list, paragraph, panel, expand, quote, rule" \
    "paragraph heading bulletList orderedList paragraph panel expand blockquote rule" "$(jq -r '[.content[].type] | join(" ")' "$T/out.json")"
assert "soft-wrapped lines join with a space" "Owl sightings at night return a 500 for |OWL-412|, seen 54 times. Second line joins the first." \
    "$(jq -r '[.content[0].content[] | .text] | join("|")' "$T/out.json")"
assert "a ticket key of a listed project links to the ticket" "https://owlpost.atlassian.net/browse/OWL-412:https://owlpost.atlassian.net/browse/MOON-7" \
    "$(href OWL-412):$(href MOON-7)"
assert "a key of an unlisted project, UTF-8, a key in code and a key that is already link text stay as they are" \
    "none:none:none:https://example.com/x" "$(href SENTRY-12):$(href UTF-8):$(href OWL-1):$(href OWL-2)"
assert "a range link reads file:start-end; a one-line range and plain line links are left alone" "moon.py:31-36:moon.py:40" \
    "$(jq -r '[.. | objects | select(.type? == "text" and (.text | startswith("moon.py")))| .text] | join(":")' "$T/out.json")"
assert "a PR or issue link labelled by number reads repo#N; descriptive link text is kept" "owlpost#812|nest-api#77|hoot#9|the cache PR" \
    "$(jq -r '[.. | objects | select(.type? == "text" and any(.marks[]?; .type == "link" and (.attrs.href | test("github.com/.*/(pull|issues)/")))) | .text] | join("|")' "$T/out.json")"
assert "a nested list sits inside its list item" "bulletList" "$(jq -r '.content[2].content[2].content[1].type' "$T/out.json")"
assert "an ordered list keeps its start number" "3:2" "$(jq -r '.content[3] | "\(.attrs.order):\(.content | length)"' "$T/out.json")"
assert "code marks: inline code, and code inside bold keeps only the code mark" "OWL-1|code|apply to all assets" "$(marked code)"
assert "no text node carries code with any mark but link" "0" \
    "$(jq '[.. | objects | select(.type? == "text" and any(.marks[]?; .type == "code")) | select(any(.marks[]; .type != "code" and .type != "link"))] | length' "$T/out.json")"
assert "bold (the panel title too), em and strike; snake_case and escaped stars stay text" "bold |Heads up|em|gone" "$(marked strong)|$(marked em)|$(marked strike)"
assert "escaped stars come out as literal stars" "1" "$(jq '[.. | objects | select(.type? == "text" and (.text | contains("*not em*")))] | length' "$T/out.json")"
assert "a bare URL becomes a link to itself, without the trailing period" "https://example.com/owls" "$(href https://example.com/owls)"
assert "@[Name](id) becomes a mention" "5b10ac8d82e05b22cc7d4ef5:@Ada Owl" \
    "$(jq -r '[.. | objects | select(.type? == "mention")][0].attrs | "\(.id):\(.text)"' "$T/out.json")"
assert "<url> becomes a smart link" "https://owlpost.atlassian.net/browse/OWL-9" "$(jq -r '[.. | objects | select(.type? == "inlineCard")][0].attrs.url' "$T/out.json")"
assert "a panel takes its type, and its title as a bold first line" "warning:Heads up:Panels hold blocks." \
    "$(jq -r '.content[5] | "\(.attrs.panelType):\(.content[0].content[0].text):\(.content[1].content[0].text)"' "$T/out.json")"
assert "an expand holds a table and a code block" "Evidence:table codeBlock" "$(jq -r '.content[6] | "\(.attrs.title):\([.content[].type] | join(" "))"' "$T/out.json")"
assert "a table: header row first, cells padded, escaped pipes kept" "tableHeader:tableCell:1,240 | some" \
    "$(jq -r '.content[6].content[0] | "\(.content[0].content[0].type):\(.content[1].content[0].type):\(.content[1].content[1].content[0].content[0].text)"' "$T/out.json")"
assert "a code block keeps its language and its newlines" "python:2" \
    "$(jq -r '.content[6].content[1] | "\(.attrs.language):\(.content[0].text | split("\n") | length)"' "$T/out.json")"
assert "a clean draft prints no warnings" "" "$(cat "$T/err")"

conv <<'EOF'
Fixed by #4442 on 12/09 with 50% of 1/2026 traffic; ask @Debasis Roy.
Open question #1 is not a PR, and ada@example.com is not a mention.
:::expand Outer
:::expand Inner
Text
:::
:::
:::info
Never closed
EOF
assert "a bare PR number, a date with no year and a plain @Name are each reported once" "1:1:1" \
    "$(grep -c '#4442 has no link' "$T/err"):$(grep -c '12/09 has no year' "$T/err"):$(grep -c '@Debasis is plain text' "$T/err")"
assert "#1, a month/year and an email are not reported" "0:0:0" \
    "$(grep -c '#1 has' "$T/err"):$(grep -c '1/2026' "$T/err"):$(grep -c '@example' "$T/err")"
assert "a nested expand is dropped with a warning and its text kept" "1:Text" \
    "$(grep -c 'expand at line 4 was dropped' "$T/err"):$(jq -r '.content[1].content[0].content[0].text' "$T/out.json")"
assert "an unclosed container is reported and runs to the end" "1:panel" \
    "$(grep -c ':::info at line 8 has no closing' "$T/err"):$(jq -r '.content[-1].type' "$T/out.json")"

conv <<'EOF'
### Acceptance criteria
- [ ] Every owl in OWL-120 gets mail.
- [x] A restarted delivery
  resumes where it stopped.

- [ ] mixed with
- a plain bullet
EOF
assert "a list of checkboxes becomes a taskList of TODO and DONE items" "taskList:TODO,DONE" \
    "$(jq -r '.content[1] | "\(.type):\([.content[].attrs.state] | join(","))"' "$T/out.json")"
assert "every task list and item has a localId, unique in the doc" "3:3" \
    "$(jq '[.. | objects | select(.type? == "taskList" or .type? == "taskItem") | .attrs.localId] | length' "$T/out.json"):$(jq '[.. | objects | select(.type? == "taskList" or .type? == "taskItem") | .attrs.localId] | unique | length' "$T/out.json")"
assert "a checkbox holds inline text, links included, and joins its wrapped lines" "text:https://owlpost.atlassian.net/browse/OWL-120:A restarted delivery resumes where it stopped." \
    "$(jq -r '.content[1].content | "\(.[0].content[0].type):\(.[0].content[1].marks[0].attrs.href):\(.[1].content[0].text)"' "$T/out.json")"
assert "a list mixing checkboxes and plain bullets stays a bullet list" "bulletList:[ ] mixed with" \
    "$(jq -r '.content[2] | "\(.type):\(.content[0].content[0].content[0].text)"' "$T/out.json")"

conv <<'EOF'
:::note Barn rules
Owls sort mail here.

```python
sort(mail)
```

| Owl | Letters |
|---|---|
| Hedwig | 12 |

> Quoted owl.
:::
EOF
assert "a panel keeps text and code, and a table or quote moves out after it, with a warning" "panel:paragraph paragraph codeBlock|table|blockquote|1" \
    "$(jq -r '[(.content[0] | "\(.type):\([.content[].type] | join(" "))"), (.content[1:][] | .type)] | join("|")' "$T/out.json")|$(grep -c 'cannot hold a table, quote or panel' "$T/err")"

python3 "$M" < <(printf 'See OWL-5.\n') > "$T/out.json" 2>/dev/null
assert "with no --base-url, ticket keys stay plain text" "See OWL-5." "$(jq -r '.content[0].content[0].text' "$T/out.json")"
printf '' | python3 "$M" > "$T/out.json"
assert "empty input is an empty doc" "0" "$(jq '.content | length' "$T/out.json")"

rm -rf "$T"
echo "  --- $pass passed, $fail failed ---"
[ "$fail" -eq 0 ]
