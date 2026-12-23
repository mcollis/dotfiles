---
name: integration-workspace
description: Set up, project, and manage a shared Git integration workspace with nested child worktrees and git rerere conflict replay. Supports shared release workspaces (for example release/main integration) and multi-branch feature workspaces (for example feature-auth). Use when creating an integration workspace, attaching or re-parenting child worktrees, projecting specific branches or base-only views, overlaying uncommitted child edits, or retiring a workspace.
---

# Integration Workspace

Manages a long-lived Git integration worktree that projects one or more child branches onto a shared base ref via `git rerere`, while child worktrees stay clean and independently branched from their target base.

## Workspace Patterns

Two common patterns share the same script and `<git-dir>/workspace.json` metadata:

| Pattern | Display name example | Default `routing` | Default projection | Typical use |
| --- | --- | --- | --- | --- |
| **Shared release workspace** | `release/main integration` | `direct` | `--only <branch>` or `--base-only` | Independent branches sharing one workspace for builds or verification |
| **Multi-branch feature workspace** | `feature-auth` | `via-workspace` | `--all` | Related feature branches that must build and verify together |

- **`routing: direct`:** Work directly in each child worktree; project a child into the parent workspace when running shared checks or verification.
- **`routing: via-workspace`:** Route work through the parent workspace, delegating edits to child worktrees and running combined checks after syncing.

```text
release/main integration     (top-level: --no-parent, branch release-main-integration)
├── feat/login               (child: --parent-worktree <parent>, base origin/release/main)
└── fix/header               (child: --parent-worktree <parent>, base origin/release/main)
```

## 1. Create a Workspace and Attach Children

Pass `--setup run` when creating worktrees so repository setup hooks run automatically. Pass `--agent <agent>` when attaching an agent at creation so Orca opens the agent surface instead of a blank terminal tab.

### Create the parent workspace

1. Create the top-level worktree:
   ```bash
   orca worktree create [--environment <env>] --repo id:<repoId> \
     --name release-main-integration --branch release-main-integration \
     --base-branch origin/release/main --no-parent [--agent <agent>] --setup run --json
   ```
   For a multi-branch feature workspace, use a feature name and branch such as `--name feature-auth --branch feature-auth-integration`.
2. Set the sidebar display name:
   ```bash
   orca worktree set [--environment <env>] --worktree <selector> \
     --display-name 'release/main integration'
   ```
3. Initialize `<git-dir>/workspace.json` with a clean base-only sync:
   ```bash
   "$HOME/.agents/skills/integration-workspace/sync-workspace.sh" \
     --workspace <ws-path> --base origin/release/main --base-only \
     --label 'release/main integration' --routing direct
   ```
   For a multi-branch feature workspace, use `--label feature-auth --routing via-workspace` (and switch to `--all` once children exist).

### Add or re-parent child worktrees

- **Create a new child:**
  ```bash
  orca worktree create [--environment <env>] --repo id:<repoId> \
    --name feat-login --branch feat/login \
    --base-branch origin/release/main --parent-worktree <parent-selector> \
    [--agent <agent>] --setup run --json
  ```
- **Re-parent an existing standalone worktree:**
  ```bash
  orca worktree set [--environment <env>] --worktree <child-selector> \
    --parent-worktree <parent-selector>
  ```

## 2. Projecting Branches (`sync-workspace.sh`)

Run on the host where the worktrees live (pure Git; never pushes and never starts containers or dev servers):

