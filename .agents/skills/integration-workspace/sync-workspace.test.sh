#!/usr/bin/env bash
# Hermetic tests for sync-workspace.sh covering
# sequential merges, git rerere replay, --abort-on-conflict restoration,
# workspace.json persistence/reuse, short-key resolution, --base-only,
# bare --dirty auto-resolution, mocked-orca --all, --no-save, --status,
# dirty preview safety guards, optional post-workspace-sync.sh hook invocation,
# and pure-Git commit/push/reset guards.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYNC="$SCRIPT_DIR/sync-workspace.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

ok()   { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

# Build a synthetic bare origin + main repo + 2 child branches + integration workspace.
git init --bare --quiet "$TMP/origin.git"
git clone --quiet "$TMP/origin.git" "$TMP/main"
git -C "$TMP/main" config user.name "Test User"
git -C "$TMP/main" config user.email "test@example.com"
git -C "$TMP/main" checkout -b release/main --quiet

printf 'line1\nline2\n' > "$TMP/main/shared.txt"
printf 'base\n' > "$TMP/main/a.txt"
printf 'base\n' > "$TMP/main/b.txt"
git -C "$TMP/main" add .
git -C "$TMP/main" commit --quiet -m "Initial base"
git -C "$TMP/main" push --quiet -u origin release/main

git -C "$TMP/main" worktree add --quiet -b release-main-integration "$TMP/ws" origin/release/main
git -C "$TMP/main" worktree add --quiet -b user/test/FEAT-1 "$TMP/wt1" origin/release/main
git -C "$TMP/main" worktree add --quiet -b user/test/FEAT-2 "$TMP/wt2" origin/release/main

printf 'from-wt1\n' > "$TMP/wt1/a.txt"
git -C "$TMP/wt1" add a.txt
git -C "$TMP/wt1" commit --quiet -m "FEAT-1 change"

printf 'from-wt2\n' > "$TMP/wt2/b.txt"
git -C "$TMP/wt2" add b.txt
git -C "$TMP/wt2" commit --quiet -m "FEAT-2 change"

ws_gd="$(git -C "$TMP/ws" rev-parse --git-dir)"

# Test 0: --status exits 1 on uninitialized workspace (missing workspace.json).
set +e
out="$("$SYNC" --workspace "$TMP/ws" --status 2>&1)"
rc=$?
set -e
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qi 'not initialized'; then
  ok "--status exits 1 when workspace.json is missing"
else
  fail "--status should exit 1 on uninitialized workspace (rc=$rc out=$out)"
fi

# Test 1: Clean non-overlapping merge of two child branches + workspace.json save.
out="$("$SYNC" --workspace "$TMP/ws" --base origin/release/main --label "release/main integration" --routing direct --only "user/test/FEAT-1,user/test/FEAT-2" --no-fetch)"
if [ "$(cat "$TMP/ws/a.txt")" = "from-wt1" ] \
  && [ "$(cat "$TMP/ws/b.txt")" = "from-wt2" ] \
  && [ -f "$ws_gd/workspace.json" ] \
  && [ "$(jq -r '.label' "$ws_gd/workspace.json")" = "release/main integration" ] \
  && [ "$(jq -r '.mode' "$ws_gd/workspace.json")" = "only" ] \
  && [ "$(jq -r '.routing' "$ws_gd/workspace.json")" = "direct" ] \
  && [ "$(jq -r '.selected | join(",")' "$ws_gd/workspace.json")" = "user/test/FEAT-1,user/test/FEAT-2" ]; then
  ok "clean multi-branch sync combines both child changes and saves workspace.json"
else
  fail "clean multi-branch sync did not combine files or save workspace.json ($out)"
fi

# Introduce an overlapping conflict on shared.txt between FEAT-1 and FEAT-2.
printf 'line1\nfrom-wt1\n' > "$TMP/wt1/shared.txt"
git -C "$TMP/wt1" add shared.txt
git -C "$TMP/wt1" commit --quiet -m "FEAT-1 shared edit"

printf 'line1\nfrom-wt2\n' > "$TMP/wt2/shared.txt"
git -C "$TMP/wt2" add shared.txt
git -C "$TMP/wt2" commit --quiet -m "FEAT-2 shared edit"

# Test 2: --abort-on-conflict restores pre-sync HEAD cleanly and leaves workspace.json untouched.
before_sha="$(git -C "$TMP/ws" rev-parse HEAD)"
before_meta="$(cat "$ws_gd/workspace.json")"
set +e
out="$("$SYNC" --workspace "$TMP/ws" --base origin/release/main --label "should-not-save" --only "user/test/FEAT-1,user/test/FEAT-2" --no-fetch --abort-on-conflict 2>&1)"
rc=$?
set -e
after_sha="$(git -C "$TMP/ws" rev-parse HEAD)"
if [ "$rc" -ne 0 ] \
  && [ "$before_sha" = "$after_sha" ] \
  && [ ! -f "$ws_gd/MERGE_HEAD" ] \
  && [ "$(cat "$ws_gd/workspace.json")" = "$before_meta" ]; then
  ok "--abort-on-conflict aborts, restores pre-sync HEAD, and does not update workspace.json"
else
  fail "--abort-on-conflict failed (rc=$rc before=$before_sha after=$after_sha out=$out)"
fi

# Test 3: Resolve conflict once without --abort-on-conflict so rerere records it,
# then advance release/main, rebase both children, and re-run sync-workspace.sh using saved state.
set +e
"$SYNC" --workspace "$TMP/ws" --base origin/release/main --only "user/test/FEAT-1,user/test/FEAT-2" --no-fetch >/dev/null 2>&1
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
  fail "expected conflict on first unrecorded overlapping merge"
fi
printf 'line1\nfrom-wt1\nfrom-wt2\n' > "$TMP/ws/shared.txt"
git -C "$TMP/ws" add shared.txt
git -C "$TMP/ws" commit --quiet --no-edit

# Advance upstream release/main on an unrelated file and rebase both children.
printf 'upstream\n' > "$TMP/main/upstream.txt"
git -C "$TMP/main" add upstream.txt
git -C "$TMP/main" commit --quiet -m "Upstream release commit"
git -C "$TMP/main" push --quiet origin release/main
git -C "$TMP/wt1" fetch --quiet origin release/main && git -C "$TMP/wt1" rebase --quiet origin/release/main
git -C "$TMP/wt2" fetch --quiet origin release/main && git -C "$TMP/wt2" rebase --quiet origin/release/main

# Re-run with NO mode and NO --base flags to test saved workspace.json reuse + rerere replay.
if "$SYNC" --workspace "$TMP/ws" --abort-on-conflict >/dev/null; then
  if [ "$(cat "$TMP/ws/upstream.txt")" = "upstream" ] && grep -qx 'from-wt2' "$TMP/ws/shared.txt"; then
    ok "git rerere auto-replays recorded resolution and reuses saved workspace.json"
  else
    fail "rerere sync missing expected content"
  fi
else
  fail "rerere sync failed to auto-resolve recorded conflict"
fi

# Test 4: --exec holds the per-workspace lock, sets EX_WS_SYNC_LOCK_HELD=1, and --status reports Lock held: yes.
status_inside="$TMP/status-inside.txt"
if "$SYNC" --workspace "$TMP/ws" --no-fetch --exec "test -d '${TMPDIR:-/tmp}/ex-ws-sync-ws.lock' && test \"\${EX_WS_SYNC_LOCK_HELD:-0}\" = 1 && '$SYNC' --workspace '$TMP/ws' --status > '$status_inside'" >/dev/null; then
  if [ ! -d "${TMPDIR:-/tmp}/ex-ws-sync-ws.lock" ] \
    && grep -Fxq 'Label: release/main integration' "$status_inside" \
    && grep -Fxq 'Base: origin/release/main' "$status_inside" \
    && grep -Fxq 'Mode: only' "$status_inside" \
    && grep -Fxq 'Routing: direct' "$status_inside" \
    && grep -Fxq 'Base ancestor: yes' "$status_inside" \
    && grep -Fxq 'Lock held: yes' "$status_inside"; then
    ok "--exec holds per-workspace lock (EX_WS_SYNC_LOCK_HELD=1), --status reports fields and lock"
  else
    fail "--exec or --status output unexpected: $(cat "$status_inside")"
  fi
else
  fail "--exec did not hold expected per-workspace lock"
fi

# Test 5: --dirty overlays tracked edits and untracked files, and a clean sync removes them.
printf 'dirty-wt1\n' > "$TMP/wt1/a.txt"
mkdir -p "$TMP/wt1/nested"
printf 'untracked-preview\n' > "$TMP/wt1/nested/preview.txt"

if "$SYNC" --workspace "$TMP/ws" --only "user/test/FEAT-1,user/test/FEAT-2" --no-fetch --dirty "$TMP/wt1" >/dev/null; then
  status_dirty="$("$SYNC" --workspace "$TMP/ws" --status)"
  if [ "$(cat "$TMP/ws/a.txt")" = "dirty-wt1" ] \
    && [ "$(cat "$TMP/ws/nested/preview.txt")" = "untracked-preview" ] \
    && [ -f "$ws_gd/dirty-untracked" ] \
    && grep -Fq '"nested/preview.txt"' "$ws_gd/dirty-untracked" \
    && printf '%s\n' "$status_dirty" | grep -Fxq 'Dirty tracked: 1' \
    && printf '%s\n' "$status_dirty" | grep -Fxq 'Dirty untracked: 1'; then
    ok "--dirty overlays tracked changes and untracked files into workspace and --status counts them"
  else
    fail "--dirty did not overlay expected files/marker or --status counts wrong ($status_dirty)"
  fi
else
  fail "--dirty sync failed"
fi

if "$SYNC" --workspace "$TMP/ws" --no-fetch >/dev/null; then
  if [ "$(cat "$TMP/ws/a.txt")" = "from-wt1" ] \
    && [ ! -e "$TMP/ws/nested/preview.txt" ] \
    && [ ! -f "$ws_gd/dirty-untracked" ] \
    && [ -z "$(git -C "$TMP/ws" status --porcelain --untracked-files=no)" ]; then
    ok "subsequent clean sync removes overlaid untracked files and restores clean state"
  else
    fail "subsequent clean sync left stale dirty preview state"
  fi
else
  fail "subsequent clean sync after --dirty failed"
fi

# Test 6: --dirty refuses to overwrite a pre-existing path in workspace and rolls back partial copy.
printf 'ws-original\n' > "$TMP/ws/z-collision.txt"
printf 'child-collision\n' > "$TMP/wt1/z-collision.txt"
set +e
out="$("$SYNC" --workspace "$TMP/ws" --no-fetch --dirty "$TMP/wt1" 2>&1)"
rc=$?
set -e
if [ "$rc" -ne 0 ] \
  && [ "$(cat "$TMP/ws/z-collision.txt")" = "ws-original" ] \
  && [ "$(cat "$TMP/wt1/z-collision.txt")" = "child-collision" ] \
  && [ "$(cat "$TMP/wt1/nested/preview.txt")" = "untracked-preview" ] \
  && [ "$(cat "$TMP/ws/a.txt")" = "from-wt1" ] \
  && [ ! -e "$TMP/ws/nested/preview.txt" ] \
  && [ ! -e "$ws_gd/dirty-untracked" ] \
  && printf '%s' "$out" | grep -Fq "$TMP/ws/z-collision.txt" \
  && printf '%s' "$out" | grep -Fq "$TMP/wt1/z-collision.txt"; then
  ok "--dirty refuses to overwrite pre-existing workspace path and rolls back partial copy"
else
  fail "--dirty collision guard failed (rc=$rc out=$out)"
fi
rm -f "$TMP/ws/z-collision.txt" "$TMP/wt1/z-collision.txt"

# Test 7: Preview sync protects existing files from reset and merge before the overlay.
"$SYNC" --workspace "$TMP/ws" --base origin/release/main^ --base-only --no-fetch --no-save >/dev/null
printf 'local-upstream\n' > "$TMP/ws/upstream.txt"
before_sha="$(git -C "$TMP/ws" rev-parse HEAD)"
if out="$("$SYNC" --workspace "$TMP/ws" --base origin/release/main --base-only --no-fetch --no-save --dirty "$TMP/wt1" 2>&1)"; then
  fail "preview reset should refuse to overwrite an untracked workspace file"
elif [ "$(cat "$TMP/ws/upstream.txt")" = "local-upstream" ] \
  && [ "$(git -C "$TMP/ws" rev-parse HEAD)" = "$before_sha" ] \
  && printf '%s' "$out" | grep -Fq "$TMP/ws/upstream.txt"; then
  ok "preview sync refuses to overwrite an untracked workspace file during reset"
else
  fail "preview reset guard failed: $out"
fi

exclude="$(git -C "$TMP/ws" rev-parse --path-format=absolute --git-path info/exclude)"
printf '\n/upstream.txt\n' >> "$exclude"
if out="$("$SYNC" --workspace "$TMP/ws" --base origin/release/main^ --only user/test/FEAT-1 --no-fetch --no-save --dirty "$TMP/wt1" 2>&1)"; then
  fail "preview merge should refuse to overwrite an ignored workspace file"
elif [ "$(cat "$TMP/ws/upstream.txt")" = "local-upstream" ] \
  && [ "$(git -C "$TMP/ws" rev-parse HEAD)" = "$before_sha" ] \
  && printf '%s' "$out" | grep -Fq 'upstream.txt'; then
  ok "preview sync refuses to overwrite an ignored workspace file during merge"
else
  fail "preview merge guard failed: $out"
fi
rm -f "$TMP/ws/upstream.txt"

# Test 8: Modified imported preview file is not silently deleted on subsequent sync.
"$SYNC" --workspace "$TMP/ws" --no-fetch --dirty "$TMP/wt1" >/dev/null
printf 'edited-in-ws\n' > "$TMP/ws/nested/preview.txt"
set +e
out="$("$SYNC" --workspace "$TMP/ws" --no-fetch 2>&1)"
rc=$?
set -e
if [ "$rc" -ne 0 ] \
  && [ "$(cat "$TMP/ws/nested/preview.txt")" = "edited-in-ws" ] \
  && [ -f "$ws_gd/dirty-untracked" ] \
  && printf '%s' "$out" | grep -Fq "$TMP/ws/nested/preview.txt" \
  && printf '%s' "$out" | grep -Fq "$TMP/wt1/nested/preview.txt"; then
  ok "clean sync refuses to delete modified preview file in workspace"
else
  fail "modified preview file guard failed (rc=$rc out=$out)"
fi
# Clean up the intentionally modified preview file for remaining tests.
rm -f "$TMP/ws/nested/preview.txt" "$ws_gd/dirty-untracked"

# Test 9: Bare --dirty auto-resolves worktrees for projected branches, and --only resolves short ticket keys.
"$SYNC" --workspace "$TMP/ws" --base origin/release/main --only feat-1 --dirty --no-fetch >/dev/null
if [ "$(cat "$TMP/ws/a.txt")" = "dirty-wt1" ] \
  && [ "$(cat "$TMP/ws/nested/preview.txt")" = "untracked-preview" ] \
  && [ "$(cat "$TMP/ws/b.txt")" = "base" ] \
  && [ "$(jq -r '.selected | join(",")' "$ws_gd/workspace.json")" = "user/test/FEAT-1" ]; then
  ok "--only resolves case-insensitive ticket key and bare --dirty auto-resolves its worktree"
else
  fail "short key or bare --dirty failed"
fi

# Clean wt1 dirty state for subsequent tests.
git -C "$TMP/wt1" checkout -- a.txt
rm -rf "$TMP/wt1/nested"

# Test 10: --only ticket key falls back to local refs/heads/*, fails on missing, fails on ambiguous.
git -C "$TMP/main" branch user/test/FEAT-LOCAL origin/release/main
"$SYNC" --workspace "$TMP/ws" --base origin/release/main --only FEAT-LOCAL --no-fetch --no-save >/dev/null
if [ "$(jq -r '.selected | join(",")' "$ws_gd/workspace.json")" = "user/test/FEAT-1" ]; then
  ok "--only resolves local-only refs/heads/* branch and --no-save preserves workspace.json"
else
  fail "--only local branch fallback or --no-save failed"
fi

set +e
out="$("$SYNC" --workspace "$TMP/ws" --only FEAT-MISSING --no-fetch 2>&1)"
rc=$?
set -e
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -Fq 'FEAT-MISSING'; then
  ok "--only fails clearly when ticket key matches 0 branches"
else
  fail "--only missing key check failed (rc=$rc out=$out)"
fi

git -C "$TMP/main" branch user/alice/FEAT-DUP origin/release/main
git -C "$TMP/main" branch user/bob/FEAT-DUP origin/release/main
set +e
out="$("$SYNC" --workspace "$TMP/ws" --only FEAT-DUP --no-fetch 2>&1)"
rc=$?
set -e
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qi 'ambiguous'; then
  ok "--only fails clearly when ticket key matches multiple branches"
else
  fail "--only ambiguous key check failed (rc=$rc out=$out)"
fi

# Test 11: --base-only resets cleanly to base and rejects bare --dirty.
set +e
out="$("$SYNC" --workspace "$TMP/ws" --base-only --dirty --no-fetch 2>&1)"
rc=$?
set -e
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -Fq -- '--base-only'; then
  ok "bare --dirty with --base-only errors cleanly"
else
  fail "bare --dirty with --base-only should fail (rc=$rc out=$out)"
fi

"$SYNC" --workspace "$TMP/ws" --base origin/release/main --base-only --no-fetch >/dev/null
if [ "$(git -C "$TMP/ws" rev-parse HEAD)" = "$(git -C "$TMP/ws" rev-parse origin/release/main)" ] \
  && [ "$(jq -r '.mode' "$ws_gd/workspace.json")" = "base-only" ] \
  && [ "$(jq -r '.selected | length' "$ws_gd/workspace.json")" = "0" ]; then
  ok "--base-only resets to base and saves mode=base-only with empty selected"
else
  fail "--base-only did not reset or save expected workspace.json"
fi

# Test 12: Mocked-orca --all discovers active non-archived children and skips archived children.
mkdir -p "$TMP/mock-bin"
cat > "$TMP/mock-bin/orca" <<'MOCK'
#!/usr/bin/env bash
case "$1 $2" in
  "worktree show")
    printf 'handshake noise\n{"result":{"worktree":{"worktreeId":"r1::ws","childWorktreeIds":["r1::wt1","r1::wt2","r1::arch"]}}}\n'
    ;;
  "worktree ps")
    if [ -n "${MOCK_PS:-}" ]; then printf '%s\n' "$MOCK_PS"; exit; fi
    cat <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"worktreeId":"r1::wt1","branch":"refs/heads/user/test/FEAT-1","isArchived":false},
  {"worktreeId":"r1::wt2","branch":"refs/heads/user/test/FEAT-2","isArchived":false},
  {"worktreeId":"r1::arch","branch":"refs/heads/user/test/FEAT-ARCHIVED","isArchived":true}
]}}
JSON
    ;;
