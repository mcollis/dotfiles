#!/usr/bin/env bash
# Reset an integration workspace onto its base ref and project selected or
# child ticket branches sequentially with git rerere so recorded shared-file
# resolutions replay automatically. Pure Git + <git-dir>/workspace.json; never
# pushes and never starts containers or dev servers.
set -euo pipefail

export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/Applications/Orca.app/Contents/Resources/bin:$HOME/.orca/cli/bin:$HOME/.local/bin"

usage() {
  cat <<'EOF'
Usage: sync-workspace.sh [options]

Options:
  --workspace <path>           Path to integration workspace (default: git rev-parse --show-toplevel)
  --base <ref>                 Base ref to reset onto, e.g. origin/main (optional if saved)
  --label <text>               Human label stored in workspace.json (default: saved or basename)
  --routing <mode>             Routing mode: direct or via-workspace (default: saved or direct)
  --all                        Project all non-archived Orca child branches (mutually exclusive)
  --only <tickets/branches>    Comma-separated ticket keys or branch names (mutually exclusive)
  --base-only                  Reset cleanly to base with no branches merged (mutually exclusive)
  --orca-worktree <selector>   Orca selector for --all discovery (default: path:<workspace>)
  --environment <env>          Orca environment for --all discovery (default: local)
  --dirty [targets]            Overlay uncommitted changes from worktree path, ticket key, or branch
                               (repeatable, comma-separated; omit value to auto-resolve projected)
  --no-save                    Run projection without changing saved config in workspace.json
  --no-fetch                   Skip fetching origin <base_branch>
  --force                      Discard unexpected local commits on the integration branch
  --abort-on-conflict          On unrecorded conflict, abort and restore pre-sync HEAD
  --exec <cmd>                 Run shell command while holding per-workspace lock
  --status                     Read-only status check (exit 0 if initialized, 1 if missing)
  -h, --help                   Show this help
EOF
}

WS=""
BASE_REF=""
LABEL=""
ROUTING=""
MODE=""
ONLY_CSV=""
ORCA_WT=""
ORCA_ENV="local"
DO_FETCH=1
DO_SAVE=1
FORCE=0
ABORT_ON_CONFLICT=0
STATUS_ONLY=0
EXEC_CMD=""
DIRTY_AUTO=0
DIRTY_TARGETS=()

set_mode() {
  local new_mode="$1"
  if [ -n "$MODE" ]; then
    echo "ERROR: --all, --only, and --base-only are mutually exclusive." >&2
    exit 2
  fi
  MODE="$new_mode"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --workspace) WS="${2:?missing value for --workspace}"; shift 2 ;;
    --base) BASE_REF="${2:?missing value for --base}"; shift 2 ;;
    --label) LABEL="${2:?missing value for --label}"; shift 2 ;;
    --routing) ROUTING="${2:?missing value for --routing}"; shift 2 ;;
    --all) set_mode "all"; shift ;;
    --only)
      set_mode "only"
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: --only requires a non-empty ticket key or branch list." >&2
        exit 2
      fi
      ONLY_CSV="$2"
      shift 2
      ;;
    --base-only) set_mode "base-only"; shift ;;
    --orca-worktree) ORCA_WT="${2:?missing value for --orca-worktree}"; shift 2 ;;
    --environment) ORCA_ENV="${2:?missing value for --environment}"; shift 2 ;;
    --dirty)
      if [ $# -lt 2 ] || [[ "$2" == -* ]]; then
        DIRTY_AUTO=1
        shift
      else
        OLD_IFS="$IFS"
        IFS=','
        for item in $2; do
          item="$(printf '%s' "$item" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
          [ -n "$item" ] && DIRTY_TARGETS+=("$item")
        done
        IFS="$OLD_IFS"
        shift 2
      fi
      ;;
    --no-save) DO_SAVE=0; shift ;;
    --no-fetch) DO_FETCH=0; shift ;;
    --force) FORCE=1; shift ;;
    --abort-on-conflict) ABORT_ON_CONFLICT=1; shift ;;
    --exec) EXEC_CMD="${2:?missing value for --exec}"; shift 2 ;;
    --status) STATUS_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ -n "$ROUTING" ] && [ "$ROUTING" != "direct" ] && [ "$ROUTING" != "via-workspace" ]; then
  echo "ERROR: --routing must be 'direct' or 'via-workspace', got '$ROUTING'." >&2
  exit 2
fi

if [ -z "$WS" ]; then
  if ! WS="$(git rev-parse --show-toplevel 2>/dev/null)"; then
    echo "ERROR: --workspace was not given and current directory is not a git worktree." >&2
    exit 1
  fi
fi

if [ ! -d "$WS" ]; then
  echo "ERROR: workspace not found: $WS" >&2
  exit 1
fi

