# Service catalog

Facts about your systems, read by the ops skills (sentry, sentry-fix, ludleth, siegmeyer, firelink, triage, firewatch, aristarchus, ornstein) from
`~/.config/claude-skills/services.md` - `install.sh` copies this template there; fill it in.
No secrets here - tokens live in `~/.config/claude-skills/credentials.json`.
A skill that needs a value missing from this file asks; it never guesses a host, repo or org.
A value still reading `<your ...>` is unfilled and counts as missing, and a table row that starts with one is an example to replace, not a fact.

## Global

| Key | Value |
|---|---|
| GitHub org | `<your GitHub org, e.g. acme>` |
| Clones dir | `<your clones dir, e.g. $WORKSPACE (export it in your shell profile)>` |
| Log search skill | `<your log search skill, e.g. /my-logs, or none>` |
| Data lookup skill | `<your skill that reads live record state, e.g. /my-data, or none>` |
| VPN probe | `<a URL only reachable on your VPN, e.g. https://vpn-check.acme.internal, or none>` |
| Batch start command | `<your housekeeping command for every batch start and resume, e.g. bash ~/bin/tidy-worktrees.sh, or none; a non-zero exit stops the batch>` |
| Disk cleanup command | `<your command that frees disk unattended without touching a running session's files, e.g. bash ~/bin/tidy-disk.sh --apply, or none>` |
| Spread tags (Sentry) | `<your Sentry tags that answer "one customer or everyone?", e.g. tenant_id, user, region>` |
| Deploy SHA when a Sentry release is null | `<your source of the deployed commit, e.g. a log field or a deploy dashboard>` |

## Services

Frames: **repo-relative** = Sentry frame paths are source paths; **compiled** = build output without source maps - locate code by function name, never by the frame line.

| Sentry project(s) | Repo | Log service | Frames | Notes |
|---|---|---|---|---|
| `<your Sentry project, e.g. owl-api>` | `owl-api` | `owl-api` | repo-relative | Python - Sentry `release` is null |
| `<your Sentry project, e.g. owl-web>` | `owl-web` | none (browser) | minified bundles; trust in-app frames only | |
| `<your Sentry project, e.g. owl-gateway>` | `owl-gateway` | `gateway` | compiled - strip `/app/`; locate by function name | |
| `<your project, or none, e.g. none>` | `owl-cron` | `owl-cron` | | no Sentry project |

## Alerts

Read by `/firewatch`. Known patterns specific to your systems, checked after the skill's generic patterns: a pattern here with the same name as one of the skill's adds to it, any other is new. Each runs the skill's Common flow first.

| Key | Value |
|---|---|
| Incident channel (L1/L2) | `<your incident channel, e.g. #incidents>` |
| On-call guide | `<your on-call runbook link>` |
| Jira project for alert tickets | `<your Jira project(s), e.g. OWL for app services, OPS for infra>` |
| Jira label for alert tickets | `<your label, e.g. oncall>` |
| Typical cascade | `<your usual failure chain, e.g. owl-api 500 → owl-gateway 502>` |

### <your alert name, e.g. Owl Feed Lag Critical>
- `/my-logs owl-api "feed lag" last 1h`
- Ask whether a backfill is running - it starves the feed consumer

## Fixes

Read by `/sentry` (noise and reporting patterns, for its Classify step), `/sentry-fix` (all of it), `/ludleth` (the repo table: test commands, worktree setup, prerequisites) and `/aristarchus` (the repo table, for its mutation check): how to run each repo's tests, plus noise and reporting patterns specific to your projects.

| Key | Value |
|---|---|
| Branch prefix | `<your fix branch prefix, e.g. fix>` |
| Deliberate error-tracking function | `<your function that reports to Sentry on purpose and continues, e.g. reportError, or none>` |
| Project noise patterns | `<your product errors that are never code bugs, e.g. "owl-web: Viewer is on a different domain (embedded viewer on a customer page)">` |

Test commands run from the repo root. `{files}` is the test files to run and `{dirs}` their directories. Worktree setup runs once in a fresh worktree, before any test - for the untracked files a clone lacks.

| Repo | Test command | Worktree setup | Prerequisites and how to start them |
|---|---|---|---|
| `<your repo, e.g. owl-api>` | `pytest -q {files}` | none | Postgres on `localhost:5432`: `docker run -d --rm --name owl-pg -p 5432:5432 postgres:16` |
| `<your repo, e.g. owl-gateway>` | `npm test -- {dirs}` | `ln -s $WORKSPACE/owl-gateway/node_modules node_modules` | none |

### Test isolation

Read by `/firelink` to run batches in parallel lanes. Each row is a shared service a repo's tests use. With lane env, every lane gets its own copy at once (`{lane}` becomes the lane number, 1 to 3); with none, the service serves one lane at a time. Lane setup runs at each runner start for each lane, so it has to succeed when that lane's copy is already up. Leave the table out and each repo with prerequisites above serves one lane at a time.

| Repo | Shared service | Lane env | Lane setup |
|---|---|---|---|
| `<your repo, e.g. owl-api>` | `<service, e.g. owl-pg>` | `<VAR=value with {lane}, e.g. OWL_TEST_DB=owl_test_{lane}, or none>` | `<command safe to rerun, e.g. docker start owl-cache-{lane} 2>/dev/null \|\| docker run -d --name owl-cache-{lane} -p 127.0.0.{lane}:6379:6379 redis:7, or none>` |

### Batch rules

Lines `/firelink` appends to every item's prompt: test commands that differ from the table, retry notes for flaky internal hosts, commit rules. `<your rules, or none>`

## Jenkins

| Key | Value |
|---|---|
| Base URL | `<your Jenkins URL, e.g. https://jenkins.acme.example>` |
| Job naming | `<your job naming, e.g. <repo>-<purpose>>` |
| What a failing job blocks | `<your jobs that block work, e.g. <repo>-deploy blocks deploys; <repo>-pr blocks one PR>` |
| Single-branch jobs | `<your single-branch job suffixes, e.g. -deploy, -nightly>` |
| Infra job owner | `<your infra team, e.g. OPS>` |

## Datadog

| Key | Value |
|---|---|
| Env tag | `<your env tag, e.g. env:prod>` |

| Service | APM service(s) | Metric |
|---------|----------------|--------|
| `<your service, e.g. owl-api>` | `owl-api` | `trace.flask.request` |
| `<your service, e.g. owl-gateway>` | `owl-gateway` | `trace.express.request` |

## Opsgenie

`<your note on who else shares the alert stream, e.g. "company-wide - other teams' alerts dominate, always filter by the alert's own text">`

## Health check

`<your queries>` for `/firewatch check all services`: one top-errors query per service (index, group-by field, error filter), the exact-count query for any aggregation, the log host and auth rule, and a scope line naming what the scan does NOT search.
