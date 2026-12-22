# PR Pulse Sandbox

Public fixture repository for testing [PR Pulse](https://github.com/nsdilshan/pr-pulse) against real GitHub pull request states: CI, reviews, conflicts, drafts, stale PRs, and AI agent actions.

Repo: [nsdilshan/pr-pulse-sandbox](https://github.com/nsdilshan/pr-pulse-sandbox)

## What this is

A tiny Node.js shopping-cart project with:

- `.github/workflows/ci.yml` — `lint`, `test`, and `build` on every branch push
- `.github/workflows/pr-actor.yml` — manual workflow so the Actions bot can approve, request changes, leave inline comments, or open a PR that requests your review
- `scripts/sandbox.ps1` — create the repo, seed scenarios, inspect status, flip the Running hold, and reset

## Prerequisites

- Node.js 20+
- GitHub CLI (`gh`) authenticated as `nsdilshan`
- PowerShell 5.1+ (Windows)

```powershell
npm run lint
npm test
npm run build
```

## One-time setup

From this folder:

```powershell
.\scripts\sandbox.ps1 setup
```

That creates the public GitHub repo (if needed), pushes `main`, tags `fixture-base`, enables auto-merge, allows Actions to approve PRs, and installs a `main` ruleset (1 approval + required checks, with admin bypass for tooling pushes).

## Seed scenarios

```powershell
.\scripts\sandbox.ps1 seed              # all scenarios
.\scripts\sandbox.ps1 seed -Only ready  # one scenario
.\scripts\sandbox.ps1 status            # verify expected GitHub state
.\scripts\sandbox.ps1 flip running failure
.\scripts\sandbox.ps1 reset             # close/recreate (keeps stale unless -IncludeStale)
```

## Scenario map

| Id | PR title | Expected PR Pulse signal | Needs attention? |
|---|---|---|---|
| `ready` | Ready to merge | Ready pill; Ready to Merge count | No |
| `ci-failed` | CI failed | Checks failed; Fix CI | Yes |
| `changes-requested` | Changes requested | Changes requested | Yes |
| `conflict` | Merge conflict | Conflict; Fix CI disabled | Yes |
| `unresolved-comments` | Unresolved review comments | Address (2) when AI agent enabled | No |
| `ci-failed-and-comments` | CI failed + unresolved comments | Fix CI + Address dropdown | Yes |
| `running` | Checks running | Running (`sandbox-hold` pending) | No |
| `draft` | Draft with failing CI | Draft; failing CI must not count as attention | No |
| `awaiting-review` | Awaiting review | Auto-merge eligible | No |
| `behind-main` | Behind main | Failing CI; agent should merge `main` first | Yes |
| `review-requested` | Review requested | Bot-authored PR requesting your review | Yes |
| `no-checks` | No checks | Unknown checks (`[skip ci]`) — widget may show Passed | No |
| `stale` | Stale PR | Leave untouched until stale threshold | No |

With PR Pulse scoped to this repo and no tracked users: **13 open PRs, 6 needing attention, 1 ready**.

## PR Pulse test checklist

1. **Scope only this repo**  
   Settings → Filters → add `nsdilshan/pr-pulse-sandbox`. Leave tracked users empty.  
   Confirm Overview totals (~13 / 6 / 1), pills, and My PRs filters (`Failing`, `Ready`, `Drafts`, `To Review`).

2. **Notifications**  
   ```powershell
   .\scripts\sandbox.ps1 flip running failure
   ```  
   Refresh PR Pulse. Expect a desktop notification and tray badge bump for Checks failed.

3. **AI agent actions**  
   Map `nsdilshan/pr-pulse-sandbox` → this local folder in Settings → AI Agent.  
   Try **Fix CI** on `ci-failed`, `ci-failed-and-comments`, and `behind-main`.  
   Try **Address** on `unresolved-comments` and the secondary action on `ci-failed-and-comments`.  
   Confirm Fix CI is disabled on `conflict`.

4. **Auto-merge**  
   On `awaiting-review`, click Auto-merge. Then approve via the bot:

   ```powershell
   gh workflow run pr-actor.yml --repo nsdilshan/pr-pulse-sandbox -f action=approve -f pr_number=<N>
   ```

5. **Team tab**  
   Add `nsdilshan` as a tracked user. Team should show your authored open PRs.  
   Note: once any user is tracked, review requests from untracked authors (the bot PR) may disappear from the feed — a known PR Pulse quirk to confirm.

## Known PR Pulse quirks this repo surfaces

- **No checks → Passed**: `StatusPill` falls through to green Passed when check state is unknown (`no-checks`).
- **Review requests filtered by tracked users**: after adding a tracked user, bot-authored review requests can drop out of the snapshot.
- **No stale-days UI**: stale highlighting depends on the stored `staleDays` default until a Settings control exists.

## Project layout

```
src/cart.js          Sample domain code for Fix CI / review comments
src/config.js        Shared constants (also used for conflict fixtures)
test/cart.test.js    Node test runner suite
scripts/lint.js      Syntax check
scripts/build.js     Writes dist/manifest.json
scripts/sandbox.ps1  Setup / seed / status / flip / reset
.github/workflows/   CI + PR Actor
```

## License

MIT