esac
MOCK
chmod +x "$TMP/mock-bin/orca"

out="$(PATH="$TMP/mock-bin:$PATH" "$SYNC" --workspace "$TMP/ws" --base origin/release/main --all --routing via-workspace --no-fetch)"
if [ "$(cat "$TMP/ws/a.txt")" = "from-wt1" ] \
  && [ "$(cat "$TMP/ws/b.txt")" = "from-wt2" ] \
  && [ "$(jq -r '.mode' "$ws_gd/workspace.json")" = "all" ] \
  && [ "$(jq -r '.routing' "$ws_gd/workspace.json")" = "via-workspace" ] \
  && [ "$(jq -r '.selected | length' "$ws_gd/workspace.json")" = "0" ]; then
  ok "mocked-orca --all projects active non-archived children and saves mode=all"
else
  fail "mocked-orca --all failed ($out)"
fi

head_before_bad="$(git -C "$TMP/ws" rev-parse HEAD)"
for bad in '{"ok":false,"result":{"worktrees":[]}}' '{"ok":true,"result":{"truncated":true,"worktrees":[]}}'; do
  set +e
  out="$(MOCK_PS="$bad" PATH="$TMP/mock-bin:$PATH" "$SYNC" --workspace "$TMP/ws" --base origin/release/main --all --no-fetch 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -eq 1 ] && [ "$(git -C "$TMP/ws" rev-parse HEAD)" = "$head_before_bad" ] \
    && printf '%s' "$out" | grep -Fq 'unsuccessful or truncated'; then
    ok "--all fails closed: $bad"
  else
    fail "--all did not fail closed for $bad (rc=$rc out=$out)"
  fi
