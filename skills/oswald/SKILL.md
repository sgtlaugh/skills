---
name: oswald
description: Sweep your active Jira sprint so each ticket says what its PRs say - add the teammates who reviewed your PRs to Code Reviewers (and you to theirs), move your Code Review tickets with a PR merged and none open to Product Review, and to Done only when it is proven shipped and working (the deploy checked by script against GitHub Actions, Sentry or log image tags, every acceptance criterion backed by code, logs or data, upheld by /darkmoon) for work an engineer can prove and a product owner could not judge better. Lists the rest once each by why (not finished, unverified with off-VPN named up front, waiting for deploy, for a product owner), and your PRs that need you with /siegmeyer and /firelink commands. Shows the plan first; --apply makes the writes, --note adds the Done evidence as a comment, undo.py takes a run back.
allowed-tools: Read, Write, Grep, Glob, Skill, Agent, Bash(python3 ~/.claude/skills/oswald/gather.py:*), Bash(python3 ~/.claude/skills/oswald/deploy.py:*), Bash(python3 ~/.claude/skills/oswald/plan.py:*), Bash(python3 ~/.claude/skills/oswald/apply.py:*), Bash(python3 ~/.claude/skills/oswald/report.py:*), Bash(date:*)
argument-hint: "[--apply] [--note]"
---

# /oswald - settle the sprint's record

Oswald of Carim, the pardoner, keeps the ledger of every soul's account and settles it. This skill settles your sprint: each ticket's status and Code Reviewers end up saying what its PRs and reviews already say, and a ticket reaches Done only on proof.

```
/oswald                  # gather, check, and show the plan - no Jira writes
/oswald --apply          # ... and make the Jira writes the plan lists
/oswald --apply --note   # ... and add the Done evidence as a comment on each ticket moved to Done
```

## Prerequisites

