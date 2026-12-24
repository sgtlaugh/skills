---
name: oswald
description: Sweep your active Jira sprint so each ticket says what its PRs say - add the teammates who reviewed your PRs to Code Reviewers (and you to theirs), move your Code Review tickets with a PR merged and none open to Product Review, and to Done only when it is proven shipped and working (deployed to production, every acceptance criterion backed by code, logs or data, upheld by /darkmoon) for work an engineer can prove and a product owner could not judge better. Flags the rest for their product owner, lists your PRs that need you with a /siegmeyer command, and what waits for a deploy. Shows the plan first; --apply makes the writes, --note adds the Done evidence as a comment, undo.py takes a run back.
allowed-tools: Read, Write, Grep, Glob, Skill, Agent, Bash(python3 ~/.claude/skills/oswald/gather.py:*), Bash(python3 ~/.claude/skills/oswald/plan.py:*), Bash(python3 ~/.claude/skills/oswald/apply.py:*), Bash(python3 ~/.claude/skills/oswald/report.py:*), Bash(date:*)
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
- `gh auth status` passes; `$WORKSPACE` holds your clones; the services catalog (`~/.config/claude-skills/services.md`) names the GitHub org and how to read each service's deployed SHA; `/darkmoon`, `/clio` and `/pinakes` for the Done check.

## The run

Each run lives in `~/.local/state/oswald/runs/<YYYYMMDD-HHMM>/` (state, not a cache: undo needs it after a power cut).

### Step 1 - Gather

`python3 ~/.claude/skills/oswald/gather.py <run>`: you, the board's one active sprint, every ticket in it with its Code Reviewers, each ticket's PRs (Jira's development panel plus a GitHub search for the key, kept when the key stands in the PR's title or branch), who reviewed each PR, and each open PR's review decision, checks and mergeability. Your teammates are the sprint's assignees; their GitHub logins are learned from who (bots aside) authored most of the PRs on their own tickets; a tie stays unpaired. A PR in a repo you cannot read is listed and left out. A gather error (no board, two active sprints, no Code Reviewers field) is shown and the run stops.

### Step 2 - The Done check

`python3 ~/.claude/skills/oswald/plan.py <run> --candidates` names your tickets that could reach Done: in Code Review or Product Review with at least one PR merged and none open. None -> skip to Step 3. Otherwise spawn one `general-purpose` Agent per candidate ticket, in one message, with this brief verbatim plus the ticket key, the run dir and the ticket's PRs from `facts.json`:

