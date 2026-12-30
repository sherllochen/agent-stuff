---
name: create-deploy-mr
description: Create GitLab deployment Merge Requests for ebanking-payments-bff or ebanking-data-api to SIT-M (gcp-engagement-nonprod) and/or PROD (gcp-engagement) using a single git push command. Use when asked to create a deploy MR for SIT-M or PROD, or deploy ebanking-payments-bff / ebanking-data-api.
---

# Create Deploy MR

Automate creating GitLab deployment Merge Requests for Bendigo Bank engagement services across the local nonprod and prod deployer repositories.

## Scope & Repository Mapping

Only the following services and environments are allowed. Reject anything else immediately.

- **Allowed services**:
  - `ebanking-payments-bff`
  - `ebanking-data-api`
- **Allowed environments**:
  - `sit-m` (accept `sit-m`, `sitm`, `SIT-M`, `SITM` and normalize to `sit-m`)
    - Repo: `/Users/junjiechen/dev/gcp-engagement-nonprod`
    - File: `prac-engagement/serv-consumer-online/<service>/environments/nonprod-sit-m.yaml`
    - Fields to update: `deployer.version`, `deployer.gitlab.VERSION`
    - Branch: `<first-name>/deploy-<service>-<version-with-hyphens>-sit-m`
    - Commit / MR title / MR description: `Deploy <service> <version> to SIT-M`
    - CHG/INC number: not required
  - `prod` (accept `prod`, `PROD` and normalize to `prod`)
    - Repo: `/Users/junjiechen/dev/gcp-engagement`
    - File: `prac-engagement/serv-consumer-online/<service>/environments/prod-prod.yaml`
    - Fields to update: `deployer.version`, `deployer.gitlab.VERSION`, `deployer.gitlab.CHANGE_NUMBER`
    - Branch: `<first-name>/deploy-<service>-<version-with-hyphens>`
    - Commit / MR title / MR description: `<CHG> Deploy <service> <version> to PROD`
    - CHG/INC number: required

One invocation may target `sit-m`, `prod`, or both.

## Workflow

### 1. Validate & Normalize Inputs

Require these inputs every time (never assume a default service):
- **Service**: must be `ebanking-payments-bff` or `ebanking-data-api`.
- **Version**: prepend `v` if omitted (e.g. `2.3.18` -> `v2.3.18`); must match `^v\d+\.\d+\.\d+$`.
- **Environment(s)**: `sit-m`, `prod`, or both.
- **CHG/INC number** (only when `prod` is included): uppercase (e.g. `chg0179099` -> `CHG0179099`, `inc0825356` -> `INC0825356`); must match `^(CHG|INC)\d+$`.

If any required input is missing, ask the user for it before running any git commands. If an input is invalid (unsupported service, unsupported environment, malformed version or CHG), stop and report the error.

### 2. Pre-flight Checks (All Target Repos First)

Run pre-flight checks for every requested target repo **before** editing any files so a failure in one repo does not leave a half-completed multi-repo run:

1. Confirm the repo directory exists.
2. Confirm clean working tree: `git -C <repo> status --porcelain` must be empty.
3. Sync `main` with one network call; every later check before `push` stays local, so each repo makes only two SSH connections (`fetch` and `push`):
   ```bash
   git -C <repo> fetch --prune origin
   git -C <repo> checkout main
   git -C <repo> merge --ff-only origin/main
   ```
4. Derive `<first-name>` from `git -C <repo> config user.name` (first whitespace-separated token, lowercased, e.g. `Junjie Chen` -> `junjie`).
5. Compute `<version-with-hyphens>` by replacing `.` with `-` in `<version>` (e.g. `v2.3.17` -> `v2-3-17`) and build the branch name.
6. Confirm the branch does **not** already exist locally or on `origin` (the remote ref comes from the step 3 fetch); both commands must fail:
   ```bash
   git -C <repo> show-ref --verify --quiet "refs/heads/<branch>"
   git -C <repo> show-ref --verify --quiet "refs/remotes/origin/<branch>"
   ```
7. Inspect the target YAML file and confirm:
   - The file exists.
   - `deployer.version` and `deployer.gitlab.VERSION` exist (and `deployer.gitlab.CHANGE_NUMBER` exists for `prod`).
   - The file is **not** already at `<version>`.

Fail fast and stop if any pre-flight check fails.

### 3. Branch & Edit In Place

For each target repo:

1. Create and switch to the branch from `main`:
   ```bash
   git -C <repo> checkout -b "<branch>"
   ```
2. Edit the target YAML file **in place** (do not re-serialize the YAML; preserve all comments, blank lines, indentation, and quoting):
   - For `sit-m`: update `version:` under `deployer:` and `VERSION:` under `deployer.gitlab:` to `<version>`.
   - For `prod`: update `version:` under `deployer:`, `VERSION:` under `deployer.gitlab:`, and `CHANGE_NUMBER:` under `deployer.gitlab:` to `<CHG>`.

### 4. Mandatory Self-Review Before Committing

Before committing in each repo, run `git -C <repo> status --short` and `git -C <repo> diff` and carefully verify:

- Only the single expected YAML file is modified.
- Only the exact expected lines changed:
  - `sit-m`: exactly 2 lines (`version` and `VERSION`).
  - `prod`: exactly 3 lines (`version`, `VERSION`, and `CHANGE_NUMBER`).
- No unintended edits to formatting, indentation, quoting, comments, or unrelated keys.
- Branch name, commit message, MR title, and MR description match the exact templates (no `#` prefix anywhere).

If anything looks wrong, revert the file, switch back to `main`, delete the newly created local branch, and report the issue without pushing.

### 5. Commit, Push & Return to `main`

Once self-review passes, proceed automatically without pausing for confirmation:

```bash
git -C <repo> add "<target-file>"
git -C <repo> commit -m "<message>"
git -C <repo> push -u origin "<branch>" \
  -o merge_request.create \
  -o merge_request.target=main \
  -o "merge_request.title=<message>" \
  -o "merge_request.description=<message>"
```

- Do **not** pass `merge_request.draft` (MR must be ready for review).
- Do **not** pass `merge_request.remove_source_branch`.
- If `git push` fails, report the error verbatim without retrying blindly.
- After `git push` succeeds, switch back to `main`:
  ```bash
  git -C <repo> checkout main
  ```

### 6. Output

Report the Merge Request URL(s) extracted from GitLab's `git push` output (clearly labeled by environment if both `sit-m` and `prod` were created).
