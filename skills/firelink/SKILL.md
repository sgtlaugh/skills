---
name: firelink
description: Run a batch of tickets or PRs unattended in parallel lanes - /ludleth for tickets, /siegmeyer for your PRs, /aristarchus for reviews - with lanes gated by the shared test services each repo needs, a disk and memory guard, and resume after a crash or power cut. Takes ticket keys or links, PR links, or a queue file; shows the plan (item, mode, repos, lane rules) and launches only after you confirm. `status` and `resume` pick up a run.
allowed-tools: Read, Grep, Glob, Skill, Write(~/.cache/firelink/**), Bash(python3 -I ~/.claude/skills/firelink/run.py:*), Bash(gh search:*), Bash(gh pr view:*), Bash(jq:*), Bash(printenv WORKSPACE), Bash(ls:*), Bash(date:*), Bash(mkdir -p ~/.cache/firelink/*)
argument-hint: "<ticket keys/links, PR links> | --file <queue.md> [--lanes 1-3] [--ludleth|--siegmeyer|--review] [--name <run>] | status [<run>] | resume [<run>]"
---

# /firelink - send the batch out from the shrine

Firelink Shrine is where every journey starts and every bonfire leads back. This skill sends a batch of tickets or PRs out at once, each in its own headless session, and keeps the record of who came back with what.

```
/firelink PROJ-12 PROJ-15 https://github.com/acme/api/pull/40   # mode from each input, 2 lanes
/firelink --file ~/.cache/firelink/queue.md --lanes 3         # the list a previous answer wrote down
/firelink PROJ-12 --siegmeyer                                  # the ticket's open PRs, through /siegmeyer
/firelink <PR links> --review                                 # /aristarchus on each, report only
/firelink status [<run>]                                      # done, running, waiting, each result line
/firelink resume [<run>]                                      # relaunch a stopped run; finished items are skipped
```

Launching is your word for what each item's skill does on its own: `/ludleth <key> --pr` opens PRs and claims the ticket, `/siegmeyer` pushes review fixes to your PRs. `--review` writes reports only. Nothing posts a comment, merges or approves: every item's prompt says so.

## Step 1 - Read the inputs

- **Items:** ticket keys (`PROJ-123`), ticket links, PR links. `--file <path>` reads one item per line from a markdown list; a line may carry notes after ` - ` that go into that item's prompt. With no items and no `--file`, read `~/.cache/firelink/queue.md`; with no queue either, ask what to run.
- **Lanes:** `--lanes N`, 1 to 3, default 2. More than 3 is refused: three heavy test runs at once can run the machine out of memory.
- **Mode:** `--ludleth`, `--siegmeyer` or `--review` forces one mode for every item; otherwise each item gets the mode its input calls for (Step 2).
- **Name:** `--name <slug>`, else `batch-<YYYYMMDD-HHMM>`. The run lives in `~/.cache/firelink/runs/<name>/`.

## Step 2 - Resolve each item to a mode and its repos

| Input | Mode with no flag | `--ludleth` | `--siegmeyer` | `--review` |
|---|---|---|---|---|
| Ticket, no open PR for it | ludleth | ludleth | nothing to do: drop it, say so | nothing to review: drop it |
| Ticket with open PRs | siegmeyer, one item per PR you authored | refuse it: ludleth stops on existing work; offer siegmeyer | one item per PR you authored | one item per open PR |
| PR link | siegmeyer when you authored it, else review | refuse it, as above | siegmeyer (only your PRs) | review |

- **Yours or not:** a PR is yours when `gh search prs --author=@me --state open` lists it.

- **A ticket's open PRs:** `gh search prs '"<KEY>"' --state open` across the orgs in the catalog (both quote layers: unquoted, GitHub matches the key's halves apart). Keep PRs whose title or branch holds the key.
- **Repos:** a PR's repo is its own. A ticket's repos come from its text, labels and linked PRs, matched against the catalog's Services table (`~/.config/claude-skills/services.md`), the way `/ludleth` Phase 1 maps them; read the ticket with `/jira`. A ticket you can't place gets repo `unknown`.
- **Order:** an item that must wait for another gets `after` (a PR merge-order note, "builds on PROJ-9", a ticket's "blocked by" link inside the batch). Never invent one.

## Step 3 - Lane rules from the catalog

Lanes share the machine's test services (databases, search clusters, caches). Two test runs on one service wipe each other's data, so each service is a resource with a capacity:

- The catalog's **Test isolation** table, when present, lists per repo the shared services its tests use and, for each, how a lane gets its own copy: env vars with `{lane}` in them (a database-name suffix, a cache host per lane) and an optional lane setup command (start that lane's cache container). A service with lane env serves every lane at once; one without serves one lane at a time.
- With no Test isolation table, each repo with test prerequisites in the catalog's Fixes table is one resource of capacity 1, named after the repo.
- An `unknown` repo takes every shared resource, so it never overlaps anything.
- **Build the runner's own commands now, before the stop:** `setup`, each resource's `lane_setup` and `on_low_disk`, by Step 5's rules for each (the Batch start command first, every start command safe to rerun). Step 4 shows them and Step 5 writes them unchanged.

## Step 4 - Show the plan, then wait

Show one table: item, mode, repos, resources, after, and a note column for the per-item notes. Under it: the lane count, each resource's capacity (`2 at a time`, `1 at a time`), the run dir, the commands the runner runs by itself, word for word (each `setup` command in order, each resource's `lane_setup` and `on_low_disk`; "none" for an empty one), and what the run can do on its own (the word the intro describes). Then stop and wait for your go; the plan is the only check before a batch that can open PRs. "go" launches it, a correction re-plans.

## Step 5 - Write the plan and launch

1. `mkdir -p ~/.cache/firelink/runs/<name>` and Write `plan.json` there, its `setup`, `lane_setup` and `on_low_disk` exactly as Step 4 showed them:

```json
{"dir": "~/.cache/firelink/runs/<name>", "lanes": 2, "workdir": "<a checkout the sessions start in>",
 "min_free_disk_gb": 40, "min_free_mem_gb": 4, "disk_path": "/", "item_timeout_hours": 6, "on_low_disk": "<the catalog's disk cleanup command>",
 "setup": ["<the catalog's batch start command, when set>", "<a start command for each service the batch uses, safe to rerun>"],
 "common": "<the batch rules below>",
 "resources": {"<shared service>": {}, "<service with lane copies>": {"lane_env": {"<VAR>": "<value with {lane}>"}, "lane_setup": "<cmd, safe to rerun>"}},
 "items": [{"id": "<KEY or repo-n>", "prompt": "/ludleth <KEY> --pr\n\nNotes from the user: ...", "resources": ["<service>"], "after": []}]}
```

   - **Prompts:** ludleth `/ludleth <KEY> --pr`; siegmeyer `/siegmeyer <PR link>`; review `/aristarchus <PR link>` plus "report only: when done, copy your report to <run dir>/reports/<id>.md". The item's notes follow, as "Notes from the user:".
   - **`common`, appended to every prompt:** a stop is final for that item ("SKIPPED: needs decision" or "SKIPPED: blocked" with the exact question); never post, resolve a thread, merge or approve; run every skill in the foreground and don't end the turn until the item is finished; plus the catalog's batch rules when it has them (test commands, retry notes, commit rules).
   - **`workdir`:** a checkout under `$WORKSPACE` (`printenv WORKSPACE`), never a worktree a run may delete.
   - **`setup` opens with the catalog's Batch start command** (Global table) when it is set and not `none`: housekeeping such as removing worktrees whose PRs merged, so each batch and resume starts with what the last one left cleaned up.
   - **`setup` and `lane_setup` run on every runner start, resumes included, and a non-zero exit stops the run.** Write each so it succeeds when the service is already up: `docker start owl-pg 2>/dev/null || docker run -d --name owl-pg ...`, never a bare `docker run --name` that fails on an existing container.
   - **`on_low_disk`:** the catalog's **Disk cleanup command** (Global table); leave the key out when it is `none` or missing. It runs while lanes are busy, so it must never delete what a running session uses.
   - **`item_timeout_hours`** (default 6, 0 for none) kills a session that runs past it and counts the item failed, so one hung session can't hold its lane and its services for good.
2. `python3 -I ~/.claude/skills/firelink/run.py check <plan.json>`: any error stops here, fixed before launch.
3. Launch it detached so it outlives this session: `python3 -I ~/.claude/skills/firelink/run.py launch <plan.json>` (output in `<run dir>/runner.out`).
4. Report the run dir, `/firelink status <name>` and `tail -f <run dir>/run.log`.

## status and resume

- **status:** `python3 -I ~/.claude/skills/firelink/run.py status <run dir>` (no name: the newest dir under `~/.cache/firelink/runs/`). Show its output: runner state, finished count, failed items, what is running, how many items wait, and each item's result line from `notes.md` (PR links, or the SKIPPED question, plus a FLAGGED line when a finished item left asks for you).
- **resume:** when status says the runner is stopped with items left, `launch` the same plan again (Step 5.3). Finished items (`done/<id>`, ok or skipped) are skipped; failed items (`failed/<id>`) and the one mid-run when the runner died start over, and the skill's own existing-work check (ludleth's open-branch stop, siegmeyer's pinned lease) keeps a rerun from doubling up. Fix what made items fail before resuming: three failures in a row stop the run. Stopping the runner (SIGTERM, Ctrl-C, closing its terminal) ends its sessions too; after a SIGKILL or the out-of-memory killer, check `pgrep -af 'claude -p'` for sessions it left running before resuming.

## What the runner guarantees

- An item starts only when every `after` item finished ok and each resource it uses has a free slot; a lane with nothing startable waits.
- Each item ends ok (exit 0), skipped (a SKIPPED line) or failed (non-zero exit, or a failed lane setup). Only ok satisfies an `after`; a dependent of a skipped or failed item is reported as not run.
- Three failures in a row stop the run: an expired login or a usage limit fails every session in seconds, and stopping keeps the rest of the batch for a resume.
- A failed `setup` command stops the run before any item.
- Before starting an item it checks free disk, and free memory (`/proc/meminfo` on Linux, `vm_stat` on macOS), against the plan's floors, and pauses, logging why, until they recover.
- Under the disk floor it first runs `on_low_disk`, when the plan has one, at most once an hour: exit code and free disk before and after in `run.log`, its output in `logs/on_low_disk.log`, killed after 30 minutes. It pauses only if the disk is still under the floor.
- Each item runs `claude -p <prompt> --dangerously-skip-permissions` in `workdir`, its lane's env set, output in `logs/<id>.log`, one result line in `notes.md`.
- A second runner on the same run dir is refused (a kernel file lock, released when the runner dies).

## Output contract

A launch reply is complete only when it shows:
1. The plan table (item, mode, repos, resources, after) and the lane count with each resource's capacity.
2. Every input dropped or refused, with the reason (no open PR, ludleth on existing work, not your PR).
3. The run dir, and the status and tail commands.

A status reply shows the runner state, finished count out of total, the failed items, what is running, how many wait, and every result line so far.

## Guard rails

- **The plan stop is the safety check.** Never launch without your go on the exact plan shown; a changed plan is shown again.
- **Items run with permissions skipped.** Each session runs under `--dangerously-skip-permissions`, so no skill's `allowed-tools` limits it; the skills commit, push and open PRs as their own flags allow, and a deny rule or hook is the only hard backstop against a prompt that drifts. firelink itself writes only its run dir.
- **Lanes cap at 3** and every shared service gates them, so more lanes never means two test runs on one database.
- **Internal details live in the catalog**, not here: service names, isolation env vars, start commands and batch rules.