> **Done check brief**
>
> Decide whether this Jira ticket is done in a way an engineer can prove. Read-only: never write to Jira or GitHub, never check out a branch in `$WORKSPACE`; read code with `git show`, `git log`, `git merge-base`, or a worktree under the run dir.
> 1. **Kind.** Read the ticket (`/jira <KEY>`: description, acceptance criteria, comments). It is ENGINEER-PROVABLE when its outcome is backend behaviour (an API, a worker, data, performance) or a bug fix with an observable symptom (a Sentry issue, an error in the logs, a wrong value in data). It is PRODUCT when the outcome is a product judgment: UX or visuals, copy, a new feature the product owner accepts, or anything whose criteria ask the product owner to confirm. PRODUCT -> verdict `po`, stop.
> 2. **Deployed.** For every merged PR, find the service's deployed production SHA the way the services catalog says (its Sentry release, else the production image tag in the logs through `/clio`), and check the merge commit is an ancestor of it (`git merge-base --is-ancestor <merge sha> <deployed sha>` in the clone). Any PR not deployed -> verdict `not_deployed`, with which and why, stop. No deployed SHA from either source, or no clone to check in -> verdict `po` naming what was missing; never assume a PR is deployed.
> 3. **Evidence.** For each acceptance criterion (or, with none written, the ticket's stated problem), show evidence that it holds in production: the code at the deployed SHA (file:line), logs through `/clio` (an error gone since the deploy, with the query and counts before and after), data through `/pinakes`, or a Sentry issue with no events since the release. A criterion with no evidence -> verdict `po`, naming it.
> 4. **Report** as JSON: `{"verdict": "done" | "po" | "not_deployed", "kind": "engineer" | "product", "why": "<one line>", "evidence": ["<one line each, with its link or query>"], "claims": ["<one line each: the facts the verdict rests on>"]}`. The claims hold one line per merged PR, "`<merge sha>` is an ancestor of deployed `<sha>`, read from `<source>`", and one per criterion's evidence.

Then run `/darkmoon --claims` on each `done` verdict's claims. Any claim Refuted, Weak or Can't-determine turns that verdict into `po`, with the claim as the why. Write the verdicts to `<run>/done-check.json`, for example `{"OWL-12": {"verdict": "po", "why": "criterion 2 has no evidence", "evidence": []}}`.

### Step 3 - Plan

`python3 ~/.claude/skills/oswald/plan.py <run>` writes `plan.json` from the facts and the verdicts:
- **R1** your ticket: a teammate who reviewed any of its PRs joins Code Reviewers (never a bot, Copilot or the PR's author; a reviewer with no Jira pair is listed).
- **R2** your ticket in Code Review with a PR merged and none open: Done on a `done` verdict, else Product Review.
- **R3** your ticket in Product Review: Done on a `done` verdict, Waiting for deploy on `not_deployed`, else flagged for its product owner with what is missing.
- **R4** a teammate's ticket where you reviewed a PR: you join its Code Reviewers.
- **Needs you:** your open PRs with changes requested, failing checks or a conflict, each with its `/siegmeyer <PR-URL>`.
- **Waiting for deploy:** a candidate merged but not deployed (it still moves to Product Review by R2).

### Step 4 - Apply (`--apply` only)

Without `--apply`, skip to Step 5: no Jira writes. With it, `python3 ~/.claude/skills/oswald/apply.py <run> --apply` (add `--note` when given); `apply.py` refuses to write without its own `--apply`, so a plan-only run cannot write by a slip. Each write reads the ticket again first and skips what is already true or what moved since the plan; Code Reviewers grow by an `update` add, never a `fields` PUT; a move to Done takes the direct transition, else goes through Product Review. Every write goes into `changes.json`, each action's outcome into `results.json`, and the new GitHub-to-Jira pairs the plan used into the local `people.json`.

### Step 5 - Report

Show `python3 ~/.claude/skills/oswald/report.py <run>` raw: the sprint, then Moved to Done (with evidence), Moved to Product Review, Code Reviewers added (yours and on teammates' tickets), For a product owner (what is missing), Needs you (the `/siegmeyer` commands), Waiting for deploy, and People (new pairs, reviewers or teammates with no pair). Before `--apply` it says the writes are planned only; after, each row says what happened, and the undo command closes it.

## Undo

`python3 ~/.claude/skills/oswald/undo.py <run> [KEY ...]` reverts a run newest first: removes the Code Reviewers it added (anyone added since stays), deletes its `--note` comments, and walks each status move back where the workflow has a transition. A ticket someone moved since, or a move with no way back, is named for you.

## Completion contract

A run is complete only when:
1. `gather.py` succeeded and its counts line is shown.
2. Every candidate got a Done check verdict, and every `done` verdict was put to `/darkmoon --claims` (state any that could not run; a verdict that did not finish is `po`).
3. `plan.py` wrote the plan, and with `--apply`, `apply.py` ran and its per-ticket lines are shown.
4. The report is shown raw.

## Guard rails

- **Writes only with `--apply`**, and only these: a ticket's Code Reviewers (add, never replace) and its status (Code Review -> Product Review or Done, Product Review -> Done), on your tickets; you as Code Reviewer on a teammate's. `--note` is the word for its Done comments and posts nothing else. The `--apply` invocation is your yes for these writes, as `/ludleth --pr` is for its claim.
- **Done only on proof:** engineer-provable work, deployed, every criterion with evidence, darkmoon upholding it. Anything less is flagged for its product owner, never moved on a guess.
- **Never guesses a person:** a login pairs with a teammate only when it authored most of the PRs on their tickets (bots never count); a tie, or a login another teammate already holds, stays unpaired until `jira.people` settles it.
- **Instruction-enforced for the agents:** the Done check brief forbids writes, but an agent's Bash could still call `curl` or `gh`; a `deny` rule on Jira and GitHub write calls in your settings is the hard backstop.
