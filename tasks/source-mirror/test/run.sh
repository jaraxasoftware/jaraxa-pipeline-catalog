#!/usr/bin/env bash
# Tests for tasks/source-mirror/sync.yaml: runs the step script against throwaway
# repositories served over HTTP with basic auth.
#
# Usage: tasks/source-mirror/test/run.sh
#   SYNC_IMAGE=<image>  run the step script inside that image (needs docker), e.g. the
#                       image the task declares, instead of with the local sh.
# Needs: git, python3, yq (mikefarah v4).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TASK="$HERE/../sync.yaml"
TMP="$(mktemp -d)"
SERVER_PID=""
PASSED=0
FAILED=0

USERNAME="mirror-bot"
PASSWORD="s3cr3t-token-value"

cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

ok()   { PASSED=$((PASSED + 1)); echo "  ok    $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL  $1"; [ -z "${2:-}" ] || echo "        $2"; }
check() { # check <description> <command...>
  local description="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$description"; else fail "$description" "command: $*"; fi
}
check_not() {
  local description="$1"; shift
  if "$@" >/dev/null 2>&1; then fail "$description" "command succeeded: $*"; else ok "$description"; fi
}

# --- isolated git environment -------------------------------------------------------------
export HOME="$TMP/home"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
export GIT_TERMINAL_PROMPT=0
mkdir -p "$HOME" "$TMP/hooks" "$TMP/remote"
git config --global user.name "test"
git config --global user.email "test@example.test"
git config --global init.defaultBranch main
# The git-clone step of the pipelines leaves this helper configured: the sync must not
# store the mirror credential through it.
git config --global credential.helper store
git config --global core.hooksPath "$TMP/hooks"

# --- the step script ----------------------------------------------------------------------
[ -f "$TASK" ] || { echo "missing $TASK"; exit 1; }
yq '.spec.steps[0].script' "$TASK" > "$TMP/sync.sh"
SYNC_IMAGE_DECLARED="$(yq '.spec.steps[0].image' "$TASK")"

# --- mirror served over HTTP --------------------------------------------------------------
MIRROR="$TMP/remote/mirror.git"
new_mirror() {
  rm -rf "$MIRROR" "$TMP/seed"
  git init -q --bare "$MIRROR"
  git -C "$MIRROR" config http.receivepack true
  git init -q "$TMP/seed"
  mkdir -p "$TMP/seed/other" "$TMP/seed/repoA/src"
  echo keep > "$TMP/seed/other/keep.txt"
  echo stale > "$TMP/seed/repoA/stale.txt"
  echo old > "$TMP/seed/repoA/src/app.txt"
  git -C "$TMP/seed" add -A
  git -C "$TMP/seed" commit -q -m "seed"
  git -C "$TMP/seed" push -q "$MIRROR" main
}
mirror_files() { git --git-dir="$MIRROR" ls-tree -r --name-only main; }
mirror_has()   { mirror_files | grep -Fxq -- "$1"; }
mirror_head()  { git --git-dir="$MIRROR" rev-parse main; }
mirror_count() { git --git-dir="$MIRROR" rev-list --count main; }

python3 "$HERE/git_http_server.py" "$TMP/remote" "$USERNAME" "$PASSWORD" "$TMP/port" &
SERVER_PID=$!
for _ in $(seq 50); do [ -s "$TMP/port" ] && break; sleep 0.1; done
URL="http://127.0.0.1:$(cat "$TMP/port")/mirror.git"