done

# Test 13: Optional .agents/hooks/post-workspace-sync.sh hook is skipped when absent
# and invoked with <ws-path>, <old_head>, and EX_WS_DIRTY_MARKER (before --exec) when executable.
if [ ! -e "$TMP/ws/.agents/hooks/post-workspace-sync.sh" ] \
  && "$SYNC" --workspace "$TMP/ws" --base origin/release/main --base-only --no-fetch >/dev/null; then
  ok "skips post-workspace-sync.sh cleanly when absent"
else
  fail "sync failed when post-workspace-sync.sh is absent"
fi

mkdir -p "$TMP/ws/.agents/hooks"
hook_log="$TMP/post-sync-hook.log"
cat > "$TMP/ws/.agents/hooks/post-workspace-sync.sh" <<HOOK
#!/usr/bin/env bash
set -euo pipefail
printf 'hook:%s|%s|%s\n' "\$1" "\$2" "\${EX_WS_DIRTY_MARKER:-}" >> "$hook_log"
HOOK
chmod +x "$TMP/ws/.agents/hooks/post-workspace-sync.sh"
printf 'hook-untracked\n' > "$TMP/wt1/hook-untracked.txt"
old_head_before_hook="$(git -C "$TMP/ws" rev-parse HEAD)"

out="$("$SYNC" --workspace "$TMP/ws" --only FEAT-1 --dirty --no-fetch --exec "printf 'exec\n' >> '$hook_log'")"
expected_hook_line="hook:$TMP/ws|$old_head_before_hook|$ws_gd/dirty-untracked"
if [ "$(sed -n '1p' "$hook_log")" = "$expected_hook_line" ] \
  && [ "$(sed -n '2p' "$hook_log")" = "exec" ]; then
  ok "invokes executable post-workspace-sync.sh with <ws-path>, <old_head>, and EX_WS_DIRTY_MARKER before --exec"