git_dir_for() {
  local wt="$1" gd
  gd="$(git -C "$wt" rev-parse --git-dir)"
  case "$gd" in
    /*) printf '%s\n' "$gd" ;;
    *) printf '%s\n' "$wt/$gd" ;;
  esac
}

common_git_dir_for() {
  local wt="$1" gd
  gd="$(git -C "$wt" rev-parse --git-common-dir)"
  case "$gd" in
    /*) printf '%s\n' "$gd" ;;
    *) printf '%s\n' "$wt/$gd" ;;
  esac
}

has_in_progress_git_op() {
  local gd
  gd="$(git_dir_for "$1")"
  [ -d "$gd/rebase-merge" ] || [ -d "$gd/rebase-apply" ] || [ -f "$gd/MERGE_HEAD" ] || [ -f "$gd/CHERRY_PICK_HEAD" ]
}

WS_GIT_DIR="$(git_dir_for "$WS")"
WS_META="$WS_GIT_DIR/workspace.json"
DIRTY_MARKER="$WS_GIT_DIR/dirty-untracked"
CONFLICT_MARKER="$WS_GIT_DIR/conflict-sync"
WS_LOCK_DIR="${TMPDIR:-/tmp}/ex-ws-sync-$(basename "$WS").lock"

if [ "$STATUS_ONLY" -eq 1 ]; then
  if [ ! -f "$WS_META" ]; then
    echo "Workspace not initialized (missing $WS_META)"
    exit 1
  fi
  python3 - "$WS" "$WS_META" "$DIRTY_MARKER" "$WS_LOCK_DIR" <<'PY'
import json
import os
import subprocess
import sys

ws, meta_path, dirty_marker, lock_dir = sys.argv[1:5]

try:
    with open(meta_path, encoding="utf-8") as fh:
        meta = json.load(fh)
except (OSError, ValueError) as exc:
    sys.exit(f"ERROR: failed to read {meta_path}: {exc}")

label = meta.get("label", "")
base_ref = meta.get("base_ref", "")
mode = meta.get("mode", "")
selected = meta.get("selected") or []
routing = meta.get("routing", "")
synced_head = meta.get("synced_head", "")

head_branch = subprocess.run(
    ["git", "-C", ws, "symbolic-ref", "--quiet", "--short", "HEAD"],
    capture_output=True, text=True,
).stdout.strip() or "(detached)"
head_full = subprocess.run(
    ["git", "-C", ws, "rev-parse", "HEAD"],
    capture_output=True, text=True,
).stdout.strip()
head_short = subprocess.run(
    ["git", "-C", ws, "rev-parse", "--short", "HEAD"],
    capture_output=True, text=True,
).stdout.strip() or "(none)"

if synced_head:
    synced_short_proc = subprocess.run(
        ["git", "-C", ws, "rev-parse", "--short", synced_head],
        capture_output=True, text=True,
    )
    synced_short = synced_short_proc.stdout.strip() if synced_short_proc.returncode == 0 else synced_head[:11]
    if head_full and head_full != synced_head:
        synced_str = f"{synced_short} (HEAD differs)"
    else:
        synced_str = synced_short
else:
    synced_str = "(none)"

base_ancestor = "unknown"
if base_ref:
    verify = subprocess.run(
        ["git", "-C", ws, "rev-parse", "--verify", base_ref],
        capture_output=True, text=True,
    )
    if verify.returncode == 0:
        anc = subprocess.run(
            ["git", "-C", ws, "merge-base", "--is-ancestor", base_ref, "HEAD"],
            capture_output=True, text=True,
        )
        base_ancestor = "yes" if anc.returncode == 0 else "no"

tracked_out = subprocess.run(
    ["git", "-C", ws, "status", "--porcelain", "--untracked-files=no"],
    capture_output=True, text=True,
).stdout
tracked_dirty = len([ln for ln in tracked_out.splitlines() if ln.strip()])

untracked_dirty = 0
if os.path.isfile(dirty_marker):
    with open(dirty_marker, encoding="utf-8") as fh:
        untracked_dirty = sum(1 for ln in fh if ln.strip())

lock_held = "yes" if os.path.isdir(lock_dir) else "no"
selected_str = ", ".join(selected) if selected else "(none)"

print(f"Workspace: {ws}")
print(f"Label: {label}")
print(f"Base: {base_ref}")
print(f"Mode: {mode}")
print(f"Selected: {selected_str}")
print(f"Routing: {routing}")
print(f"HEAD: {head_branch} ({head_short})")
print(f"Synced HEAD: {synced_str}")
print(f"Base ancestor: {base_ancestor}")
print(f"Dirty tracked: {tracked_dirty}")
print(f"Dirty untracked: {untracked_dirty}")
print(f"Lock held: {lock_held}")
PY
  exit 0
fi

# Load saved workspace.json defaults if present.
SAVED_LABEL=""
SAVED_BASE=""
SAVED_MODE=""
SAVED_ROUTING=""
SAVED_SYNCED_HEAD=""
SAVED_SELECTED=()
if [ -f "$WS_META" ]; then
  meta_lines="$(
    python3 - "$WS_META" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        meta = json.load(fh)
except (OSError, ValueError) as exc:
    sys.exit(f"ERROR: invalid workspace.json ({sys.argv[1]}): {exc}")

for key in ("label", "base_ref", "mode", "routing", "synced_head"):
    val = meta.get(key)
    if isinstance(val, str):
        print(f"{key}\t{val}")
for item in meta.get("selected") or []:
    if isinstance(item, str) and item:
        print(f"selected\t{item}")
PY
  )"
  while IFS=$'\t' read -r key val; do
    case "$key" in
      label) SAVED_LABEL="$val" ;;
      base_ref) SAVED_BASE="$val" ;;
      mode) SAVED_MODE="$val" ;;
      routing) SAVED_ROUTING="$val" ;;
      synced_head) SAVED_SYNCED_HEAD="$val" ;;
      selected) [ -n "$val" ] && SAVED_SELECTED+=("$val") ;;
    esac
  done <<< "$meta_lines"
fi

[ -n "$BASE_REF" ] || BASE_REF="$SAVED_BASE"
[ -n "$LABEL" ] || LABEL="${SAVED_LABEL:-$(basename "$WS")}"
[ -n "$ROUTING" ] || ROUTING="${SAVED_ROUTING:-direct}"

REUSED_SAVED_MODE=0
if [ -z "$MODE" ]; then
  if [ -n "$SAVED_MODE" ]; then
    MODE="$SAVED_MODE"
    REUSED_SAVED_MODE=1
  else
    echo "ERROR: workspace is not initialized; pass --all, --only <tickets/branches>, or --base-only." >&2
    exit 2
  fi
fi

if [ -z "$BASE_REF" ]; then
  echo "ERROR: --base is required on an uninitialized workspace." >&2
  exit 2
fi

if [ "$MODE" != "all" ] && [ "$MODE" != "only" ] && [ "$MODE" != "base-only" ]; then
  echo "ERROR: unsupported workspace mode '$MODE' (expected all, only, or base-only)." >&2
  exit 2
fi

if [ "$MODE" = "base-only" ] && [ "$DIRTY_AUTO" -eq 1 ] && [ "${#DIRTY_TARGETS[@]}" -eq 0 ]; then
  echo "ERROR: --dirty without explicit targets cannot be used with --base-only." >&2
  exit 2
fi

WS_LOCK_ACQUIRED=0
cleanup_lock() {
  if [ "$WS_LOCK_ACQUIRED" -eq 1 ]; then
    rmdir "$WS_LOCK_DIR" 2>/dev/null || true
  fi
}
trap cleanup_lock EXIT

if [ "${EX_WS_SYNC_LOCK_HELD:-0}" != "1" ]; then
  if ! mkdir "$WS_LOCK_DIR" 2>/dev/null; then
    echo "ERROR: another sync/check holds $WS_LOCK_DIR" >&2
    exit 1
  fi
  WS_LOCK_ACQUIRED=1
fi

if has_in_progress_git_op "$WS"; then
  echo "ERROR: git operation already in progress in $WS" >&2
  exit 1
fi

dirty_untracked() {
  python3 - "$WS" "$DIRTY_MARKER" "$@" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile

ws, marker = map(Path, sys.argv[1:3])
action, *args = sys.argv[3:]


def git(directory, *args):
    return subprocess.check_output(["git", "-C", directory, *args])


def paths(output):
    return [os.fsdecode(path) for path in output.split(b"\0") if path]


def path_key(path):
    return path.casefold() if ignore_case else path


def check_parents(relative):
    for parent in reversed(Path(relative).parents):
        path = ws / parent
        if path.is_symlink() or (path.exists() and not path.is_dir()):
            raise ValueError(f"blocked by {path}")


def fingerprint(path):
    info = path.lstat()
    if stat.S_ISLNK(info.st_mode):
        digest = os.readlink(path)
    elif stat.S_ISREG(info.st_mode):
        hashed = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(65536), b""):
                hashed.update(block)
        digest = hashed.hexdigest()
    else:
        raise ValueError(f"unsupported file type: {path}")
    return [info.st_dev, info.st_ino, info.st_mode, info.st_mtime_ns, digest]


try:
    if action != "cleanup":
        config = subprocess.run(["git", "-C", ws, "config", "--bool", "--get", "core.ignorecase"],
                                stdout=subprocess.PIPE)
        ignore_case = config.stdout.strip() == b"true"
    if action == "cleanup":
        owned = []
        with marker.open() as records:
            for line in records:
                try:
                    relative, source, expected = json.loads(line)
                    if not relative or Path(relative).is_absolute() or ".." in Path(relative).parts:
                        raise ValueError("invalid preview path")
                except (ValueError, TypeError):
                    raise ValueError(f"cannot verify ownership of preview path {line.strip()!r} in {marker}")
                dest = ws / relative
                try:
                    check_parents(relative)
                    if not os.path.lexists(dest):
                        continue
                    if fingerprint(dest) != expected:
                        raise ValueError("path changed after import")
                except (OSError, ValueError) as error:
                    raise ValueError(f"refusing to remove {dest} (from {source}): {error}")
                owned.append(dest)
        for dest in owned:
            dest.unlink()
        marker.unlink()
    elif action == "guard-reset":
        # A hard reset can remove untracked and ignored obstructions.
        untracked = {
            path_key(path.rstrip("/")): path
            for path in paths(git(ws, "ls-files", "--others", "--directory", "--no-empty-directory", "-z"))
        }
        if untracked:
            directories = {}
            for path in untracked.values():
                for parent in Path(path).parents:
                    directories[path_key(str(parent))] = path
            for ref in args:
                for path in paths(git(ws, "ls-tree", "-r", "--name-only", "-z", ref)):
                    conflict = directories.get(path_key(path)) or untracked.get(path_key(path))
                    for parent in reversed(Path(path).parents):
                        entry = untracked.get(path_key(str(parent)))
                        if conflict or not entry:
                            continue
                        if entry.endswith("/"):
                            # Git lists wholly untracked directories without scanning their contents.
                            check_parents(path)
                            if os.path.lexists(ws / path):
                                conflict = path
                        else:
                            conflict = entry
                    if conflict:
                        raise ValueError(f"reset to {ref} would overwrite {ws / conflict} at {ws / path}")
    else:
        child = Path(args[0])
        tracked = {path_key(path) for path in paths(git(ws, "ls-files", "-z"))}
        for relative in paths(git(child, "ls-files", "--others", "--exclude-standard", "-z")):
            source, dest = child / relative, ws / relative
            try:
                check_parents(relative)
                if path_key(relative) in tracked or os.path.lexists(dest):
                    raise ValueError("destination already exists")
                if not (source.is_symlink() or source.is_file()):
                    raise ValueError("source is not a regular file or symlink")
                dest.parent.mkdir(parents=True, exist_ok=True)
                # Publish only after the copy is complete, without replacing an existing entry.
                with tempfile.TemporaryDirectory(dir=dest.parent) as directory:
                    staged = Path(directory) / "preview"
                    shutil.copy2(source, staged, follow_symlinks=False)
                    record = json.dumps([relative, str(source), fingerprint(staged)])
                    with marker.open("a") as records:
                        os.link(staged, dest, follow_symlinks=False)
                        try:
                            records.write(record + "\n")
                            records.flush()
                        except OSError:
                            dest.unlink()
                            raise
            except (OSError, ValueError) as error:
                raise ValueError(f"cannot import {source} into {dest}: {error}")
except (OSError, ValueError, subprocess.CalledProcessError) as error:
    sys.exit(f"ERROR: {error}")
PY
}

# Resolve a ticket key or full branch name to an exact local branch name.
resolve_only_branches() {
  python3 - "$WS" "$@" <<'PY'
import os
import re
import subprocess
import sys

ws = sys.argv[1]
tokens = sys.argv[2:]


def same_path(a, b):
    try:
        return os.path.samefile(a, b)
    except OSError:
        return os.path.realpath(a) == os.path.realpath(b)


def parse_worktrees():
    out = subprocess.check_output(["git", "-C", ws, "worktree", "list", "--porcelain"], text=True)
    entries = []
    cur = {}
    for line in out.splitlines():
        if not line.strip():
            if cur:
                entries.append(cur)
                cur = {}
            continue
        if line.startswith("worktree "):
            cur["path"] = line[len("worktree "):]
        elif line.startswith("branch refs/heads/"):
            cur["branch"] = line[len("branch refs/heads/"):]
    if cur:
        entries.append(cur)
    return entries


worktrees = parse_worktrees()
other_wt_branches = []
for entry in worktrees:
    p = entry.get("path", "")
    b = entry.get("branch", "")
    if p and b and not same_path(p, ws):
        if b not in other_wt_branches:
            other_wt_branches.append(b)

local_branches = [
    ln.strip()
    for ln in subprocess.check_output(
        ["git", "-C", ws, "for-each-ref", "--format=%(refname:short)", "refs/heads"],
        text=True,
    ).splitlines()
    if ln.strip()
]
local_set = set(local_branches)

resolved = []
for raw in tokens:
    token = raw.strip()
    if not token:
        continue
    if "/" in token:
        if token in local_set:
            branch = token
        else:
            sys.exit(f"ERROR: branch not found: {token}")
    else:
        pattern = re.compile(rf"(^|/){re.escape(token)}$", re.IGNORECASE)
        wt_matches = [b for b in other_wt_branches if pattern.search(b)]
        if len(wt_matches) == 1:
            branch = wt_matches[0]
        elif len(wt_matches) > 1:
            sys.exit(
                f"ERROR: ambiguous ticket key '{token}' matched multiple worktree branches: "
                + ", ".join(sorted(wt_matches))
            )
        else:
            ref_matches = [b for b in local_branches if pattern.search(b)]
            if len(ref_matches) == 1:
                branch = ref_matches[0]
            elif len(ref_matches) > 1:
                sys.exit(
                    f"ERROR: ambiguous ticket key '{token}' matched multiple local branches: "
                    + ", ".join(sorted(ref_matches))
                )
            else:
                sys.exit(f"ERROR: no local branch or worktree matched '{token}'")
    if branch not in resolved:
        resolved.append(branch)

for branch in resolved:
    print(branch)
PY
}

# Resolve explicit --dirty targets and/or auto-resolved projected branch worktrees.
resolve_dirty_worktrees() {
  python3 - "$WS" "$DIRTY_AUTO" "$1" "${@:2}" <<'PY'
import os
import re
import subprocess
import sys

ws = sys.argv[1]
dirty_auto = sys.argv[2] == "1"
projected_count = int(sys.argv[3])
projected_branches = sys.argv[4 : 4 + projected_count]
explicit_targets = sys.argv[4 + projected_count :]


def same_path(a, b):
    try:
        return os.path.samefile(a, b)
    except OSError:
        return os.path.realpath(a) == os.path.realpath(b)


out = subprocess.check_output(["git", "-C", ws, "worktree", "list", "--porcelain"], text=True)
worktrees = []
cur = {}
for line in out.splitlines():
    if not line.strip():
        if cur:
            worktrees.append(cur)
            cur = {}
        continue
    if line.startswith("worktree "):
        cur["path"] = line[len("worktree "):]
    elif line.startswith("branch refs/heads/"):
        cur["branch"] = line[len("branch refs/heads/"):]
if cur:
    worktrees.append(cur)

other_wts = [e for e in worktrees if e.get("path") and not same_path(e["path"], ws)]
branch_to_path = {e["branch"]: e["path"] for e in other_wts if e.get("branch")}

resolved_paths = []


def add_path(p):
    for existing in resolved_paths:
        if same_path(existing, p):
            return
    resolved_paths.append(p)


for target in explicit_targets:
    if os.path.isdir(target):
        add_path(target)
        continue
    if target in branch_to_path:
        add_path(branch_to_path[target])
        continue
    if "/" not in target:
        pattern = re.compile(rf"(^|/){re.escape(target)}$", re.IGNORECASE)
        matches = [e for e in other_wts if e.get("branch") and pattern.search(e["branch"])]
        if len(matches) == 1:
            add_path(matches[0]["path"])
            continue
        if len(matches) > 1:
            names = ", ".join(sorted(m["branch"] for m in matches))
            sys.exit(f"ERROR: ambiguous --dirty target '{target}' matched multiple worktrees: {names}")
    sys.exit(f"ERROR: --dirty target is not a worktree path or checked-out branch/ticket: {target}")

if dirty_auto:
    auto_found = 0
    for branch in projected_branches:
        path = branch_to_path.get(branch)
        if path:
            add_path(path)
            auto_found += 1
        else:
            print(f"WARN: no checked-out worktree found for projected branch {branch}", file=sys.stderr)
    if auto_found == 0 and not explicit_targets:
        sys.exit("ERROR: --dirty found no checked-out worktrees for projected branches")

for path in resolved_paths:
    print(path)
PY
}

CHILDREN=()
SELECTED_FOR_SAVE=()

case "$MODE" in
  base-only)
    ;;
  only)
    RAW_ONLY=()
    if [ "$REUSED_SAVED_MODE" -eq 1 ]; then
      RAW_ONLY=("${SAVED_SELECTED[@]+"${SAVED_SELECTED[@]}"}")
    else
      OLD_IFS="$IFS"
      IFS=','
      for item in $ONLY_CSV; do
        item="$(printf '%s' "$item" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        [ -n "$item" ] && RAW_ONLY+=("$item")
      done
      IFS="$OLD_IFS"
    fi
    if [ "${#RAW_ONLY[@]}" -eq 0 ]; then
      echo "ERROR: --only requires at least one ticket key or branch name." >&2
      exit 2
    fi
    resolved_only="$(resolve_only_branches "${RAW_ONLY[@]}")"
    while IFS= read -r branch; do
      [ -n "$branch" ] && CHILDREN+=("$branch")
    done <<< "$resolved_only"
    SELECTED_FOR_SAVE=("${CHILDREN[@]}")
    ;;
  all)
    [ -n "$ORCA_WT" ] || ORCA_WT="path:$WS"
    ORCA_BIN="$(command -v orca || true)"
    if [ -z "$ORCA_BIN" ] && [ -n "${ORCA_CLI_BIN_DIR:-}" ] && [ -x "$ORCA_CLI_BIN_DIR/orca" ]; then
      ORCA_BIN="$ORCA_CLI_BIN_DIR/orca"
    elif [ -z "$ORCA_BIN" ] && [ -x "/Applications/Orca.app/Contents/Resources/bin/orca" ]; then
      ORCA_BIN="/Applications/Orca.app/Contents/Resources/bin/orca"
    elif [ -z "$ORCA_BIN" ] && [ -x "$HOME/.orca/cli/bin/orca" ]; then
      ORCA_BIN="$HOME/.orca/cli/bin/orca"
    fi
    if [ -z "$ORCA_BIN" ] || ! [ -x "$ORCA_BIN" ] || ! command -v jq >/dev/null 2>&1; then
      echo "ERROR: --all requires orca and jq on PATH." >&2
      exit 1
    fi
    PS_JSON="$("$ORCA_BIN" worktree ps --environment "$ORCA_ENV" --json | awk '/^\{/{p=1} p')"
    if ! jq -se 'length == 1 and .[0].ok == true and .[0].result.truncated != true' <<<"$PS_JSON" >/dev/null 2>&1; then
      echo "ERROR: --all got an unsuccessful or truncated orca worktree ps answer." >&2
      exit 1
    fi
    WS_JSON="$("$ORCA_BIN" worktree show --environment "$ORCA_ENV" --worktree "$ORCA_WT" --json | awk '/^\{/{p=1} p')"
    discovered_all="$(
      jq -rn --argjson ws "$WS_JSON" --argjson ps "$PS_JSON" '
        ($ws.result.worktree.childWorktreeIds // []) as $ids
        | $ps.result.worktrees[]
        | select((.worktreeId as $w | $ids | index($w)) != null)
        | select(.isArchived == false)
        | (.branch // "")
        | sub("^refs/heads/"; "")
        | select(length > 0)
      ' | sort
    )"
    while IFS= read -r branch; do
      [ -n "$branch" ] && CHILDREN+=("$branch")
    done <<< "$discovered_all"
    ;;
esac

INCLUDE_DIRTY=()
if [ "$DIRTY_AUTO" -eq 1 ] || [ "${#DIRTY_TARGETS[@]}" -gt 0 ]; then
  resolved_dirty="$(
    resolve_dirty_worktrees "${#CHILDREN[@]}" \
      "${CHILDREN[@]+"${CHILDREN[@]}"}" \
      "${DIRTY_TARGETS[@]+"${DIRTY_TARGETS[@]}"}"
  )"
  while IFS= read -r dir; do
    [ -n "$dir" ] && INCLUDE_DIRTY+=("$dir")
  done <<< "$resolved_dirty"
fi

if [ "$DO_FETCH" -eq 1 ]; then
  case "$BASE_REF" in
    origin/*)
      base_branch="${BASE_REF#origin/}"
      git -C "$WS" fetch --quiet origin "$base_branch"
      ;;
  esac
fi

target_sha="$(git -C "$WS" rev-parse --verify "$BASE_REF")"
target_short="$(git -C "$WS" rev-parse --short "$target_sha")"
old_head="$(git -C "$WS" rev-parse HEAD)"

matches_conflict_sync() {
  local head_sha="$1" conflict_base="" conflict_merge="" p1="" p2=""
  [ -f "$CONFLICT_MARKER" ] || return 1
  IFS=$'\t' read -r conflict_base conflict_merge < "$CONFLICT_MARKER" || return 1
  [ -n "$conflict_base" ] || return 1
  if [ "$head_sha" = "$conflict_base" ]; then
    return 0
  fi
  if [ -n "$conflict_merge" ]; then
    p1="$(git -C "$WS" rev-parse --verify "${head_sha}^1" 2>/dev/null || true)"
    p2="$(git -C "$WS" rev-parse --verify "${head_sha}^2" 2>/dev/null || true)"
    if [ "$p1" = "$conflict_base" ] && [ "$p2" = "$conflict_merge" ] \
      && ! git -C "$WS" rev-parse --verify "${head_sha}^3" >/dev/null 2>&1; then
      return 0
    fi
  fi
  return 1
}

record_conflict_sync() {
  local base_sha merge_sha=""
  base_sha="$(git -C "$WS" rev-parse HEAD)"
  if [ -f "$WS_GIT_DIR/MERGE_HEAD" ]; then
    merge_sha="$(git -C "$WS" rev-parse MERGE_HEAD 2>/dev/null || true)"
  fi
  printf '%s\t%s\n' "$base_sha" "$merge_sha" > "$CONFLICT_MARKER"
}

update_synced_head_only() {
  local head_sha
  [ -f "$WS_META" ] || return 0
  head_sha="$(git -C "$WS" rev-parse HEAD)"
  python3 - "$WS_META" "$head_sha" <<'PY'
import json
import os
import sys
import tempfile

meta_path, synced_head = sys.argv[1:3]
with open(meta_path, encoding="utf-8") as fh:
    payload = json.load(fh)
payload["synced_head"] = synced_head
parent = os.path.dirname(meta_path)
fd, tmp_path = tempfile.mkstemp(prefix=".workspace.json.", dir=parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(payload, fh, indent=2)
        fh.write("\n")
    os.replace(tmp_path, meta_path)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PY
}

install_git_guards() {
  local ws_branch common_git_dir hooks_dir hook_path tmp_hook
  ws_branch="$(git -C "$WS" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
  if [ -n "$ws_branch" ]; then
    git -C "$WS" config "branch.$ws_branch.pushRemote" no-push
    git -C "$WS" config "branch.$ws_branch.integrationWorkspace" true
  fi

  common_git_dir="$(common_git_dir_for "$WS")"
  hooks_dir="$common_git_dir/hooks"
  hook_path="$hooks_dir/pre-commit"
  if [ -L "$hook_path" ] || [ -e "$hook_path" ]; then
    if [ -L "$hook_path" ] || [ ! -f "$hook_path" ] || ! grep -Fq '# managed-by: integration-workspace' "$hook_path" 2>/dev/null; then
      echo "WARN: existing custom pre-commit hook at $hook_path does not contain '# managed-by: integration-workspace'; leaving untouched." >&2
      return 0
    fi
  fi

  mkdir -p "$hooks_dir"
  tmp_hook="$(mktemp "$hooks_dir/.pre-commit.XXXXXX")"
  cat > "$tmp_hook" <<'HOOK'
#!/usr/bin/env bash
# managed-by: integration-workspace
set -euo pipefail

git_dir="$(git rev-parse --git-dir 2>/dev/null || true)"
if [ -n "$git_dir" ] && [ -f "$git_dir/MERGE_HEAD" ]; then
  exit 0
fi

branch="$(git symbolic-ref --quiet --short HEAD 2>/dev/null)" || exit 0
if [ "$(git config --bool --get "branch.$branch.integrationWorkspace" 2>/dev/null || true)" = "true" ]; then
  echo "ERROR: refusing direct commit on integration workspace branch '$branch'." >&2
  echo "Commit in the child ticket worktree instead, then re-run sync-workspace.sh (or pass --no-verify to override)." >&2
  exit 1
fi
HOOK
  chmod 0755 "$tmp_hook"
  mv -f "$tmp_hook" "$hook_path"
}

if [ -n "$SAVED_SYNCED_HEAD" ] && [ "$old_head" != "$SAVED_SYNCED_HEAD" ] && [ "$FORCE" -eq 0 ]; then
  if ! matches_conflict_sync "$old_head"; then
    echo "ERROR: HEAD (${old_head:0:11}) differs from synced_head (${SAVED_SYNCED_HEAD:0:11}) in $(basename "$WS"); refusing to reset and discard unexpected commits. Inspect or cherry-pick them into a child ticket worktree, or re-run with --force to discard." >&2
    exit 1
  fi
fi

git -C "$WS" config rerere.enabled true
git -C "$WS" config rerere.autoupdate true

[ ! -f "$DIRTY_MARKER" ] || dirty_untracked cleanup
if [ "${#INCLUDE_DIRTY[@]}" -gt 0 ]; then
  dirty_untracked guard-reset "$target_sha" "$old_head"
  for dir in "${INCLUDE_DIRTY[@]}"; do
    if [ "$(git -C "$dir" rev-parse --show-prefix --is-inside-work-tree 2>/dev/null)" != $'\ntrue' ] \
      || [ "$dir" -ef "$WS" ]; then
      echo "ERROR: --dirty path is not a separate git worktree root: $dir" >&2
      exit 1
    fi
  done
fi
install_git_guards
git -C "$WS" reset --hard --quiet "$target_sha"

merge_options=()
if [ "${#INCLUDE_DIRTY[@]}" -gt 0 ]; then
  merge_options+=(--no-overwrite-ignore)
fi
merged_count=0
MERGED_BRANCHES=()
for branch in "${CHILDREN[@]+"${CHILDREN[@]}"}"; do
  if ! git -C "$WS" rev-parse --verify "$branch" >/dev/null 2>&1; then
    echo "WARN: branch not found, skipping: $branch" >&2
    continue
  fi
  if merge_output="$(git -C "$WS" merge --no-edit --quiet "${merge_options[@]+"${merge_options[@]}"}" "$branch" 2>&1)"; then
    merged_count=$((merged_count + 1))
    MERGED_BRANCHES+=("$branch")
    continue
  fi
  if [ "${#INCLUDE_DIRTY[@]}" -gt 0 ] && [ ! -f "$WS_GIT_DIR/MERGE_HEAD" ]; then
    printf 'ERROR: merge of %s into %s failed before starting:\n%s\n' "$branch" "$WS" "$merge_output" >&2
    if [ "$ABORT_ON_CONFLICT" -eq 1 ]; then
      git -C "$WS" reset --keep --quiet "$old_head"
    else
      rm -f "$CONFLICT_MARKER"
      update_synced_head_only
    fi
    exit 1
  fi

  # With rerere.autoupdate=true, rerere may have resolved and staged every file.
  unresolved="$(git -C "$WS" diff --name-only --diff-filter=U 2>/dev/null || true)"
  if [ -z "$unresolved" ]; then
    git -C "$WS" commit --no-edit --quiet
    merged_count=$((merged_count + 1))
    MERGED_BRANCHES+=("$branch")
    continue
  fi

  conflict_list="$(printf '%s\n' "$unresolved" | tr '\n' ',' | sed 's/,$//' | sed 's/,/, /g')"
  if [ "$ABORT_ON_CONFLICT" -eq 1 ]; then
    git -C "$WS" merge --abort >/dev/null 2>&1 || true
    if [ "${#INCLUDE_DIRTY[@]}" -gt 0 ]; then
      git -C "$WS" reset --keep --quiet "$old_head"
    else
      git -C "$WS" reset --hard --quiet "$old_head"
    fi
    echo "CONFLICT merging $branch into $(basename "$WS") (aborted, restored ${old_head:0:11}; files: $conflict_list)"
    exit 1
  else
    record_conflict_sync
    echo "CONFLICT merging $branch into $(basename "$WS") (resolve and commit once so git rerere records it; files: $conflict_list)"
    exit 1
  fi
done

new_head="$(git -C "$WS" rev-parse HEAD)"
new_short="$(git -C "$WS" rev-parse --short "$new_head")"
if git -C "$WS" diff --check >/dev/null 2>&1; then
  echo "Synced $(basename "$WS") onto $target_short ($merged_count branch(es) merged -> $new_short; diff --check ok)"
else
  rm -f "$CONFLICT_MARKER"
  update_synced_head_only
  echo "Synced $(basename "$WS") onto $target_short ($merged_count branch(es) merged -> $new_short; diff --check FAILED)" >&2
  exit 1
fi

if [ "${#INCLUDE_DIRTY[@]}" -gt 0 ]; then
  patch_dir="$(mktemp -d "${TMPDIR:-/tmp}/ex-ws-dirty-patch.XXXXXX")"
  trap 'rm -rf -- "$patch_dir"; cleanup_lock' EXIT
  applied=()

  abort_overlay() {
    local i
    [ ! -f "$DIRTY_MARKER" ] || dirty_untracked cleanup
    for ((i=${#applied[@]}-1; i>=0; i--)); do
      git -C "$WS" apply --reverse --whitespace=nowarn "${applied[i]}"
    done
    if [ "$ABORT_ON_CONFLICT" -eq 1 ]; then
      git -C "$WS" reset --keep --quiet "$old_head"
    else
      rm -f "$CONFLICT_MARKER"
      update_synced_head_only
    fi
    exit 1
  }

  for dir in "${INCLUDE_DIRTY[@]}"; do
    patch_file="$patch_dir/${#applied[@]}.patch"
    if ! git -C "$dir" diff HEAD --no-ext-diff --binary > "$patch_file" \
      || { [ -s "$patch_file" ] && ! git -C "$WS" apply --whitespace=nowarn "$patch_file"; }; then
      echo "ERROR: failed to overlay uncommitted changes from $dir into $WS" >&2
      abort_overlay
    fi
    if [ -s "$patch_file" ]; then
      applied+=("$patch_file")
    fi
  done
  for dir in "${INCLUDE_DIRTY[@]}"; do
    dirty_untracked import "$dir" || abort_overlay
  done
  echo "Overlaid dirty changes from ${#INCLUDE_DIRTY[@]} worktree(s) into $(basename "$WS")"
fi

rm -f "$CONFLICT_MARKER"
if [ "$DO_SAVE" -eq 1 ]; then
  python3 - "$WS_META" "$LABEL" "$BASE_REF" "$MODE" "$ROUTING" "$new_head" "${SELECTED_FOR_SAVE[@]+"${SELECTED_FOR_SAVE[@]}"}" <<'PY'
import json
import os
import sys
import tempfile

meta_path, label, base_ref, mode, routing, synced_head = sys.argv[1:7]
selected = sys.argv[7:]
payload = {
    "label": label,
    "base_ref": base_ref,
    "mode": mode,
    "selected": selected,
    "routing": routing,
    "synced_head": synced_head,
}
parent = os.path.dirname(meta_path)
fd, tmp_path = tempfile.mkstemp(prefix=".workspace.json.", dir=parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(payload, fh, indent=2)
        fh.write("\n")
    os.replace(tmp_path, meta_path)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PY
else
  update_synced_head_only
fi

resolved_branches="$(printf '%s\n' "${MERGED_BRANCHES[@]+"${MERGED_BRANCHES[@]}"}")"

if [ -x "$WS/.agents/hooks/post-workspace-sync.sh" ]; then
  EX_WS_SYNC_LOCK_HELD=1 EX_WS_MODE="$MODE" EX_WS_RESOLVED_BRANCHES="$resolved_branches" \
    EX_WS_DIRTY_MARKER="$DIRTY_MARKER" "$WS/.agents/hooks/post-workspace-sync.sh" "$WS" "$old_head"
fi

if [ -n "$EXEC_CMD" ]; then
  EX_WS_SYNC_LOCK_HELD=1 EX_WS_MODE="$MODE" EX_WS_RESOLVED_BRANCHES="$resolved_branches" \
    bash -c "$EXEC_CMD"
fi
