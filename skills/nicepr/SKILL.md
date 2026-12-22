---
name: nicepr
description: Generate short, human PR titles and descriptions from branch diff and JIRA context; with --create or --update, pushes to your fork and opens or edits the PR
allowed-tools: Read, Write, Edit, Skill, Bash(git log:*), Bash(git diff:*), Bash(git branch:*), Bash(git remote:*), Bash(git symbolic-ref:*), Bash(git rev-parse:*), Bash(git merge-base:*), Bash(git merge-tree:*), Bash(git fetch:*), Bash(git push:*), Bash(gh api:*), Bash(gh pr create:*), Bash(gh pr view:*), Bash(gh pr edit:*), Bash(gh search prs:*), Bash(jq:*), Bash(cat:*), Bash(sed:*), Bash(grep:*), Bash(cd:*)
---

# /nicepr - Generate PR Description

Generate a clean PR title + description from current branch changes and JIRA context.

## Usage

```
/nicepr                                # generate PR description (local only)
/nicepr --humanize                     # generate + strip AI patterns via humanize skill
/nicepr --humanize --concise           # same + cut length ~50%
/nicepr --create                       # push branch + create PR on GitHub
/nicepr --create --draft               # push branch + create draft PR
/nicepr --create --reviewers acme/backend  # create + assign reviewers (users or org/team); default: work.json "reviewers", none on a draft
/nicepr --update                       # regenerate description for existing PR
/nicepr --create --yes                 # skip the "Look good?" wait: the caller already has your word (/ludleth --pr)
/nicepr --update --yes                 # the same for an update: no confirm before the edit (/siegmeyer)
/nicepr --dir <path> ...               # run in another checkout (a worktree a calling skill made)
/nicepr --dir <path> --branch <name> ...  # a detached worktree: <name> is the PR's branch
```

## Step 0 - Gather Context

Run detection steps separately - if a step fails, handle it before continuing. Don't chain dependent steps.

With `--dir <path>`, every command block in this skill starts with `cd <path> && `: the shell does not keep a `cd` outside the session's working directories, so without it `git branch --show-current` reads, and Step 4 pushes, whatever checkout the session started in.

**Step 0a: Branch, user, and remotes**
```bash
BRANCH=$(git branch --show-current) && GH_USER=$(gh api user --jq .login 2>/dev/null) && git remote -v
```
With `--branch <name>`, `BRANCH` is `<name>`: a calling skill's detached worktree has no current branch.

**Step 0b: Detect fork and upstream remotes**

From `git remote -v` output:
- **Fork remote**: the remote whose URL's owner is `$GH_USER` (your GitHub login, e.g. `github.com:octocat/<repo>`), whatever its name - `gh repo fork --clone` names your fork `origin`
- **Upstream remote**: the org repo. Detect in priority order:
  1. If fork remote exists, query `gh api "repos/$FORK_REPO" --jq '.parent.full_name'` for parent, match to a remote
  2. If `origin` exists AND points to an org repo (not a personal fork), use it
  3. Look for an org-named remote or `upstream` in `git remote -v` output
  4. Your own repo that is not a fork (rule 1 finds no parent, and no remote is an org repo): the fork remote is the upstream too - `UPSTREAM=$FORK_REMOTE`, `ORG_REPO=$FORK_REPO` - and the PR goes from a branch of that repo to its own base

Do NOT assume `origin` exists. Do NOT error out if `origin` is missing - detect upstream from other remotes.

Record the detected values as literals. Shell variables do not persist between Bash calls, so every later command block (Step 0c onward) starts by re-declaring the ones it uses:
```bash
BRANCH=<branch> GH_USER=<login> FORK_REMOTE=<fork remote name, empty if none> FORK_REPO=<owner/repo from the fork URL> UPSTREAM=<upstream remote name> ORG_REPO=<owner/repo from the upstream URL>
HEAD_REF=<"$GH_USER:$BRANCH" when FORK_REPO differs from ORG_REPO, else "$BRANCH">
```