else
  fail "post-workspace-sync.sh hook log mismatch (expected '$expected_hook_line' then 'exec', got: $(cat "$hook_log"))"
fi
rm -f "$TMP/wt1/hook-untracked.txt"

# Hook receives lock-held flag, the actual run mode, and the actual resolved branches
# (newline-delimited), including under --no-save where workspace.json is stale.
cat > "$TMP/ws/.agents/hooks/post-workspace-sync.sh" <<HOOK
#!/usr/bin/env bash
set -euo pipefail
printf '%s|%s|%s\n' "\${EX_WS_SYNC_LOCK_HELD:-}" "\${EX_WS_MODE:-}" "\$(printf '%s' "\${EX_WS_RESOLVED_BRANCHES-unset}" | paste -sd, -)" > "$hook_log"
HOOK
chmod +x "$TMP/ws/.agents/hooks/post-workspace-sync.sh"

"$SYNC" --workspace "$TMP/ws" --only "FEAT-1,FEAT-2" --no-fetch >/dev/null
only_line="$(cat "$hook_log")"
"$SYNC" --workspace "$TMP/ws" --only FEAT-2 --no-fetch --no-save >/dev/null
no_save_line="$(cat "$hook_log")"
"$SYNC" --workspace "$TMP/ws" --base-only --no-fetch --no-save >/dev/null
base_only_line="$(cat "$hook_log")"
PATH="$TMP/mock-bin:$PATH" "$SYNC" --workspace "$TMP/ws" --all --no-fetch --no-save >/dev/null
all_line="$(cat "$hook_log")"
if [ "$only_line" = "1|only|user/test/FEAT-1,user/test/FEAT-2" ] \
  && [ "$no_save_line" = "1|only|user/test/FEAT-2" ] \
  && [ "$(jq -r '.selected | join(",")' "$ws_gd/workspace.json")" = "user/test/FEAT-1,user/test/FEAT-2" ] \
  && [ "$base_only_line" = "1|base-only|" ] \
  && [ "$all_line" = "1|all|user/test/FEAT-1,user/test/FEAT-2" ]; then
  ok "post-workspace-sync.sh sees EX_WS_SYNC_LOCK_HELD, EX_WS_MODE, and actual EX_WS_RESOLVED_BRANCHES (incl. --no-save)"
