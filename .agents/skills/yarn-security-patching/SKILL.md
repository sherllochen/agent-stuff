---
name: yarn-security-patching
description: Use when asked to patch, upgrade, or triage Yarn 4 / npm dependency vulnerabilities from CVE/GHSA numbers or GitHub Dependabot alerts.
compatibility: Requires Node.js, Corepack with Yarn 4, Git, and read-only subagent support. GitHub CLI (`gh`) is used for Dependabot alerts, GitHub Advisory lookups, and GitHub PR creation.
---

# Yarn Security Patching

Minimal, reproducible workflow for patching Yarn 4 (`npm` ecosystem) dependency vulnerabilities from either user-supplied CVE/GHSA numbers or GitHub Dependabot alerts.

Never manually edit `yarn.lock`; always regenerate it with Yarn 4. Never rely on existing remediation PRs as implementation input.

## Step 1: Ingest & Normalize Inputs

Determine the input source and normalize every vulnerability into `{ id, package, vulnerableRange, patchedVersion, severity, projectRoot }`:

- **Scenario A — CVE / GHSA numbers pasted in the prompt (primary):**
  1. Query GitHub Advisory Database first:
     ```bash
     gh api "/advisories?cve_id=<CVE>" --jq '.[] | {ghsa: .ghsa_id, cve: .cve_id, severity, vulns: [.vulnerabilities[] | select(.package.ecosystem=="npm") | {package: .package.name, range: .vulnerable_version_range, patched: .first_patched_version}]}'
     ```
  2. If `gh` is unavailable or returns no matching npm advisory, fall back to OSV.dev:
     ```bash
     curl -sS "https://api.osv.dev/v1/vulns/<CVE>"
     ```
  3. Find the target project root (directory of the nearest `yarn.lock`). Run `yarn why -R <package>` there; if the package is not present in the dependency graph at all, record it as **Not affected** and skip it.

- **Scenario B — GitHub Dependabot alerts:**
  1. Determine the repository (`gh repo view --json nameWithOwner --jq .nameWithOwner`).
  2. Fetch open npm alerts (or specific alert numbers if provided):
     ```bash
     gh api --paginate "repos/<owner>/<repo>/dependabot/alerts?state=open&per_page=100"
     ```
  3. Ignore non-`npm` ecosystems. Locate each alert's project root by walking up from `dependency.manifest_path` to the nearest `yarn.lock`.

## Step 2: Dispatch Read-Only Subagents (Planning)

Group remaining in-scope items by `(projectRoot, package)`, retaining every CVE/GHSA and alert number. Sort groups from Critical to Low.

Dispatch up to **5 read-only subagents** at a time using [references/cve-analyst.md](references/cve-analyst.md) in `plan` mode. Give each subagent its assigned `projectRoot`, `lockfile`, `package`, and normalized advisory records. Wait for a batch to finish before dispatching the next.

Each subagent evaluates the dependency graph (`yarn why -R <package>`, `package.json`, `.yarnrc.yml`) against this **Patching Decision Table**:

| Dependency Type | Scenario | Action |
|---|---|---|
| **Direct** | Existing range accepts patch (e.g. `^1.0.0`, patch `1.1.0`) | Raise declared range floor (`^1.1.0`) to prevent accidental downgrades |
| **Direct** | Existing range rejects patch (same major) | Raise declared range |
| **Direct** | Patch requires a new major version | **Reject and call out** (send to Step 4 triage) |
| **Transitive** | Single or multiple parents — range(s) accept patch | Prefer raising declared range of direct parent(s) if a safe release exists; otherwise bump lockfile with `yarn up -R <package>` |
| **Transitive** | Single or multiple parents — range(s) reject patch | Upgrade incompatible direct parent(s) to a compatible safe version (same major) |
| **Transitive** | Project already has a `resolutions` entry | Raise floor of the existing `resolutions` entry |
| **Transitive** | No compatible parent release exists (same major) | Add narrowest `resolutions` entry as last resort |
| **Transitive** | Patch requires a new major version or unresolvable conflict | **Reject and call out** (send to Step 4 triage) |

## Step 3: Reconcile & Apply Unified Solution (Main Agent)

The primary agent owns all file edits, lockfile regeneration, verification, and git operations.

1. Collect all subagent plans and merge them into **one unified minimal patch set** per `projectRoot`, resolving cross-CVE conflicts (e.g. shared direct parents or overlapping `resolutions`).
2. Create a new Git branch from the current base branch:
   ```bash
   git checkout -b fix/security-patch-$(date +%Y%m%d)
   ```
3. Apply the unified manifest changes to `package.json`, run `yarn up -R <package>` where applicable, then regenerate and verify lockfile consistency from each changed `projectRoot`:
   ```bash
   yarn install
   yarn install --immutable
   ```

## Step 4: Deep Reachability Triage for Blocked / Rejected Items

For every item rejected in Step 2, Step 3, or Step 6 (major version required, no patched release, unresolvable conflict, or failed compatibility check), automatically dispatch a read-only subagent using [references/cve-analyst.md](references/cve-analyst.md) in `triage` mode (max 5 concurrent).

Triage investigates the full advisory/upstream patch, inspects third-party parent source in `node_modules`, searches first-party callsites and external input flows, and reports exploit preconditions, reachability, and residual risk. Treat uncertainty as reachable. Never auto-dismiss alerts unless explicitly asked.

## Step 5: Deterministic Version Verification

Install the bundled verifier's pinned dependency once:
```bash
corepack yarn --cwd <skill-directory>/scripts install --immutable
```

For **every patched item**, run the verifier:
```bash
corepack yarn --cwd <skill-directory>/scripts node verify.mjs \
  --package "<package-name>" \
  --range "<vulnerable-version-range>" \
  --cwd "<project-root>"
```

Do not claim a vulnerability is patched unless `verify.mjs` exits `0` (`passed: true`). Never treat a missing/uninstalled package as success when verifying a patched item.

## Step 6: Compatibility Verification

In each changed `projectRoot`, run the applicable scripts declared in `package.json` (lint, typecheck, unit tests, build).

If a specific patch causes a compatibility failure that cannot be resolved safely within the same major version, revert only that item's change, re-run Step 5 and Step 6 for the remaining patches, and send the reverted item to Step 4 triage.

## Step 7: Commit, Push, PR/MR & Final Report

If at least one patch passed Steps 5 and 6:

1. Commit all verified changes with a commit message prefixed with `fix(app): ` (for example: `fix(app): patch npm security vulnerabilities`):
   ```bash
   git add -A
   git commit -m "fix(app): patch npm security vulnerabilities"
   git push -u origin HEAD
   ```
2. Open the pull/merge request according to the Git remote host:
   - **GitHub remote:** run `gh pr create --title "fix(app): patch npm security vulnerabilities" --body "<final-report>"`.
   - **GitLab remote:** if `glab` is installed, run `glab mr create --title "fix(app): patch npm security vulnerabilities" --description "<final-report>"`; otherwise stop after `git push` and present the ready-to-paste report so the user can open the MR manually.

### Final Report Structure

Include these three sections in both the PR/MR body and the final response:

1. **Patched**: ID (CVE/GHSA/Alert #), package, severity, project root, before → after version, patching method, `verify.mjs` status, and compatibility check results.
2. **Not Affected**: ID, package, and confirmation that it is absent from the dependency graph.
3. **Rejected / Blocked (with Triage)**: ID, package, severity, exact blocker/conflict (e.g. major version required), dependency paths, searched callsites/input flows, production reachability assessment, and residual risk.