```bash
SYNC="$HOME/.agents/skills/integration-workspace/sync-workspace.sh"

# Inspect saved mode, base, HEAD, dirty state, and lock (read-only)
"$SYNC" --workspace <ws-path> --status

# Reset cleanly to base (useful for clean baselines)
"$SYNC" --workspace <ws-path> --base-only

# Project one or more branches by short name or full branch name
"$SYNC" --workspace <ws-path> --only feat/login
"$SYNC" --workspace <ws-path> --only login,fix/header

# Project all non-archived Orca child worktrees
"$SYNC" --workspace <ws-path> --all [--orca-worktree <selector>] [--environment <env>]

# Overlay uncommitted tracked + untracked edits from projected worktrees (or explicit targets)
"$SYNC" --workspace <ws-path> --only feat/login --dirty
"$SYNC" --workspace <ws-path> --only feat/login --dirty /path/to/feat-login

# Re-run the saved projection from workspace.json with no mode flags
"$SYNC" --workspace <ws-path>

# Isolated check without overwriting saved workspace.json
"$SYNC" --workspace <ws-path> --only feat/login --no-save --exec '...'

# Discard unexpected local commits on the integration branch
"$SYNC" --workspace <ws-path> --force
```

Key behaviors:
- **Short key resolution:** Short names without `/` passed to `--only` or `--dirty` match `(^|/)<key>$` case-insensitively in `git worktree list --porcelain` first (excluding the workspace itself), then local `refs/heads/*`, failing clearly on zero or ambiguous matches.
- **Dirty overlay safety:** Overlaid untracked files are fingerprinted in `<git-dir>/dirty-untracked` and cleaned up on the next sync (refusing to delete files edited in place or overwrite pre-existing paths). Bare `--dirty` auto-resolves worktrees for all projected branches and refuses `--base-only` unless an explicit target is passed.
- **Conflict replay (`git rerere`):** Enables `rerere.enabled=true` and `rerere.autoupdate=true` in the workspace so shared-file conflict resolutions recorded once replay automatically. Pass `--abort-on-conflict` in unattended runs to abort and restore pre-sync `HEAD` without touching `workspace.json`.
- **Atomic metadata save:** Writes `<git-dir>/workspace.json` (`label`, `base_ref`, `mode`, `selected`, `routing`, `synced_head`) only after reset, merges, and overlay succeed (with `--no-save`, only `synced_head` is refreshed when `workspace.json` already exists).
- **Pure-Git guards:** Each sync configures `branch.<name>.pushRemote=no-push` and `branch.<name>.integrationWorkspace=true` in `.git/config`, installs a managed `<common-git-dir>/hooks/pre-commit` hook (`# managed-by: integration-workspace`; custom hooks without that marker are left untouched with a warning) that blocks direct commits on registered integration branches while allowing `MERGE_HEAD` conflict-resolution commits and `--no-verify` overrides, and verifies `HEAD` against `synced_head` before `git reset --hard` so unexpected commits are not discarded silently (override with `--force`).
- **Optional repo post-sync hook:** If `<workspace>/.agents/hooks/post-workspace-sync.sh` is executable, `sync-workspace.sh` invokes it right after syncing and overlaying dirty changes (before `--exec`) with `<ws-path>` and `<old_head>`, plus `EX_WS_DIRTY_MARKER` set to `<git-dir>/dirty-untracked`, so repositories can emit repo-specific rebuild or dependency notices. The hook also receives `EX_WS_SYNC_LOCK_HELD=1` (the workspace lock is already held; do not reacquire it), `EX_WS_MODE` (the mode run: `all`, `only`, or `base-only`), and `EX_WS_RESOLVED_BRANCHES` (newline-delimited branches actually merged in this run, empty for `base-only`; reflects the run itself, not saved `workspace.json`, so it is accurate under `--no-save`). `--exec <cmd>` receives the same `EX_WS_SYNC_LOCK_HELD`, `EX_WS_MODE`, and `EX_WS_RESOLVED_BRANCHES` values as the hook (the latter empty but set for `--base-only`).

## 3. Lifecycle and Retirement

- **Repo services:** Run any shared dev servers or watchers inside the parent workspace rather than starting duplicates inside child worktrees.
- **Removing merged children:** After a child branch merges into the base ref and its child worktree is removed, re-run `sync-workspace.sh` on the parent workspace so the merged code comes cleanly from the base ref.
- **Retiring a workspace:** Stop any repo dev services running in the workspace, remove it with `orca worktree rm`, and delete the local integration branch (`git branch -D <branch>`) so Git cleans up its `[branch "<branch>"]` config block automatically.