else
  fail "hook env mismatch (only='$only_line' no-save='$no_save_line' base-only='$base_only_line' all='$all_line')"
fi
rm -rf "$TMP/ws/.agents"

# --exec receives the same actual mode and resolved branches, not stale workspace.json.
exec_env='printf "%s|%s|%s\n" "${EX_WS_SYNC_LOCK_HELD:-}" "${EX_WS_MODE:-}" "$(printf "%s" "${EX_WS_RESOLVED_BRANCHES-unset}" | paste -sd, -)" > "'"$hook_log"'"'
"$SYNC" --workspace "$TMP/ws" --base-only --no-fetch --no-save --exec "$exec_env" >/dev/null
exec_base_line="$(cat "$hook_log")"
"$SYNC" --workspace "$TMP/ws" --only FEAT-2 --no-fetch --no-save --exec "$exec_env" >/dev/null
exec_only_line="$(cat "$hook_log")"
if [ "$exec_base_line" = "1|base-only|" ] && [ "$exec_only_line" = "1|only|user/test/FEAT-2" ]; then
  ok "--exec sees actual EX_WS_MODE and EX_WS_RESOLVED_BRANCHES under --no-save"
else
  fail "--exec env mismatch (base-only='$exec_base_line' only='$exec_only_line')"
fi

