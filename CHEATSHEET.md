# Cheatsheet

Common usage by workflow. Each skill's flags are in its `SKILL.md`; what it does is in the [README](README.md#the-skills).

## Which skill?

| I want to... | Use |
|---|---|
| Check my change before I commit | `/occam` |
| Review someone's PR | `/aristarchus <PR-URL>` |
| Check my pending reviews (gough's drafts first) before I submit them | `/ornstein` |
| Settle my sprint's ticket statuses and Code Reviewers | `/oswald` |
| Write the PR description | `/nicepr` |
| Write a bug or proposal ticket | `/niceticket <report, Sentry issue, logs or facts>` |
| Check the last answer | `/darkmoon` |
| Settle one claim against the code | `/darkmoon --claims <claim>` |
| Research something without bluffing | `/solaire <question>` |
| Build a feature test-first | `/bonfire <feature>` |
| Take a ticket all the way to PRs | `/ludleth <TICKET-ID> --pr` |
| Answer the review, or fix a conflict or failing check, on my own PR | `/siegmeyer <PR-URL>` |
| Run a batch of tickets or PRs unattended, in parallel lanes | `/firelink <keys or PR links> --lanes 2` |
| Get unstuck on a bug, and learn why | `/duck <bug>` |
| Find holes in a spec before it's built | `/gadfly <spec>` |
| Turn a PRD into a spec | `/forge <prd>` |
| Pick between designs | `/dialectic <question>` |
| Handle an alert that just fired | `/firewatch <alert>` |
| Root-cause a bug ticket, or answer a question ticket | `/triage <TICKET-ID>` |
| Is this CI failure flaky or my PR's fault? | `/firewatch <Actions run or Jenkins build URL>` |
| Check whether a deploy fixed a Sentry issue | `/sentry fixed <issue> <release>` |
| Fix a Sentry issue, test first | `/sentry-fix <issue>` |
| Read, create or comment on a Jira ticket | `/jira PROJ-123` |
| Lint a skill I just edited | `/kiln <skill>` |
| See if a skill's output is stable | `/jury <skill> <args>` |
| Find habits worth fixing in my sessions | `/velka` |
| Learn what my agents shipped this week | `/logan` |
| Make text sound like a person wrote it | `/humanize` |

## Reviews and PRs

**`/occam`**

```text
/occam                                    # local work: changes vs HEAD + untracked files
/occam <goal>                             # same, judged against the stated goal
/occam --staged                           # only what's staged
/occam --last                             # the last commit
/occam --branch                           # the whole branch vs its merge target
/occam --range <a>..<b>                   # only those commits
```

**`/aristarchus`**

```text
/aristarchus <PR-URL>                     # 5 lenses, mutation check, darkmoon verification
/aristarchus <PR-URL> --fast              # quick pass, no agent steps
```

**`/nicepr`**

```text
/nicepr                                   # preview locally
/nicepr --create                          # push + open the PR
/nicepr --create --draft                  # same, as a draft
/nicepr --create --reviewers <who>        # ask these users or teams to review
/nicepr --update                          # regenerate for the existing PR
/nicepr --humanize --concise              # strip AI patterns and cut length
```

## Checking claims

**`/darkmoon`**

```text
/darkmoon                                 # every load-bearing claim in the last response
/darkmoon <topic>                         # only claims about that topic
/darkmoon --context 3                     # include 3 earlier exchanges
/darkmoon --claims <claim>                # settle one claim against the code, no transcript
/darkmoon --claims <list>                 # numbered list or pasted evidence: one verdict each
```

**`/solaire`**

```text
/solaire <question>                       # answer under seven fixed checks
```

## Building and debugging

**`/bonfire`**

```text
/bonfire <feature>                        # red → green → refactor, one behavior at a time
/bonfire <feature> --commit               # ... and a commit per behavior as it goes green
```

**`/ludleth`**

```text
/ludleth PROJ-1234                         # plan, build test-first, review; work left uncommitted in worktrees
/ludleth PROJ-1234 --plan                  # stop after the plan; reply "go" or a correction
/ludleth PROJ-1234 --commit                # a commit per behavior on each branch, list the PR drafts
/ludleth PROJ-1234 --pr                    # open every PR in merge order, show the links, claim the ticket
/ludleth PROJ-1234 --pr --tickets          # also file each bug found on the way as a ticket linked to this one
/ludleth PROJ-1234 --no-run                # skip local tests (the summary and PR say so)
```

**`/siegmeyer`**

```text
/siegmeyer                                 # list your open PRs whose review feedback, conflict or failing check waits on you
/siegmeyer <PR-URL>                        # judge each ask, rebase, fix test-first, push, refresh the description, draft replies
/siegmeyer <PR-URL> --triage               # stop after the verdicts table: nothing edited
/siegmeyer <PR-URL> --post                 # ... and post the replies, resolving the bot threads they close
/siegmeyer --all                           # every listed PR in turn, then one roll-up table
# a PR another run holds the lock on is skipped; a stale test image or a secret-shaped added line stops the run
# asks it can't settle alone are flagged with a draft and a question; the certain ones still get fixed and pushed
```

**`/oswald`**

```text
/oswald                                    # gather the sprint, check deploys, check what could be Done, show the plan; writes nothing
/oswald --apply                            # ... and make the Jira writes: Code Reviewers, Product Review, proven Done
/oswald --apply --note                     # ... and comment the evidence on each ticket moved to Done
! python3 ~/.claude/skills/oswald/undo.py <run>   # take a run's writes back
```

**`/ornstein`**

```text
/ornstein                                  # check and fix every pending review not checked yet; you only submit
/ornstein --all                            # ... and the ones you already fixed once
/ornstein <PR-URL>                         # just this PR
! bash ~/.cache/ornstein/<round>/submit-<round>.sh   # you run it: submits, holding any PR with a newer reply
! python3 ~/.claude/skills/ornstein/undo.py <round>  # takes a round's edits back off the pending reviews
```

**`/firelink`**

```text
/firelink PROJ-12 PROJ-15 <PR-URL>         # mode per input: ludleth for a ticket, siegmeyer for your PR; 2 lanes
/firelink --file queue.md --lanes 3        # one item per line, notes after " - "; at most 3 lanes
/firelink PROJ-12 --siegmeyer              # the ticket's open PRs, through /siegmeyer
/firelink <PR-URLs> --review               # /aristarchus on each, reports only
/firelink status                           # done, running, waiting, each item's result line (a FLAGGED line: asks left for you)
/firelink resume                           # relaunch a stopped run; finished items are skipped
```

**`/duck`**

```text
/duck <bug description>                   # questions you to the answer
/duck <file or ticket>                    # starts from the code or the ticket
/duck --quack                             # drops the act, proves the cause with a repro
```

## Specs and decisions

**`/gadfly`**

```text
/gadfly <confluence-url>                  # fetch + attack
/gadfly <file.md>                         # a local spec (md, txt, pdf, docx)
/gadfly <spec> --prd <prd>                # check the HOW against the WHY
/gadfly <spec> --no-simplify              # deep review only, skip the cuts and readability pass
```

**`/forge`**

```text
/forge <prd-file>                         # local PRD (md, txt, pdf, docx)
/forge <confluence-url|id>                # Confluence PRD, by URL or page ID
/forge <prd> --repo <hint>                # the repo(s) the feature lands in
/forge <prd> --no-temper                  # draft only, skip the gadfly pass
```

**`/dialectic`**

```text
/dialectic <question>                     # argue, cross-examine, judge
/dialectic <doc> --options "A, B"         # ground the debate in a doc
/dialectic <...> --criteria "cost, risk"  # pin what the judge scores
```

## Production and tickets

**`/firewatch`**

```text
/firewatch <alert text>                   # rates severity, then digs through logs and APM
/firewatch Opsgenie alert #<tinyId>       # an Opsgenie alert, by its tiny ID
/firewatch check all services             # breadth scan from your catalog's queries
/firewatch <CI run URL>                   # GitHub Actions or Jenkins: flaky, the PR's fault, or a broken base
```

**`/sentry`**

```text
/sentry OWL-API-511                       # deep-dive at the release: trace, breadcrumbs, who is hit
/sentry top owl-api 7d                    # unresolved by event volume
/sentry new 24h                           # first seen in the window
/sentry search "cannot be refunded" 90d   # free-text search
/sentry fixed OWL-API-511 edce648713      # did that deploy stop it?
```

**`/sentry-fix`**

```text
/sentry-fix OWL-API-511                   # gate, red test, root-cause fix, sibling/probe/mutation/occam checks, commit
/sentry-fix OWL-API-511 --repo <path>     # the repo to fix, when the catalog can't map the project
/sentry-fix OWL-API-511 --pr              # same, then open the PR via /nicepr --create
```

**`/triage`**

```text
/triage <TICKET-ID>                       # answer first, then the ticket note, evidence last
/triage <jira-url>                        # same, by URL
/triage <TICKET-ID> --fast                # skip the darkmoon pass
```

**`/niceticket`**

```text
/niceticket <pasted report>               # draft a ticket from it
/niceticket <Sentry issue URL>            # from the issue, through /sentry
/niceticket                               # from the conversation so far
```

Drafts only; `/jira` creates the ticket once you have read it.

**`/jira`**

```text
/jira PROJ-123                            # ticket details
/jira search "auth timeout"               # free text → JQL
/jira create PROJ                         # new ticket, after a preview and your yes
/jira comment PROJ-123                    # add a comment, same
/jira confluence <page-url>               # page as readable text
```

## About skills themselves

**`/kiln`**

```text
/kiln <skill>                             # static review of a SKILL.md
/kiln <skill> --fire                      # also generate adversarial test cases
```

**`/jury`**

```text
/jury <skill> <args>                      # 3 runs (the default), frequency table
/jury <skill> <args> --n 5                # more runs
/jury <skill> <args> --headless           # separate processes, for skills with agents
/jury --merge <runs-dir>                  # re-merge saved runs, no re-run
```

**`/logan`**

```text
/logan                                  # since your last lesson (max 14 days), else 7 days
/logan --since 2026-12-01               # a window of your choosing
/logan --preview                        # write the lesson to ~/.cache/logan/, ask nothing
```

**`/velka`**

```text
/velka                                    # since the last run
/velka --all                              # full history
/velka --since 2026-08-20                 # from a date
/velka --project <path>                   # only sessions in that directory
/velka --candidates                       # what you keep asking for vs your skills
/velka --propose                          # CLAUDE.md edits from repeated pushback
/velka --explain                          # what each habit means and what to do
/velka --advice                           # also show speculative suggestions
```

**`/humanize`**

```text
/humanize                                 # rewrite your previous response
/humanize <text or file>                  # rewrite that (a file is printed, not edited)
/humanize --concise                       # any of the above, cut about half
```

## Cost and time

Rough numbers from a few runs; they vary with repo size. `-` means not recorded.

| Run | Model | Cost | Time | Measured |
|---|---|---|---|---|
| `/darkmoon --claims` (a few claims) | Opus 5.5 | $0.20-0.40 | under 1 min | Oct 2026 |
| `/firewatch check all services` | Opus 5.5 (1M) | $0.30 | 1 min | Oct 2026 |
| `/firewatch <alert>` (Sentry or Jenkins) | Opus 5.5 (1M) | $0.35-0.61 | 1-2 min | Nov 2026 |
| `/triage <TICKET-ID>` | Opus 5.5 (1M) | $1.78-3.10 (`--fast` $0.84) | 8 min | Nov 2026 |
| `/aristarchus <PR-URL>` (full, headless) | Opus 5.5 (1M) | $3.55-4.98 | 7-14 min (a slow test suite makes the mutation check the long pole) | Nov 2026 |
| `/gadfly <spec>` (6k words, 3-6 repos, with the simplify pass) | Opus 5.5 (1M) | $3.43-5.75 | 8-11 min | Nov 2026 |
| `/gadfly <spec> --no-simplify` (24k words, 6 repos) | Opus 5.5 (1M) | $2.24-4.62 | 5-10 min | Nov 2026 |
| `/forge <prd>` (5 repos, with temper) | Opus 5.5 (1M) | $5.39-6.56 | 14-17 min | Nov 2026 |
| `/forge <prd> --no-temper` (3-6 repos) | Opus 5.5 (1M) | $2.21-4.05 | 7-11 min | Nov 2026 |
| `/ludleth <TICKET-ID>` (one repo, final version) | Opus 5.5 (1M) | $1.98-4.85 | 7-37 min | Nov 2026 |
| `/siegmeyer` (the list) and `/siegmeyer <PR-URL> --triage` (two asks) | Opus 5.5 (1M) | $0.41 and $0.73 | - | Dec 2026 |
| `/siegmeyer <PR-URL>` (4 asks: 2 fixed and pushed, 2 flagged) | Opus 5.5 (1M) | $3.61 | 11 min | Dec 2026 |
| `/jury <skill>` | the target's | N × the target | same as one run (parallel) | - |

## Habits that work

- **Review, then describe.** `/occam` before committing, `/nicepr --create` to open the PR.
- **Judge the review before you answer it.** `/siegmeyer <PR> --triage` shows each ask's verdict with nothing edited; a run without it acts alone only on the asks that are an upheld fix, already addressed, or a check failure the PR didn't cause, and flags the rest for you.
- **Doubt the confident answer.** When a response sounds too sure, `/darkmoon` it.
- **Spec loop.** `/forge` drafts, `/gadfly` attacks, you decide, repeat until no blockers remain.
- **High stakes, more runs.** One run is a sample: three `/gadfly` runs on the same spec found 12, 8 and 5 issues. `/jury gadfly <spec>` or `/jury aristarchus <PR> --headless` shows which findings were consistent and which were luck.
- **After editing a skill,** `/kiln` it before you commit. Don't you dare go hollow.