- `/jira`'s credentials file (`jiraBaseUrl`, `jiraEmail`, `jiraApiToken`) and `jira.board` (your sprint board's id) in `~/.config/claude-skills/work.json`. Optional there: `jira.statuses` (`code_review`, `product_review`, `done`; defaults `Code Review` or `/ludleth`'s `jira.review_status`, `Product Review`, `Done`), `org` (the GitHub org, when the services catalog has no GitHub org row), `jira.code_reviewers_field` (default `Code Reviewers`), `jira.people` (`{"<github login>": "<jira account id>"}`, a pair oswald cannot learn).
- `gh auth status` passes; `$WORKSPACE` holds your clones; `/darkmoon` and the log search skill `services.md` names for the Done check.
- The services catalog (`~/.config/claude-skills/services.md`) names the GitHub org and where each repo's deployed SHA comes from: a `Repo` / `Production deploy workflow` table row (a successful run on the default branch is in production), the Services table's `Sentry project(s)` for a repo (its latest production release, read with the credentials file's `sentryAuthToken` and `sentryOrg`), and its `Log service` (the production image tags `<log service>-*-k8s` ran in the last 30 minutes, through the Global rows `Log search URL`, `Log search PPL login` and `VPN probe`).

## The run

Each run lives in `~/.local/state/oswald/runs/<YYYYMMDD-HHMM>/` (state, not a cache: undo needs it after a power cut).

### Step 1 - Gather

`python3 ~/.claude/skills/oswald/gather.py <run>`: you, the board's one active sprint, every ticket in it with its Code Reviewers, each ticket's PRs (Jira's development panel plus a GitHub search for the key, kept when the key stands in the PR's title or branch), who reviewed each PR, and each open PR's review decision, checks and mergeability. Your teammates are the sprint's assignees; their GitHub logins are learned from who (bots aside) authored most of the PRs on their own tickets; a tie stays unpaired. A PR in a repo you cannot read is listed and left out. A gather error (no board, two active sprints, no Code Reviewers field) is shown and the run stops.

### Step 2 - Deploy check

`python3 ~/.claude/skills/oswald/deploy.py <run>` checks every ticket that could reach Done (yours, in Code Review or Product Review, with at least one PR merged and none open): each merged PR's merge commit against the repo's deployed SHAs from the first catalog source that answers, through GitHub's compare. A ticket is `deployed`, `not_deployed`, or `unverified` when no source answered (off VPN, or a repo with no source in the catalog), with why. It writes `deploy.json` and prints its counts and which tickets the VPN blocked; show both lines.

### Step 3 - The Done check

`python3 ~/.claude/skills/oswald/plan.py <run> --candidates` names the candidates `deploy.py` found deployed; only those need an agent. None -> skip to Step 4. Otherwise spawn one `general-purpose` Agent per ticket, in one message, with this brief verbatim plus the ticket key, the run dir, the ticket's PRs from `facts.json` and its `prs` from `deploy.json`:

> **Done check brief**
>
> Decide whether this Jira ticket is done in a way an engineer can prove. Read-only: never write to Jira or GitHub, never check out a branch in `$WORKSPACE`; read code with `git show`, `git log`, `git merge-base`, or a worktree under the run dir.
> 1. **Kind.** Read the ticket (`/jira <KEY>`: description, acceptance criteria, comments). It is ENGINEER-PROVABLE when its outcome is backend behaviour (an API, a worker, data, performance) or a bug fix with an observable symptom (a Sentry issue, an error in the logs, a wrong value in data). It is PRODUCT when the outcome is a product judgment: UX or visuals, copy, a new feature the product owner accepts, or anything whose criteria ask the product owner to confirm. A user-facing bug is PRODUCT when a product owner can check every acceptance criterion by using the product; one criterion only an engineer can see (a Sentry issue, logs, data) keeps it ENGINEER-PROVABLE, and a criterion about tests (a regression test added) counts for neither. PRODUCT -> verdict `po`, stop.
> 2. **Deployed.** Already proven: the deploy facts below give each merged PR's deployed SHA and where it was read. Read code at those SHAs (`git show <sha>:<path>` in `$WORKSPACE/<repo>`, or `gh api repos/<org>/<repo>/contents/<path>?ref=<sha>`); do not check the deploy again.
> 3. **Evidence.** For each acceptance criterion (or, with none written, the ticket's stated problem), show evidence that it holds in production: the code at the deployed SHA (file:line), logs through the log search skill `services.md` names (an error gone since the deploy, with the query and counts before and after), a data query showing the expected records, or a Sentry issue with no events since the release. A criterion the evidence shows failing -> verdict `not_met`, naming it and what fails. A criterion with no evidence -> verdict `po`, naming it.
> 4. **Report** as JSON: `{"verdict": "done" | "po" | "not_met", "kind": "engineer" | "product", "why": "<one line>", "evidence": ["<one line each, with its link or query>"], "claims": ["<one line each: the facts the verdict rests on>"]}`. The claims hold one line per criterion's evidence.

Then run `/darkmoon --claims` on each `done` verdict's claims. Any claim Refuted, Weak or Can't-determine turns that verdict into `po`, with the claim as the why. Write the verdicts to `<run>/done-check.json`, for example `{"OWL-12": {"verdict": "po", "why": "criterion 2 has no evidence", "evidence": []}}`. A `done` verdict also carries `note`, the Markdown comment `--note` posts; `plan.py` runs `~/.claude/skills/humanize/voice-gate.sh` on it, and a note the gate rejects is not posted (the report shows its violations).

### Step 4 - Plan

`python3 ~/.claude/skills/oswald/plan.py <run>` writes `plan.json` from the facts, `deploy.json` and the verdicts. A ticket's verdict is `deploy.py`'s state unless it was deployed, then the Done check's (`po` when none came back):
- **R1** your ticket: a teammate who reviewed any of its PRs joins Code Reviewers (never a bot, Copilot or the PR's author; a reviewer with no Jira pair is listed).
- **R2** your ticket in Code Review with a PR merged and none open: Done on `done`, no move on `not_met` (listed as Not finished, yours), else Product Review with why it is not Done.
- **R3** your ticket in Product Review: Done on `done`, else listed once by why: Not finished (`not_met`), Waiting for deploy (`not_deployed`), Unverified (`unverified`) or For a product owner (`po`).
- **R4** a teammate's ticket where you reviewed a PR: you join its Code Reviewers.
- **Needs you:** your open PRs with changes requested, failing checks or a conflict, each with its `/siegmeyer <PR-URL>`; when two or more need you, the report adds one `/firelink` line for all of them.

### Step 5 - Apply (`--apply` only)

Without `--apply`, skip to Step 6: no Jira writes. With it, `python3 ~/.claude/skills/oswald/apply.py <run> --apply` (add `--note` when given); `apply.py` refuses to write without its own `--apply`, so a plan-only run cannot write by a slip. Each write reads the ticket again first and skips what is already true or what moved since the plan; Code Reviewers grow by an `update` add, never a `fields` PUT; a move to Done takes the direct transition, else goes through Product Review. Every write goes into `changes.json`, each action's outcome into `results.json`, and the new GitHub-to-Jira pairs the plan used into the local `people.json`.

### Step 6 - Report

Show `python3 ~/.claude/skills/oswald/report.py <run>` raw: the sprint, an Off VPN line naming the tickets the VPN kept from a deploy check, then Moved to Done (its evidence as bullets under the table, and whether its `--note` comment passed the voice gate or was posted), Moved to Product Review (why not Done), Not finished (yours), Code Reviewers added (yours and on teammates' tickets), For a product owner (what is missing), Unverified, Waiting for deploy, Needs you (the `/siegmeyer` commands and one `/firelink` line), and People and setup (new pairs, reviewers or teammates with no pair, repos with no deploy source). Before `--apply` it says the writes are planned only; after, each row says what happened, and the undo command closes it.

## Undo

`python3 ~/.claude/skills/oswald/undo.py <run> [KEY ...]` reverts a run newest first: removes the Code Reviewers it added (anyone added since stays), deletes its `--note` comments, and walks each status move back where the workflow has a transition. A ticket someone moved since, or a move with no way back, is named for you.

## Completion contract

A run is complete only when:
1. `gather.py` succeeded and its counts line is shown.
2. `deploy.py` wrote `deploy.json` and its lines are shown.
3. Every deployed candidate got a Done check verdict, and every `done` verdict was put to `/darkmoon --claims` (state any that could not run; a verdict that did not finish is `po`).
4. `plan.py` wrote the plan, and with `--apply`, `apply.py` ran and its per-ticket lines are shown.
5. The report is shown raw.

## Guard rails

- **Writes only with `--apply`**, and only these: a ticket's Code Reviewers (add, never replace) and its status (Code Review -> Product Review or Done, Product Review -> Done), on your tickets; you as Code Reviewer on a teammate's. `--note` is the word for its Done comments and posts nothing else. The `--apply` invocation is your yes for these writes, as `/ludleth --pr` is for its claim.
- **Done only on proof:** engineer-provable work, deployed by `deploy.py`'s check, every criterion with evidence, darkmoon upholding it. Anything less stays out of Done, listed by why, never moved on a guess.
- **Never guesses a person:** a login pairs with a teammate only when it authored most of the PRs on their tickets (bots never count); a tie, or a login another teammate already holds, stays unpaired until `jira.people` settles it.
- **Instruction-enforced for the agents:** the Done check brief forbids writes, but an agent's Bash could still call `curl` or `gh`; a `deny` rule on Jira and GitHub write calls in your settings is the hard backstop.