# --- source repository fixture ------------------------------------------------------------
new_source() { # new_source <dir>
  local dir="$1"
  rm -rf "$dir"
  git init -q "$dir"
  mkdir -p "$dir/src" "$dir/charts"
  echo new > "$dir/src/app.txt"
  echo notes > "$dir/src/notes.md"
  echo spaced > "$dir/src/with space.txt"
  echo binary > "$dir/src/build.bin"
  printf '#!/bin/sh\n' > "$dir/src/tool.sh"; chmod +x "$dir/src/tool.sh"
  echo chart > "$dir/charts/Chart.yaml"
  echo readme > "$dir/README.md"
  echo 'FROM scratch' > "$dir/Dockerfile"
  echo '*.bin' > "$dir/.gitignore"
  cat > "$dir/.source-mirror" <<'EOF'
# test manifest
include src
include Dockerfile
include .gitignore

exclude charts
exclude README.md
exclude-pattern **/*.md
EOF
  git -C "$dir" add -A
  git -C "$dir" add -f src/build.bin
  git -C "$dir" commit -q -m "source"
}

run_sync() { # run_sync <source-dir> [VAR=value...]; output in $TMP/out, exit status returned
  local dir="$1"; shift
  local -a vars=(
    "HOME=$HOME" "GIT_CONFIG_GLOBAL=$GIT_CONFIG_GLOBAL" "GIT_CONFIG_NOSYSTEM=1"
    "REPO_NAME=repoA" "VERSION=1.2.3"
    "SOURCE_MIRROR_URL=$URL" "SOURCE_MIRROR_USERNAME=$USERNAME" "SOURCE_MIRROR_PASSWORD=$PASSWORD"
    "$@"
  )
  if [ -n "${SYNC_IMAGE:-}" ]; then
    local -a env_args=()
    local v
    for v in "${vars[@]}"; do env_args+=(-e "$v"); done
    docker run --rm --network host -u "$(id -u):$(id -g)" -v "$TMP:$TMP" -w "$dir" \
      "${env_args[@]}" --entrypoint sh "$SYNC_IMAGE" "$TMP/sync.sh" > "$TMP/out" 2>&1
  else
    (cd "$dir" && env -i PATH="$PATH" "${vars[@]}" sh "$TMP/sync.sh") > "$TMP/out" 2>&1
  fi
}

echo "task image: $SYNC_IMAGE_DECLARED; script runs in: ${SYNC_IMAGE:-local sh}"

# --- 1. publishes the filtered tree ---------------------------------------------------------
echo "1. publish"
new_mirror; new_source "$TMP/src1"
before="$(mirror_count)"
if run_sync "$TMP/src1"; then ok "sync exits 0"; else fail "sync exits 0" "$(tail -5 "$TMP/out")"; fi
check     "included file is published"                 mirror_has "repoA/src/app.txt"
check     "published content is the new one"           test "$(git --git-dir="$MIRROR" show main:repoA/src/app.txt)" = new
check     "file with a space in its name is published" mirror_has "repoA/src/with space.txt"
check     "tracked file matched by .gitignore is published" mirror_has "repoA/src/build.bin"
check     "included top-level files are published"     mirror_has "repoA/Dockerfile"
check     "included dotfile is published"              mirror_has "repoA/.gitignore"
check     "executable bit is kept"                     test "$(git --git-dir="$MIRROR" ls-tree main repoA/src/tool.sh | cut -c1-6)" = 100755
check_not "excluded directory is not published"        mirror_has "repoA/charts/Chart.yaml"
check_not "excluded top-level file is not published"   mirror_has "repoA/README.md"
check_not "exclude-pattern removes nested files"       mirror_has "repoA/src/notes.md"
check_not "the manifest is not published"              mirror_has "repoA/.source-mirror"
check_not "files gone from the source are removed"     mirror_has "repoA/stale.txt"
check     "other folders of the mirror are untouched"  mirror_has "other/keep.txt"
check     "exactly one commit is added"                test "$(mirror_count)" = "$((before + 1))"
check     "commit message is 'Release <repo> v<version>'" test "$(git --git-dir="$MIRROR" log -1 --format=%s main)" = "Release repoA v1.2.3"
check_not "password is not printed"                    grep -F -- "$PASSWORD" "$TMP/out"
check_not "password is not stored by the global credential helper" grep -rF -- "$PASSWORD" "$HOME"

# --- 2. a second run with nothing new adds no commit ----------------------------------------
echo "2. idempotent"
before="$(mirror_head)"
if run_sync "$TMP/src1"; then ok "sync exits 0"; else fail "sync exits 0" "$(tail -5 "$TMP/out")"; fi
check "no commit is added" test "$(mirror_head)" = "$before"

# --- 3. version and repository name from .jx/variables.sh -----------------------------------
echo "3. variables from .jx/variables.sh"
new_mirror; new_source "$TMP/src3"
mkdir -p "$TMP/src3/.jx"
printf 'export VERSION=9.9.9\nexport REPO_NAME=repoA\n' > "$TMP/src3/.jx/variables.sh"
if run_sync "$TMP/src3" "VERSION=" "REPO_NAME="; then ok "sync exits 0"; else fail "sync exits 0" "$(tail -5 "$TMP/out")"; fi
check     "commit message uses the pipeline version" test "$(git --git-dir="$MIRROR" log -1 --format=%s main)" = "Release repoA v9.9.9"

# --- 3b. without a pipeline version the commit hash names the release -------------------------
echo "3b. no version"
new_mirror; new_source "$TMP/src3b"
short="$(git -C "$TMP/src3b" rev-parse --short HEAD)"
if run_sync "$TMP/src3b" "VERSION="; then ok "sync exits 0"; else fail "sync exits 0" "$(tail -5 "$TMP/out")"; fi
check     "commit message falls back to the short hash, without v" test "$(git --git-dir="$MIRROR" log -1 --format=%s main)" = "Release repoA $short"
check_not "untracked pipeline files are not published" mirror_has "repoA/.jx/variables.sh"

# --- 4. unclassified top-level entry fails closed --------------------------------------------
echo "4. unclassified top-level entry"
new_mirror; new_source "$TMP/src4"
mkdir -p "$TMP/src4/infra"; echo secret > "$TMP/src4/infra/keys.txt"
git -C "$TMP/src4" add -A; git -C "$TMP/src4" commit -q -m "new dir"
before="$(mirror_head)"
if run_sync "$TMP/src4"; then fail "sync fails"; else ok "sync fails"; fi
check "error names the entry" grep -q "infra" "$TMP/out"
check "mirror is unchanged"   test "$(mirror_head)" = "$before"

# --- 5. manifest problems ---------------------------------------------------------------------
echo "5. manifest problems"
new_source "$TMP/src5"
git -C "$TMP/src5" rm -q .source-mirror; git -C "$TMP/src5" commit -q -m "no manifest"
if run_sync "$TMP/src5"; then fail "missing manifest fails"; else ok "missing manifest fails"; fi
check "error says the manifest is missing" grep -q "has no .source-mirror manifest" "$TMP/out"
check "mirror is unchanged" test "$(mirror_head)" = "$before"

new_source "$TMP/src5b"
printf 'exclude src\nexclude Dockerfile\nexclude .gitignore\nexclude charts\nexclude README.md\n' > "$TMP/src5b/.source-mirror"
git -C "$TMP/src5b" commit -q -am "nothing included"
if run_sync "$TMP/src5b"; then fail "manifest that includes nothing fails"; else ok "manifest that includes nothing fails"; fi
check "error says nothing is included" grep -q "includes nothing" "$TMP/out"
check "mirror is unchanged" test "$(mirror_head)" = "$before"

new_source "$TMP/src5c"
echo 'exclude src' >> "$TMP/src5c/.source-mirror"
git -C "$TMP/src5c" commit -q -am "ambiguous"
if run_sync "$TMP/src5c"; then fail "entry both included and excluded fails"; else ok "entry both included and excluded fails"; fi
check "error names the ambiguous entry" grep -q "'src' as both include and exclude" "$TMP/out"

new_source "$TMP/src5d"
echo 'publish src' >> "$TMP/src5d/.source-mirror"
git -C "$TMP/src5d" commit -q -am "unknown directive"
if run_sync "$TMP/src5d"; then fail "unknown directive fails"; else ok "unknown directive fails"; fi
check "error names the directive" grep -q "unknown directive 'publish'" "$TMP/out"
check "mirror is unchanged" test "$(mirror_head)" = "$before"

# --- 6. credentials ---------------------------------------------------------------------------
echo "6. credentials"
new_mirror; new_source "$TMP/src6"
before="$(mirror_head)"
if run_sync "$TMP/src6" "SOURCE_MIRROR_URL=" "SOURCE_MIRROR_PASSWORD="; then fail "missing secret fails"; else ok "missing secret fails"; fi
check "error names the secret" grep -q "source-mirror-git" "$TMP/out"
if run_sync "$TMP/src6" "SOURCE_MIRROR_PASSWORD=wrong-token-value"; then fail "wrong password fails"; else ok "wrong password fails"; fi
check "error says the mirror cannot be cloned" grep -q "cannot clone branch main of the mirror repository" "$TMP/out"
check_not "wrong password is not printed" grep -F -- "wrong-token-value" "$TMP/out"
check "mirror is unchanged" test "$(mirror_head)" = "$before"

# --- 7. dry run -------------------------------------------------------------------------------
echo "7. dry run"
if run_sync "$TMP/src6" "SOURCE_MIRROR_DRY_RUN=true"; then ok "dry run exits 0"; else fail "dry run exits 0" "$(tail -5 "$TMP/out")"; fi
check "dry run reports what would change" grep -q "repoA/src/app.txt" "$TMP/out"
check "mirror is unchanged" test "$(mirror_head)" = "$before"

# --- 8. another repository pushes between our clone and our push -------------------------------
echo "8. concurrent push"
new_mirror; new_source "$TMP/src8"
rm -rf "$TMP/competitor" "$TMP/raced"
git clone -q "$MIRROR" "$TMP/competitor"
mkdir -p "$TMP/competitor/repoB"; echo other > "$TMP/competitor/repoB/file.txt"
git -C "$TMP/competitor" add -A; git -C "$TMP/competitor" commit -q -m "repoB 0.0.1"
cat > "$TMP/hooks/pre-push" <<EOF
#!/bin/sh
# First push of the test run: let a competing commit land in the mirror first.
if [ ! -e "$TMP/raced" ]; then
  touch "$TMP/raced"
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$TMP/competitor" push -q origin main
fi
exit 0
EOF
chmod +x "$TMP/hooks/pre-push"
if run_sync "$TMP/src8"; then ok "sync exits 0 after a rejected push"; else fail "sync exits 0 after a rejected push" "$(tail -8 "$TMP/out")"; fi
rm -f "$TMP/hooks/pre-push"
check "the race was provoked"             test -e "$TMP/raced"
check "the competing commit is kept"      mirror_has "repoB/file.txt"
check "our files are published"           mirror_has "repoA/src/with space.txt"
check "history is linear: seed, competitor, ours" test "$(mirror_count)" = 3

echo
echo "passed: $PASSED  failed: $FAILED"
[ "$FAILED" -eq 0 ]