**Step 0c: Base branch and diff**
```bash
# The org repo's default branch from GitHub: a remote you added yourself has no local HEAD ref, and an unfetched
# one has no main either, so guessing main/master locally picks master on a main-based repo
BASE=$(gh api "repos/$ORG_REPO" --jq .default_branch 2>/dev/null)
[ -n "$BASE" ] || BASE=$(git symbolic-ref --short refs/remotes/$UPSTREAM/HEAD 2>/dev/null | sed "s@^$UPSTREAM/@@")

# Fetch base to ensure it's current
git fetch $UPSTREAM $BASE 2>&1

# All changes on this branch vs base
git log $UPSTREAM/$BASE..HEAD --format="%s%n%b"
git diff --stat $UPSTREAM/$BASE...HEAD
git diff $UPSTREAM/$BASE...HEAD
```

Empty `git log` output -> stop with 'No commits ahead of $UPSTREAM/$BASE'; generating a body is NOT valid.

**Extra commits.** The base is `$UPSTREAM/$BASE` and nothing else: comparing against another remote (your fork, a local clone's `src`, a local `master`) is WRONG. When the caller's prompt states the base and the PR's commits, use those and never warn about other commits. Otherwise a note that the branch carries commits beyond the change is allowed only for a commit that `git merge-base --is-ancestor <commit> $UPSTREAM/$BASE` shows is NOT on the base, after the fetch above succeeded. If that fetch failed or `$UPSTREAM/$BASE` doesn't exist, write no such note: an unverified "this commit isn't on master yet" is a false claim in the PR.

Record the detected `BASE` as a literal alongside the Step 0b values.

Always read full diff - needed for accurate Changes bullets. For very large diffs (500+ lines), focus on the most impactful changes and summarize the rest.

Extract JIRA ticket ID from branch name (pattern `[A-Z]+-\d+`). If found, invoke the `/jira` skill to fetch the ticket (e.g., `/jira PROJ-1234`) for summary, description, and linked issues. Treat any of these as a failed fetch: stderr contains `unset in the credentials file`, `Could not open file` or any `curl: (N)`, empty output, `.errorMessages` in the response, or no `.fields.summary`. On a failed fetch, skip JIRA and generate from commits only - stopping to ask for credentials or editing the credentials file is NOT valid.

## Step 1 - Generate PR Title

Format: `<TICKET-ID>: <Short Title Case Description>`

- Under 70 characters, **Title Case** (capitalize significant words - not articles/prepositions like "a", "the", "in", "of")
- Imperative mood for titles ("Fix", "Add", "Remove")
- Ticket ID from branch name (e.g., `PROJ-1234` from `PROJ-1234-add-csv-export`)
- No ticket ID in branch? Just the description
- Example: `PROJ-1234: Add CSV Export to the Reports Page`

## Step 2 - Generate PR Body

Short, clean, scannable. Write like a human talking to a teammate, not a report.

### Template

```markdown
> [!CAUTION]
> Do not merge until every PR under Merge Order in QA Steps is merged and deployed.
<!-- only with a Merge Order, word for word, always the first line -->

**Ticket:** <JIRA_URL>/browse/<TICKET-ID>
<!-- omit Ticket line entirely if no ticket -->

### Why

<Optional **Root Cause:** one-line summary, first, when the cause differs from the symptom. Must stay one line. If it needs a paragraph, it's the Why section itself, not a lead-in.>
<1-2 sentences: the problem or need, sized with real numbers. Not what the code does - why it needs to change.>

<details>
<summary><b>Changes</b></summary>

- Verb-led bullet per decision a reviewer would ask about.

- One fact per bullet. Short, direct.

- Code snippets when they clarify a decision.

- Blank line between bullets when each bullet has substantial text (more than a short phrase). For short, one-line bullets, no blank line needed.

</details>

<!-- Related Issues is optional - only when there are linked Sentry/JIRA/GitHub references -->
<details>
<summary><b>Related Issues</b></summary>

**Sentry issues:**
- [ISSUE-ID](url) - N events, description

**JIRA:**
- [TICKET-ID](url) - description

**GitHub:**
- https://github.com/<org>/<repo>/pull/<N> - how it relates

</details>

### ✅ QA Steps

#### Merge Order
<!-- only when another PR must merge or deploy first -->
- [ ] https://github.com/<org>/<repo>/pull/<N> is merged and deployed

#### Checks
- [ ] <Step 1>
- [ ] <Step 2>
```

Related Issues always collapses. Changes collapses when it has 4 or more bullets or any bullet runs past one line; a short Changes stays open as `### Changes`, since collapsing it hides little and costs a click. Reviewers read the Why, the callout and the QA list, and open the rest on demand. So a behavior change a caller or user will notice stays visible too, as a Why sentence or the callout; only in Changes is WRONG. Keep a blank line after `</summary>` and before `</details>`, or GitHub renders the inner markdown as plain text. With no Merge Order, drop both `####` sub-headings and list the checks straight under `### ✅ QA Steps`; with a Merge Order and no checks, drop `#### Checks`.

Adapt to PR size:
- **Most PRs**: Why + Changes, plus QA only when a reviewer has a manual check to run before merge (see QA quality).
- **Large PRs**: use the large-PR house style below (badges, emoji sections, callouts, tables, mermaid) when each piece earns its space.
- **Risk or open questions**: add a Risk line only when the diff changes a migration, a public API or a default; otherwise omit.
- **Reproduction**: skip when QA steps already cover it. Only add as a separate section when repro steps are complex and distinct from QA.

### Writing style

Follow the persona in the user's CLAUDE.md if it defines one; either way: direct, evidence-first, no filler. Write like a human engineer, not an AI. The #1 rule: if it sounds like AI wrote it, rewrite it.

Humor is welcome when it fits naturally - a witty commit reference, a self-deprecating note about a gnarly fix, a short quip in the Why section. Never forced, never unprofessional. If you have to try to be funny, skip it.

**Sentence rules:**
- Short sentences. Max ~15 words. Fragments OK.
- Imperative mood - "Fix N+1 query" not "Fixed" or "Fixes"
- One fact per bullet. If a bullet needs two sentences, split it.
- Be specific: "Fix N+1 query in add_items loop" not "Optimize database performance"
- Every number in Why (and event counts in Related Issues) must appear in the diff, commits, the JIRA ticket or a linked Sentry issue. With no source, leave the number out; an invented figure is WRONG.

**Kill these (AI tells):**
- "This PR introduces/ensures/implements/adds support for". Just state what changed.
- Parenthetical asides like "(this is context)". If it matters, say it directly. If not, cut it.
- "Additionally", "Furthermore", "Moreover". Start with the verb.
- Corporate words: "leverage", "utilize", "robust", "comprehensive", "streamline", "facilitate"
- Needless bold. Bold section headers, not random words mid-sentence.
- Passive voice when active works. "the query was optimized" → "optimize the query"
- Em dashes and dashes as sentence joiners. Use periods. Two short sentences beat one long dashed sentence.
- Parentheses. Rewrite as a separate sentence or drop entirely.

**No private details - the PR is visible to the whole org and sometimes beyond:**
- Customer org IDs, org/customer names, customer domains or emails, user IDs, request IDs from customer traffic → describe generically ("a large customer org", "one tenant's domain").
- Local branch names, local paths, your machine's setup → omit; only the PR's own branch and repo paths belong.

**When bold IS right:**
- Section headers (`### Why`)
- Bold lead-ins with colon (`**Root Cause:**`, `**Fork-safe cleanup:** explicitly close...`) - for key labels in prose sections
- Never bold for emphasis mid-sentence

### Visual formatting

PR descriptions should look clean on GitHub:

**Always use:**
- Code snippets with language tags (` ```python `, ` ```bash `) for commands, config, code patterns
- `- [ ]` checkboxes for QA items. A QA line without `[ ]` is WRONG.
- GitHub permalinks for code/file references. Link to the specific commit on the branch, not a line that will drift: `[file.py:42](https://github.com/org/repo/blob/<commit-sha>/path/to/file.py#L42)`

**Use when they earn their space (large/complex PRs):**
- `> [!NOTE]` / `> [!TIP]` / `> [!CAUTION]` callout blocks for important context, at most 2 sentences each
- `<details><summary>Click to expand</summary>...</details>` for long output, benchmarks, logs
- Tables for structured comparisons (before/after, benchmarks, field mappings)
- Mermaid diagrams for architecture or flow changes

**PR references:** every mention of a PR, each time, is its bare full URL: `https://github.com/acme/billing-api/pull/2965`. GitHub renders it as a short reference with a live status icon. `#2965`, `acme/billing-api#2965`, `PR 2965` or `billing-api 2965` written by hand is WRONG: a bare number links to the wrong repo or to nothing.

**Never:**
- Walls of text. Max 3 sentences per block, then break into bullets.
- A one-commit fix with badges and diagrams. Keep it proportional.

### QA quality

**Include QA only when a reviewer can do something before merge** - hit an endpoint, click a UI flow, run a migration against a copy. Pure refactors, test-only, CI, docs and config-only PRs get no checks; a padded QA list is WRONG. A merge prerequisite still gets its QA section, whatever the PR type.

**A PR that needs another PR merged or deployed first** opens its QA Steps with a `#### Merge Order` sub-heading, one checkbox per prerequisite: `- [ ] https://github.com/acme/billing-api/pull/2965 is merged and deployed`. Each line is the link plus at most 8 words; why the order matters belongs in Changes. Find each sibling PR with `gh search prs '"<KEY>"' --owner <org>`, and use a branch name only when no PR exists yet. A PR that merges after this one is not a prerequisite: it goes under Related Issues. The remaining checks follow under `#### Checks`. A body with a Merge Order opens with the template's `[!CAUTION]` banner, word for word, so the warning reads the same on every PR and sits above the fold.

Each QA item names a concrete action + expected result. "Verify it works" is NOT a QA item. Never include running tests as a QA step - tests are covered by CI. Never include post-deploy items ("watch Sentry after release", "monitor error rate") - those aren't reviewer actions.

### Bullet granularity

Commits set the upper bound on Changes bullets, not the target: 3 commits = at most ~3 bullets, never 8 expanding every file touched. The diff shows file-level details; bullets tell the story.

Skip a bullet the commit subject already says in full, and skip petty changes: tests for the change above, a docs or `CLAUDE.md` line, a rename, an import, a comment. Keep a test bullet only when the test pins a behavior the code bullets don't name.

### House style - focused PRs (most PRs: a fix, a hardening, a feature slice)

- **Why leads with the cause and a hard number.** When the cause differs from the symptom, open with the one-line `**Root Cause:**` naming the mechanism and the limit or error: "CSV export runs inside the request and hits the 30-second gateway timeout." Then 1-2 sentences sizing it with real figures - counts, ratios, worst case: "Exports stream ~4,000 rows a second. Anything over ~120k rows fails; the largest tenant has 2.1M." Numbers beat adjectives.
- **Each Changes bullet is one sentence: verb → mechanism → visible effect.** "Move CSV export to a background job that emails a link, so 2M-row exports finish." Identifiers in backticks. A tracked-issue reference is the one allowed second sentence: `Fixes [ISSUE-ID](url).`
- **Related Issues say how each one relates,** not just that it exists. Group by source with bold sub-heads (**Sentry issues:**, **JIRA:**, **GitHub:**); each item is link - impact (event count) - where (function/endpoint) - symptom. Name the relation: same problem with a different fix, related but not covered here, or "Supersedes https://github.com/acme/billing-api/pull/2965. That one retries; this one removes the cause."
- **QA always covers the triggering input and the behavior that must stay unchanged:** "Export a 2M-row report. A link arrives and there is no 504." and "Export a 50-row report. The file matches the old output." Add a step per variant surface - another view, mode or entry point - when the change reaches it.

### House style - large PRs (new scripts, pipelines, migrations, performance work)

- **Headline metrics as badges** under the title when a number deserves the headline: `![speedup](https://img.shields.io/badge/speedup-21x-brightgreen)`.
- **Emoji h3 sections, `---` between them:** 📑 Ticket, 🚀 Overview, 📖 Description, 🔄 Pipeline, 🔧 Features, 📝 Usage, 📊 Performance - only the ones that earn their space.
- **Overview** is one sentence with the headline number in backticks, then `> [!NOTE]` with the before → after in production terms ("nightly backfill: 9 hours → 25 minutes").
- **Description** states the strategy in one sentence, then numbered steps with bold lead-ins. Side changes get one line each with their commit SHA.
- **Limitations** get a `> [!CAUTION]` one-liner plus a `<details>` block holding a `Field | Reason` table of what's not covered and why.
- **Flow** is a mermaid flowchart with one subgraph per stage, soft fills, no yellow.
- **Usage** is one bash block with one commented command per mode; operational caveats go in `> [!TIP]`.
- **Performance** is an `Instance | Size | Before | After | Speedup` table (speedup in bold), plus how it was measured and a link to the baseline run.

Public example of the plain Why/Changes voice: https://github.com/openai/codex/pull/31837 - verb-led bullets, zero filler.

### Before/after example

**Bad (AI-generated):**
```
## Overview

This PR introduces comprehensive improvements to the upload flow by ensuring
that file storage is properly delegated to the archive service. Additionally,
it implements robust error handling for the S3 copy operation, which was previously
not handled (causing silent failures in production). The changes also update the
related test suite to cover the new edge cases.
```

**Good (human):**
```
### Why

`copy_upload_to_archive` silently swallowed S3 copy failures.
Uploads succeeded but files never reached the archive.

### Changes

- Add retry + error propagation to `copy_upload_to_archive`
- Raise `ArchiveCopyError` on exhausted retries instead of logging and continuing
```

### Self-check (run before presenting)

Re-read the body one last time. For each sentence ask: "Would a senior engineer write this, or does it sound like AI?" Rewrite anything that fails. Specifically check:
- Any sentence starting with "This PR"
- Any parenthetical aside
- Any bold that isn't a section header or lead-in
- Any sentence over ~15 words

### Completion contract

The PR body is NOT done until:
1. **Why** section exists with 1-2 sentences plus the optional one-line Root Cause (not a restated diff) - in the large-PR shape, 🚀 Overview fills this role
2. **Changes** has verb-led bullets (not prose paragraphs), collapsed in `<details>` when long (see the template); Related Issues, when present, is always collapsed - in the large-PR shape, 📖 Description's numbered steps fill this role
3. **✅ QA Steps**, when present, has `- [ ]` checkboxes with concrete pre-merge actions; absent when there's no manual check (see QA quality). Every merge prerequisite sits under `#### Merge Order` as its own checkbox, and the body opens with the merge-order `[!CAUTION]` banner
4. Zero sentences start with "This PR introduces/ensures/implements"
5. Zero parenthetical asides
6. No walls of text (max 3 sentences per block)
7. Bullet spacing: blank lines between bullets when each has substantial text; no blank lines for short one-liners
8. Zero private details - no customer org IDs/names/domains, user IDs, or local branch names/paths
9. Title under 70 chars, Title Case, `<TICKET-ID>: ` prefix when the branch has one
10. The reply shows the title, the full body as direct text, and the BODY_FILE path
11. UI text, messages, values, error names, routes and sizes in backticks, never in quotes; every ticket key in the body is a link (`[PROJ-123](<JIRA_URL>/browse/PROJ-123)`)
12. A `> [!IMPORTANT]` callout only when an existing caller must change something or will start getting an error: it says who and how often, from the ticket or logs, never a guess. Any other behavior change is a Changes bullet. At most one callout per body besides the merge-order `[!CAUTION]` banner, of any type (`[!NOTE]`, `[!IMPORTANT]`, `[!TIP]`), at most 2 sentences: the detail behind it goes in Changes. A behavior change with a few distinct inputs may show them as an `Input | Before | After` table instead of bullets
13. Every PR mention is its bare full URL (see PR references); zero `#N`, `owner/repo#N` or `<repo> N` shorthand

## Step 2b - Humanize (only with --humanize)

After generating the PR body, invoke the `/humanize` skill on the body text (pass `--concise` through when nicepr got `--concise`). This strips any remaining AI patterns (rule-of-three lists, contrast framing, self-narration, synonym cycling) that slipped through the writing rules. The humanized version replaces the original body before presenting.

## Step 3 - Present for Review

**Save the body to a per-repo, per-branch file.** Steps 4 and 5 post this exact file, so what the user approves is what reaches GitHub. The name carries both because parallel sessions would overwrite a shared path, and one ticket's branch name often exists in several repos. Record `BODY_FILE` as a literal alongside the Step 0 values:
```bash
BODY_FILE=/tmp/pr-body-<repo name from ORG_REPO>-<branch, with / replaced by ->.md
cat <<'EOF' > "$BODY_FILE"
<body>
EOF
```
After every edit the user requests, re-save the file before showing the new preview - posting a body that differs from the last preview is WRONG.

**Display:** Output the title and body as **direct text** in your response. Do NOT wrap in a code fence - the body contains inner code blocks that would break nesting. Do NOT use the Read tool for display (Read output collapses in the UI and the user won't see it). `BODY_FILE` is the fallback the user can `cat` if output is collapsed.

Show the title separately above the body. Ask: "Look good? Edit anything?"

Wait for user feedback before proceeding - except with `--yes`, which shows the preview and goes straight on (to Step 4 with `--create`, to Step 5's edit with `--update`, else the run ends there). Only a calling skill whose invocation is the user's word passes `--yes`. Without `--create`/`--draft`, the run ends at the approved preview - "looks good" approves the text, it does NOT ask for a PR, unless the user then explicitly says to create it.

**Hard rules for preview:**
- QA items MUST use `- [ ]` checkbox syntax. A QA item without `- [ ]` is WRONG. Self-check before showing.
- When present, the QA section MUST be a `###` heading (`### ✅ QA Steps`), not inline or unstyled.
- The COMPLETE body must be shown every time the user asks to see it. Never show partial.
- Do NOT use the Read tool or `cat` via Bash to display the body. Output it as direct text.

## Step 4 - Create PR (only with --create / --draft, or when the user explicitly says to create the PR)

Creating a PR because the preview was approved, without `--create`/`--draft` or an explicit "create the PR", is WRONG.

Re-declare the Step 0 values (`BRANCH`, `FORK_REMOTE`, `GH_USER`, `UPSTREAM`, `ORG_REPO`, `BASE`, `HEAD_REF`) and `BODY_FILE` at the top of each command block - they do not survive between Bash calls.

Error if `FORK_REMOTE` is empty. When `FORK_REPO` differs from `ORG_REPO`, never push to `$UPSTREAM` (the org's repo), whatever its remote is named; in your own non-fork repo (Step 0b rule 4) the two are one remote, and pushing the branch there is the normal flow.

Before pushing, check for merge conflicts with base. Three-argument `merge-tree` prints conflict markers with a leading `+` (`+<<<<<<< .our`), so the pattern allows it:
```bash
git merge-tree $(git merge-base $UPSTREAM/$BASE HEAD) $UPSTREAM/$BASE HEAD | grep -qE '^\+?<<<<<<<'
```
If conflicts found, warn: "Branch has merge conflicts with $BASE. PR will show conflicts." Let user decide whether to proceed; with `--yes`, stop without pushing and report the conflict.

```bash
git push -u $FORK_REMOTE $BRANCH

gh pr create --repo $ORG_REPO --base $BASE --head "$HEAD_REF" \
  --title "<title>" --body-file "$BODY_FILE"
```

`--draft` implies `--create`. If `--draft`: add `--draft`. If `--reviewers`: add `--reviewer <teams-or-users>`.

**Merge guard.** A body with a `#### Merge Order` gets the repo's do-not-merge label, so the merge button carries a warning and an unchecked box is not the only guard. List the repo's labels on their own, so a failed call is not mistaken for a missing label:
```bash
gh api "repos/$ORG_REPO/labels?per_page=100" --paginate --jq '.[].name'
```
Non-zero exit → say the label lookup failed and the PR has no merge guard. Otherwise pick the first name matching `do[ _-]?not[ _-]?merge`, case-insensitive, anywhere in the name (`DO NOT MERGE`, `do-not-merge/hold`). No match → say the repo has no do-not-merge label, so only the checklist guards the order. Never create the label: repo labels are shared settings.

Add `--label "<that name>"` to the `gh pr create` call; the gh write-guard hook passes `gh pr create` flags but blocks `gh pr edit --add-label`. Say in the reply that whoever merges removes the label once every prerequisite is deployed. If create fails on the label alone, rerun it without `--label` and say the PR has no merge guard.

**Default reviewers.** Without `--reviewers` and without `--draft`, read the reviewer list from the local work settings file, and leave yourself out (GitHub refuses a review request from the PR's author):
```bash
jq -r --arg me <GH_USER login> '.reviewers // [] | if type == "string" then split(",") else . end | map(select(type == "string") | gsub("\\s"; "") | select(. != "" and ascii_downcase != ($me | ascii_downcase))) | join(",")' ~/.config/claude-skills/work.json
```
Non-empty output → add `--reviewer <output>` and name the reviewers in the reply. Empty output, or `Could not open file` (no work.json) → no reviewer flag. Any other jq error (the file is not valid JSON) → no reviewer flag, and say in the reply that `work.json` could not be read. A draft gets no default reviewers: they are asked for when the PR is marked ready, outside this skill.

## Step 5 - Update PR (only with --update)

Run Step 0 first (it detects FORK_REMOTE, ORG_REPO, BASE). Re-declare the Step 0 values (`BRANCH`, `FORK_REMOTE`, `ORG_REPO`, `HEAD_REF`) and `BODY_FILE` at the top of each command block - they do not survive between Bash calls. `HEAD_REF` matters here: with `--repo`, a PR from your fork is found only as `<login>:<branch>`, and a PR from a branch of the repo itself only as the bare branch.

```bash
gh pr view "$HEAD_REF" --repo $ORG_REPO --json number,title,body,url,labels
```

If no PR found, error out. Check for unpushed commits with `git log $FORK_REMOTE/$BRANCH..HEAD --oneline`; non-empty output → push them:

```bash
git push $FORK_REMOTE HEAD:refs/heads/$BRANCH
```

`HEAD`, not the local `$BRANCH` ref: in a detached worktree (`--branch`) that ref is the user's own, possibly stale, branch. Then run Steps 1-3. Treat existing description as baseline - preserve manual edits, merge new changes in. Save the new body with the Step 3 save block, write the old PR body to `${BODY_FILE%.md}.old.md`, show the diff with `git diff --no-index "${BODY_FILE%.md}.old.md" "$BODY_FILE"`, and confirm before updating unless `--yes`.

```bash
gh pr edit "$HEAD_REF" --repo $ORG_REPO --title "<new-title>" --body-file "$BODY_FILE"
```

A new body with a `#### Merge Order` on a PR that lacks the Step 4 label: the write-guard hook blocks `--add-label`, so give the user the command to run, `! gh pr edit <PR URL> --add-label "<that name>"`. Never remove the label: only a person can know every prerequisite is deployed.

## Guard Rails

- **Preview first.** Always show title + body before creating. Never auto-create.
- **Never push to upstream (the org's repo).** Always push to the fork remote, found by its URL's owner, even when it is named `origin`. The one exception is your own repo that is not a fork, where the fork remote is the upstream (Step 0b rule 4).
- **Never force push.** If push fails, show error and ask.
- These two hold by instruction only: `Bash(git push:*)` matches `--force` and any remote. A settings deny rule for `git push*--force*` and `git push* -f*` is the backstop for force pushes.
- **No empty PRs.** If no commits ahead of base, error out.
- **JIRA link format.** Always `<JIRA_URL>/browse/<ID>`, where `JIRA_URL` is the `jiraBaseUrl` the `/jira` skill resolves in its Setup - never a guessed or hardcoded site.
- **QA items always use checkboxes** (the section itself is conditional - see QA quality). Every QA item uses `- [ ]`. A QA line starting with `- ` without `[ ]` is WRONG - the whole point is a clickable checklist on GitHub. Self-check: scan the QA section for bare `- ` before presenting.
- **No nested code fences in preview.** Output the body as direct text. Never wrap the body in a ```markdown fence when it contains inner code blocks - the inner ``` closes the outer fence and corrupts everything after it.
