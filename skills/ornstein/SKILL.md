---
name: ornstein
description: Check every pending review under your account before you submit it - gough's drafts first. Scans the open PRs holding your pending review, dumps each one, hands them to agents that judge every pending comment at the PR's head (correct, fresh, not a duplicate, no drift from your earlier reviews, its fix proven), verifies the load-bearing claims with /darkmoon, rewrites what stays in your voice through your voice gate, can add gough's held nits, then applies the fixes to your pending reviews (invisible to authors until you submit) and writes the submit script for you to run. Ends with the PRs grouped by verdict (approve, comment, request changes, held), what happened to gough's comments on each and whether the edits landed. Never submits; undo.py puts a round back.
allowed-tools: Read, Write, Edit, Grep, Glob, Skill, Agent, Bash(python3 ~/.claude/skills/ornstein/scan.py:*), Bash(python3 ~/.claude/skills/ornstein/dump.py:*), Bash(python3 ~/.claude/skills/ornstein/gen.py:*), Bash(python3 ~/.claude/skills/ornstein/report.py:*), Bash(python3 ~/.claude/skills/ornstein/verify.py:*), Bash(python3 ~/.claude/skills/ornstein/undo.py:*), Bash(bash ~/.cache/ornstein:*), Bash(bash ~/.claude/skills/humanize/voice-gate.sh:*), Bash(mkdir:*), Bash(date:*), Bash(printenv WORKSPACE), Bash(ls:*), Bash(cd:*)
argument-hint: "[<PR-URL|owner/repo#N>...] [--all] [--known <file>]"
---

# /ornstein - the last check before your review goes out

Dragonslayer Ornstein, captain of the Four Knights, held the last gate before the Lord's hall. Gough, his fellow knight, drafts reviews from afar; ornstein checks every pending comment at the PR's head, keeps only what holds, in your voice, and leaves the review ready for you to submit.

```
/ornstein                      # every open PR holding your pending review that is NEW (not yet checked)
/ornstein --all                # NEW and EDITED (already fixed once) alike
/ornstein owner/repo#N ...     # only these PRs
/ornstein --known <file>       # the checked-review ids file (default ~/.cache/ornstein/known-ids.txt)
```

## Prerequisites

- `gh auth status` passes; `$WORKSPACE` holds your clones (agents read code there and fetch PR heads into worktrees).
- `/darkmoon` (with the `darkmoon-skeptic` agent) and `humanize`'s `voice-gate.sh`, `references/github-voice.md`.
- Optional: `~/.config/claude-skills/voice.md` (your voice examples), `~/.config/claude-skills/services.md` (per-repo test commands and constraints), gough's state (`$GOUGH_STATE`, default `~/.local/state/gough`) for the PRs gough drafted on and their held nits.

## The round

Each run is a round in `~/.cache/ornstein/r<YYYYMMDD-HHMM>/` (never `/tmp`, which gets wiped). Run the helpers from inside it; every path below is relative to the round unless absolute.

### Phase 0 - Scan

`python3 ~/.claude/skills/ornstein/scan.py --known <known-ids> --json scan.json`. One line per open PR holding your pending review: **NEW** needs the full check; **EDITED** is a review you already fixed (its id is in the known-ids file, no gough notes left). Default scope is every NEW row; `--all` adds EDITED; PR arguments narrow to those, each normalized to `owner/repo#N` first (a URL `https://github.com/o/r/pull/N` is `o/r#N`). Show any `ERROR` line the scan printed on stderr: that PR was not checked. Nothing in scope -> report that and stop.

### Phase 1 - Dump