# Test 14: Guard 1 + Guard 2 config registry and managed pre-commit hook creation.
common_gd="$(git -C "$TMP/ws" rev-parse --git-common-dir)"
case "$common_gd" in
  /*) ;;
  *) common_gd="$TMP/ws/$common_gd" ;;
esac
hook_path="$common_gd/hooks/pre-commit"
if [ "$(git -C "$TMP/ws" config --get branch.release-main-integration.pushRemote)" = "no-push" ] \
  && [ "$(git -C "$TMP/ws" config --bool --get branch.release-main-integration.integrationWorkspace)" = "true" ] \
  && [ -x "$hook_path" ] \
  && grep -Fq '# managed-by: integration-workspace' "$hook_path"; then
  ok "registers pushRemote=no-push, integrationWorkspace=true, and managed pre-commit hook"
else
  fail "pure-Git branch registry or managed pre-commit hook missing"
fi

# Test 15: pre-commit blocks direct commits on integration branch, allows child worktree commits,
# and allows MERGE_HEAD conflict-resolution commits on integration branch.
"$SYNC" --workspace "$TMP/ws" --only FEAT-1 --no-fetch >/dev/null
printf 'accidental\n' > "$TMP/ws/direct.txt"
git -C "$TMP/ws" add direct.txt
set +e
out="$(git -C "$TMP/ws" commit -m "Accidental direct commit" 2>&1)"
rc=$?
set -e
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -Fq -- '--no-verify'; then
  ok "managed pre-commit hook blocks direct commit on integration branch"
else
  fail "expected managed pre-commit hook to block direct commit (rc=$rc out=$out)"
fi
git -C "$TMP/ws" reset --hard --quiet HEAD
rm -f "$TMP/ws/direct.txt"

printf 'child-direct\n' > "$TMP/wt2/child-only.txt"
git -C "$TMP/wt2" add child-only.txt
if git -C "$TMP/wt2" commit --quiet -m "Normal child commit"; then
  ok "managed pre-commit hook allows normal commits in child ticket worktrees"
else
  fail "managed pre-commit hook unexpectedly blocked child worktree commit"
fi

printf 'conflict-wt1\n' > "$TMP/wt1/hook-conflict.txt"
git -C "$TMP/wt1" add hook-conflict.txt
git -C "$TMP/wt1" commit --quiet -m "FEAT-1 conflict file"
printf 'conflict-wt2\n' > "$TMP/wt2/hook-conflict.txt"
git -C "$TMP/wt2" add hook-conflict.txt
git -C "$TMP/wt2" commit --quiet -m "FEAT-2 conflict file"
set +e
"$SYNC" --workspace "$TMP/ws" --only "FEAT-1,FEAT-2" --no-fetch >/dev/null 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ] && [ -f "$ws_gd/MERGE_HEAD" ]; then
  printf 'resolved\n' > "$TMP/ws/hook-conflict.txt"
  git -C "$TMP/ws" add hook-conflict.txt
  if git -C "$TMP/ws" commit --quiet --no-edit \
    && "$SYNC" --workspace "$TMP/ws" --no-fetch >/dev/null; then
    ok "managed pre-commit hook allows MERGE_HEAD conflict resolution commit and next sync succeeds"
  else
    fail "MERGE_HEAD conflict resolution commit or subsequent sync failed"
  fi
else
  fail "expected conflict with MERGE_HEAD for hook conflict test (rc=$rc)"
fi

# Test 16: git push on integration branch fails due to pushRemote=no-push.
set +e
out="$(git -C "$TMP/ws" push 2>&1)"
rc=$?
set -e
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -Fq 'no-push'; then
  ok "git push on integration branch fails due to pushRemote=no-push"
else
  fail "expected git push to fail via no-push (rc=$rc out=$out)"
fi

# Test 17: --no-verify commit triggers synced_head refusal (preserving commit), --status notes drift,
# and --force overrides and resets cleanly.
printf 'bypassed\n' > "$TMP/ws/bypassed.txt"
git -C "$TMP/ws" add bypassed.txt
git -C "$TMP/ws" commit --no-verify --quiet -m "Bypassed direct commit"
bypass_head="$(git -C "$TMP/ws" rev-parse HEAD)"
status_drift="$("$SYNC" --workspace "$TMP/ws" --status)"

set +e
out="$("$SYNC" --workspace "$TMP/ws" --no-fetch 2>&1)"
rc=$?
set -e
if [ "$rc" -ne 0 ] \
  && [ "$(git -C "$TMP/ws" rev-parse HEAD)" = "$bypass_head" ] \
  && [ -f "$TMP/ws/bypassed.txt" ] \
  && printf '%s' "$out" | grep -Fq -- '--force' \
  && printf '%s\n' "$status_drift" | grep -Fq 'Synced HEAD:' \
  && printf '%s\n' "$status_drift" | grep -Fq 'HEAD differs'; then
  ok "synced_head guard refuses reset after --no-verify commit and --status reports drift"
else
  fail "synced_head refusal or --status drift check failed (rc=$rc out=$out status=$status_drift)"
fi

if "$SYNC" --workspace "$TMP/ws" --no-fetch --force >/dev/null \
  && [ ! -e "$TMP/ws/bypassed.txt" ] \
  && [ "$(jq -r '.synced_head' "$ws_gd/workspace.json")" = "$(git -C "$TMP/ws" rev-parse HEAD)" ]; then
  status_clean="$("$SYNC" --workspace "$TMP/ws" --status)"
  if printf '%s\n' "$status_clean" | grep -Fq 'Synced HEAD:' \
    && ! printf '%s\n' "$status_clean" | grep -Fq 'HEAD differs'; then
    ok "--force discards unexpected commit and refreshes synced_head"
  else
    fail "--status still reports drift after --force ($status_clean)"
  fi
else
  fail "--force failed to reset bypassed commit or update synced_head"
fi

# Test 18: --no-save updates synced_head without changing saved mode/selected so next sync succeeds cleanly.
"$SYNC" --workspace "$TMP/ws" --only FEAT-1 --no-fetch >/dev/null
"$SYNC" --workspace "$TMP/ws" --base-only --no-fetch --no-save >/dev/null
base_only_head="$(git -C "$TMP/ws" rev-parse HEAD)"
if [ "$(jq -r '.mode' "$ws_gd/workspace.json")" = "only" ] \
  && [ "$(jq -r '.selected | join(",")' "$ws_gd/workspace.json")" = "user/test/FEAT-1" ] \
  && [ "$(jq -r '.synced_head' "$ws_gd/workspace.json")" = "$base_only_head" ] \
  && "$SYNC" --workspace "$TMP/ws" --no-fetch >/dev/null \
  && [ "$(cat "$TMP/ws/a.txt")" = "from-wt1" ]; then
  ok "--no-save updates synced_head while preserving saved mode/selected and next sync succeeds"
else
  fail "--no-save did not preserve config or refresh synced_head properly"
fi

# Test 19: Existing custom pre-commit hook without marker is preserved with a WARN line.
cat > "$hook_path" <<'CUSTOM'
#!/usr/bin/env bash
# custom user hook
exit 0
CUSTOM
chmod +x "$hook_path"
set +e
warn_err="$("$SYNC" --workspace "$TMP/ws" --no-fetch 2>&1 >/dev/null)"
rc=$?
set -e
if [ "$rc" -eq 0 ] \
  && printf '%s' "$warn_err" | grep -Fq 'WARN:' \
  && grep -Fq '# custom user hook' "$hook_path" \
  && ! grep -Fq '# managed-by: integration-workspace' "$hook_path"; then
  ok "preserves existing custom pre-commit hook without marker and emits WARN"
else
  fail "custom pre-commit hook preservation failed (rc=$rc err=$warn_err)"
fi

echo "Summary: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
