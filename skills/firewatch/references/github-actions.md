# Failed GitHub Actions runs - firewatch reference

Read by `/firewatch` for a GitHub Actions run or job URL: `https://github.com/<org>/<repo>/actions/runs/<run>[/job/<job>]`.

CI, not production. GitHub Actions is read-only here - GET through `gh api` only; never rerun, cancel or approve a run, re-running is a human action.

1. **The run, its failed jobs and its PR:**
   ```bash
   gh api repos/<org>/<repo>/actions/runs/<run> --jq '{name, conclusion, head_sha, head_branch, event, run_attempt, workflow_id, created_at}'
   gh api "repos/<org>/<repo>/actions/runs/<run>/jobs?per_page=100" --jq '.jobs[] | select(.conclusion=="failure") | {id, name, started_at, completed_at, steps: [.steps[] | select(.conclusion=="failure") | .name]}'
   gh pr list --repo <org>/<repo> --search <head_sha> --state all --json number,url,baseRefName,author
   ```
   `/jobs` lists the latest attempt; `/attempts/<n>/jobs` lists an earlier one. The run's own `pull_requests` is empty for a fork's PR, and a fork's branch is often named `main`, so the PR is found by commit, not by branch. No PR → not a PR build.

2. **History - the flaky verdict comes from here, not from one run.** Fire these in one message, one tool call each:
   - Every attempt of this run, one call per attempt up to `run_attempt`: `gh api repos/<org>/<repo>/actions/runs/<run>/attempts/<n> --jq '"\(.run_attempt) \(.conclusion) \(.run_started_at)"'`
   - Other runs of the same workflow on the same commit: `gh api "repos/<org>/<repo>/actions/workflows/<workflow_id>/runs?head_sha=<head_sha>" --jq '.workflow_runs[] | [.id, .run_attempt, .conclusion] | @tsv'`
   - The base branch around the failure, a day either side (base = the PR's `baseRefName` from step 1, else the repo's default branch): `gh api "repos/<org>/<repo>/actions/workflows/<workflow_id>/runs?branch=<base>&created=<YYYY-MM-DD>..<YYYY-MM-DD>&per_page=20" --jq '.workflow_runs[] | [.id, .head_sha[:10], .run_attempt, .conclusion, .created_at[:16]] | @tsv'`

   Apply the first matching row:

   | Pattern in the history | Verdict |
   |---|---|
   | The same workflow on the same commit both passes and fails (across attempts or runs) | **Flaky** |
   | Every attempt fails, but on a different set of tests each time (step 3 on each attempt's job) | **Flaky** |
   | The base branch fails the same job in the window - open its log (step 3) and confirm the same tests fail | **Broken base** - not this PR's fault; name the first failing base commit |
   | 2+ attempts on the commit fail the same tests and the base branch is green in the window | **Deterministic** - the PR or its dependencies |
   | A single attempt, no base runs in the window, or none of the above | **Can't-determine** - widen the window to a week; still unclear → report the gap, don't pick a verdict |

3. **Failure evidence** - the job log (`gh api` follows the redirect to the log file):
   ```bash
   gh api repos/<org>/<repo>/actions/jobs/<job>/logs | grep -nE '##\[error\]|FAILED|Error:|AssertionError|Traceback|npm ERR|exit code' | tail -15
   ```
   Then read 30 lines from the first real hit (`<line>` = its number) for the cause:
   ```bash
   gh api repos/<org>/<repo>/actions/jobs/<job>/logs | tail -n +<line> | head -30
   ```
   A `##[error]Process completed with exit code 1` line is the step's exit, not the cause - read up from it.

4. **PR runs** - with the PR from step 1, `gh pr diff <number> --repo <org>/<repo> --name-only`: a failing test file the PR touches, or the code that test covers, points at the PR; nothing touched plus a green base points at a flaky or time-dependent test.

5. **Act on the verdict:** flaky → name the test and the attempts that passed and failed, and put the rerun under **Requires Human**; deterministic → the failing test and the PR's change behind it, with the PR author under **Requires Human**; broken base → the first failing base commit and its author; Can't-determine → report the history you saw.