For each PR in scope, `python3 ~/.claude/skills/ornstein/dump.py owner/repo#N` writes `owner_repo-N.txt`: the PR, commits, every review and submitted comment with ids and reply chains, issue comments, your PENDING review with its comments, and `##### GOUGH` (gough's recommendation and held nits with their full finding text) when gough drafted it.

### Phase 2 - Agents judge each pending comment

Spawn `general-purpose` Agents in one message: one agent per new PR or PR with a security or data-loss claim, or up to three re-reviews with small deltas per agent. Each prompt is: the round's absolute path, its PR list, and the **Agent brief** below, verbatim. Agents write their reports to `reports/` and their drafts to `drafts/`; wait for all of them.

> **Agent brief**
>
> You verify PENDING (unsubmitted) GitHub review comments that sit under the user's account, most drafted by an automated reviewer, gough. For each PR assigned to you, read its dump `<round>/owner_repo-N.txt` first.
>
> **Hard rules**
> - GitHub is read-only for you: never post, submit, edit, resolve, rerun or delete anything (no `gh api -X POST/PATCH/PUT/DELETE`, no GraphQL mutation, no `gh pr review`).
> - Never use the em dash character. Never copy a secret into a draft or report; name it instead.
> - Read code with `git show <ref>:<path>`, `git diff` or a `git worktree add` under `<round>/wt/`; never check out a branch in the user's clones under `$WORKSPACE`. Fetch `pull/<N>/head` and the base branch; review the PR's whole diff against its merge base.
> - Before running anything in a repo, read its `CLAUDE.md` and its row in `~/.config/claude-skills/services.md`; never run a suite either marks as resetting a shared local database. An experiment that can write large files runs in a throwaway container on a size-capped tmpfs (`docker run --rm --memory 4g --tmpfs /tmp:size=3g ...`); `--memory` alone does not cap disk.
>
> **Per PR**
> 1. **Freshness.** A pending review on a commit other than the PR head is outdated: check each comment at HEAD; the review must be rebuilt at head, so give every comment you keep or rewrite its path and RIGHT-side line at the head SHA, inside the PR's diff hunks there.
> 2. **Each pending comment:** factually correct at head (prove it with file:line or a command)? A duplicate of another reviewer's comment (people, Copilot) or of another pending one? A contradiction with another pending comment? **Drift from the user's own earlier submitted reviews** on this PR: re-raising what the user conceded, what the author answered convincingly, or the opposite of the user's position? Worth posting, or noise?
>    - gough notes (a `> **gough**` box, "delete this comment before you submit", `<!-- gough-note -->`) are always deleted.
>    - A comment boxed by gough as unverified, held or left out: verify it like any claim; one that holds is rewritten as a plain comment with nothing of its box, one that does not is deleted. A comment marked as failing the voice gate is rewritten or deleted.
>    - **A repeat of the user's own earlier point** on this PR never goes out as a second top-level comment. Still unaddressed at head: a short reply on the user's existing thread with what still happens (NEW reply item). Addressed or answered: delete.
> 3. **The user's earlier threads:** addressed at head? Check in code, not by a "fixed" reply. Still open at head with no author reply: a NEW reply item saying what still happens (give the thread's first comment id). Addressed, or the author answered: no reply.
> 4. **Action per comment:** KEEP, REWRITE (new body) or DELETE, with the reason. Add a NEW comment only for a real, verified problem.
>    - **The remedy gets the same proof as the problem.** Every suggestion block, proposed fix or "can we X?" in what you keep, rewrite or add is run, or traced through every caller, branch and input it touches, and confirmed to fix the problem without breaking anything else. A remedy you cannot verify becomes a question that states the verified problem and offers no fix.
>    - **Every premise is checked against history.** A claim that a flag, config, dependency or behaviour exists or still applies is checked at the base branch with `git log` on its definition, plus the linked ticket or commit. A removed or superseded premise makes the comment wrong.
>    - **Incidental details count:** every aside (a default, a version, a tag name, what another module does) is checked, or removed.
>    - **"In principle" is not verified:** what you could not run or trace end to end does not go out as a concrete ask; run it or make it a question.
> 5. **Gough's held nits** (`HELD NITS` in the dump): a nit becomes a NEW comment only when it is verified at head, sits on a RIGHT line inside the diff, nobody raised it, and fixing it is cheap; it opens with `**Minor nit:**`. At most two per PR; drop the rest and say so.
> 6. **Drafts**, one file each in `<round>/drafts/owner_repo-N/`: `<pending comment id>.md` (a rewrite), `new-<k>.md` (a NEW comment, with its path:line), `reply-<thread's first comment id>.md` (a reply). No review body: the fix script resets it to gough's marker (or empties it), so anything the author must see goes inline or in a reply; a real point in the pending body moves inline.
>    - **The user's voice:** follow `~/.claude/skills/humanize/references/github-voice.md` and match the moves in `~/.config/claude-skills/voice.md` (never its topics). A comment is a lead under 200 characters of prose and at most 3 sentences, the problem and what to change or ask the way a colleague says it; more evidence than the lead holds goes after it in one `<details><summary>Evidence</summary>` block, facts only, as bullets, under 600 characters; only a suggestion or code block may follow that block. A reply is under 200 characters and 2 sentences.
>    - Every identifier, variable, expression (`N-1`, `N >= 2`) and literal goes in backticks. Links sit on the words they back, permalinks pinned to the head SHA (or the cited repo's commit SHA), another repo's PR as its full `https://github.com/...` URL, suggestion blocks of 3 lines or fewer.
>    - Run `bash ~/.claude/skills/humanize/voice-gate.sh --max-chars 200 --max-sentences 3 --evidence-max 600 <file>` on a comment (`--max-chars 200 --max-sentences 2` on a reply) until it prints `voice-gate: clean`.
> 7. **Verdict:** APPROVE (nothing blocking left; nits and questions may stay), COMMENT (questions or non-blocking fixes the author should see first), REQUEST_CHANGES (a verified correctness, security or data-loss problem), or HOLD (something load-bearing you could not verify, a stale thread you cannot judge, or a call that is the user's). Note CI (caused by the PR or not, from its logs), conflicts and deploy risks.
>
> **Report**, saved to `<round>/reports/<your PRs>.md` before you reply, per PR: the head SHA and whether the pending review is on it; the user's earlier threads with their status and evidence; a table `comment id | node id | one-line claim | correct? | dup/contradiction/drift? | action | evidence | path:RIGHT line at head (when rebuilt)` with a row for EVERY pending comment, gough notes included; new items (draft file, path:line or thread id) and the nits you dropped with why; the verdict with its reason; CI; what you could not verify; and **claims for darkmoon**: every remedy and premise your verdicts rest on, one line each, suggestion blocks quoted verbatim. A report that skips a pending comment is incomplete.
>
> **Earlier rounds:** your earlier submitted comments are in the dump and are the user's position. Earlier rounds' drafts and reports sit in `~/.cache/ornstein/r*/`. When the head moved since the user's last review, review what changed plus whether earlier threads are addressed, unless the PR was rewritten.

### Phase 3 - Darkmoon

Collect every report's "claims for darkmoon" and the problems the verdicts rest on, per PR, and verify them with `/darkmoon --claims <numbered claims>`. A refuted remedy is fixed or turned into a question; a refuted problem drops its comment (DELETE). A Weak or Can't-determine remedy becomes a question; a Weak or Can't-determine problem the verdict rests on makes the PR HOLD. Re-run the voice gate on every draft you change.

### Phase 4 - Plan and scripts

Write `plan.json` (shape in `gen.py`'s docstring): per PR its verdict, a one-line reason, the pending comment ids to delete, `rebuild` when the review is off head (each kept comment then becomes an add with `from` set to its old id), the adds (`nit: true` on a held nit), the reply thread ids. `discard: true` deletes the whole pending review: only for a PR out of your hands (merged or closed meanwhile, your review request withdrawn, or the user said to drop it), never for an approval with nothing to post, which keeps its marker-only review to submit. Re-dump each PR, then `python3 ~/.claude/skills/ornstein/gen.py <round>`: it runs the voice gate on every draft it would post and writes nothing while one fails (fix the draft, or make its comment DELETE, then run it again); then it writes `fix-<round>.sh` (edits the pending reviews one PR at a time under gough's lock for it, stamps the review body and every comment it keeps, rewrites or adds with a hidden `<!-- ornstein:<round> -->` line, submits none), `submit-<round>.sh`, `summary.json` and `crossrefs.txt`. Every draft listed in `crossrefs.txt` cites another PR: recheck its claim at that PR's current head; one that no longer holds is rewritten or becomes DELETE in `plan.json`, and `gen.py` runs again.

### Phase 5 - Apply

Run `bash ~/.cache/ornstein/<round>/fix-<round>.sh` and show its output: each PR's edits land in its own block, so one that fails or waits on gough's lock leaves the rest applied and is named. Then run `python3 ~/.claude/skills/ornstein/verify.py <round>` (with the scan's `--known` file, if one was given): it checks each review (on head, no gough note, no em dash, the stamp and markers only in the body, as many comments as the plan left), records the passing ids, and writes `verify.json` for the report. A pending review is private until it is submitted, so applying changes nothing the author can see.

### Phase 6 - Report

Show `python3 ~/.claude/skills/ornstein/report.py <round>` raw: the PRs grouped as Request changes, Comment, Approve with comments, Approve and Held for you, each row with the PR link, title and author, gough's comments kept / edited / deleted (gough notes apart), what was added, whether the edits landed (Applied), and the reason. Under it, for each held PR the one thing you need to decide, for each failed PR what verify named, then:

```
! bash ~/.cache/ornstein/<round>/submit-<round>.sh     # submits, holding any PR with a newer reply
! python3 ~/.claude/skills/ornstein/undo.py <round>    # only if you want a round's edits taken back
```

## Undo

`undo.py <round> [owner/repo#N ...]` puts each pending review back the way the dump found it, under gough's lock: removes the round's added comments, restores rewritten text and the review body, re-adds deleted comments at their old line. A deleted reply, or a comment whose line left the diff (a rebuilt review), is named for you to add back by hand from the dump.

## Completion contract

A run is complete only when:
1. The scan's NEW/EDITED lines and the scope are shown.
2. Every PR in scope has a report in `reports/` with a row per pending comment.
3. Darkmoon judged the claims, and each verdict's outcome (Phase 3) is applied.
4. `gen.py` ran without error, which means every posted draft passed the voice gate, and every `crossrefs.txt` line was rechecked.
5. The fix script ran and `verify.py` checked every applied review; any skip or FAIL is named.
6. The grouped report is shown raw, with the held PRs' decisions, the failed PRs' reasons and the submit and undo commands.

## Guard rails

- **Never submits.** It edits only your pending reviews, which nobody else sees until you submit, through the generated fix script; the submit script stays yours to run. The main thread is granted its helpers, the round's fix script and the voice gate; the agents' brief forbids any GitHub write, but an agent's Bash could still call `gh`, so that part is instruction-enforced. The hard backstop is a `deny` set in your settings such as `gh api --method*`, `gh api * -X *`, `gh pr review*` and `gh pr comment*`, plus a hook that blocks `mutation` in any `gh api graphql` call.
- **Each pending comment ends KEEP, REWRITE or DELETE with a reason**, and what stays is proven at head; unsure and unprovable becomes a question or a HOLD, never a confident ask.
- **Your voice is gated, not hoped for:** `gen.py` runs `voice-gate.sh` on every draft it would post and writes no script while one fails.
- **Fresh at submit:** the fix script skips a reply whose thread got a person's comment after the dump, and the submit script holds a PR whose thread did after your pending reply (`FORCE=1` overrides).
- **Gough leaves a checked draft alone:** the stamp in the review body marks it as yours, so gough's refresh after a push never rewrites what ornstein kept; `undo.py` restores a round you disagree with.
- **Checked is visible on GitHub:** each comment ornstein kept, rewrote or added ends with the hidden `<!-- ornstein:<round> -->` line, shown in the comment's edit box and never rendered, to the author either. A pending comment without it was added after the round and is unchecked.
