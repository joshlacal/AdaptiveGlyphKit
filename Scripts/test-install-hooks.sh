#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_REPO="$(cd "$SCRIPT_DIR/.." && pwd)"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/install-hooks-test.XXXXXX")"
trap 'status=$?; trap - EXIT; rm -rf "$TMP_ROOT"; exit "$status"' EXIT

# Isolate Git completely from any system or user-level configuration.
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL="$TMP_ROOT/empty-gitconfig"
: > "$GIT_CONFIG_GLOBAL"
export HOME="$TMP_ROOT/home"
mkdir -p "$HOME"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

file_mode() {
  if stat -f '%OLp' "$1" >/dev/null 2>&1; then
    stat -f '%OLp' "$1"
  else
    stat -c '%a' "$1"
  fi
}

setup_isolated_repo() {
  local repo_dir="$1"
  mkdir -p "$repo_dir/.githooks" "$repo_dir/Scripts" "$repo_dir/Sources"
  cp "$SOURCE_REPO/.githooks/pre-commit" "$repo_dir/.githooks/pre-commit"
  cp "$SOURCE_REPO/Scripts/install-hooks.sh" "$repo_dir/Scripts/install-hooks.sh"
  cp "$SOURCE_REPO/Scripts/lint-swift-format.sh" "$repo_dir/Scripts/lint-swift-format.sh"
  cp "$SOURCE_REPO/.swift-format" "$repo_dir/.swift-format"
  chmod +x "$repo_dir/.githooks/pre-commit" "$repo_dir/Scripts/install-hooks.sh" "$repo_dir/Scripts/lint-swift-format.sh"

  git -C "$repo_dir" init -q
  git -C "$repo_dir" config user.name "Test User"
  git -C "$repo_dir" config user.email "test@example.com"
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local context="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    fail "$context: expected output to contain '$needle', got: $haystack"
  fi
}

# 1. Fresh install, repeated install (idempotent), and staged-content linting.
test_fresh_and_repeated_install() {
  local repo="$TMP_ROOT/repo-fresh"
  setup_isolated_repo "$repo"

  local out1=""
  out1="$(cd "$repo" && bash Scripts/install-hooks.sh 2>&1)" \
    || fail "fresh install failed: $out1"
  assert_contains "$out1" "Installed pre-commit hook" "fresh install"

  local hook_path="$repo/.git/hooks/pre-commit"
  [[ -f "$hook_path" && -x "$hook_path" ]] || fail "expected executable hook at $hook_path"

  local expected_copy="$TMP_ROOT/fresh-hook.expected"
  cp "$hook_path" "$expected_copy"
  local mode_before
  mode_before="$(file_mode "$hook_path")"

  # Repeated install must succeed without changing content or permissions.
  local out2=""
  out2="$(cd "$repo" && bash Scripts/install-hooks.sh 2>&1)" \
    || fail "repeated install failed: $out2"
  assert_contains "$out2" "already installed" "repeated install"

  cmp -s "$expected_copy" "$hook_path" || fail "repeated install modified hook content"
  local mode_after
  mode_after="$(file_mode "$hook_path")"
  [[ "$mode_before" == "$mode_after" ]] || fail "repeated install changed permissions from $mode_before to $mode_after"

  # Verify core.hooksPath was not written to local or global config.
  if git -C "$repo" config --get core.hooksPath >/dev/null 2>&1; then
    fail "installer unexpectedly set core.hooksPath"
  fi

  # Verify installed hook executes staged-content linting (not working tree).
  local test_path="$PATH"
  if [[ "$(uname -s)" != "Darwin" ]] && ! command -v swift >/dev/null 2>&1; then
    local mock_bin="$TMP_ROOT/mock-swift-bin"
    mkdir -p "$mock_bin"
    cat > "$mock_bin/swift" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
content="$(cat)"
if [[ "$content" == *"let   bad=1"* ]]; then
  echo "mock swift format: formatting error in staged content" >&2
  exit 1
fi
exit 0
EOF
    chmod +x "$mock_bin/swift"
    test_path="$mock_bin:$PATH"
  fi

  # Stage clean Swift, then make working tree unformatted -> hook must pass.
  printf 'let value = 1\n' > "$repo/Sources/Sample.swift"
  git -C "$repo" add Sources/Sample.swift
  printf 'let   bad=1\n' > "$repo/Sources/Sample.swift"
  (cd "$repo" && PATH="$test_path" "$hook_path") \
    || fail "hook failed when staged content was valid and only working tree was unformatted"

  # Stage unformatted Swift, then clean working tree -> hook must fail.
  git -C "$repo" add Sources/Sample.swift
  printf 'let value = 1\n' > "$repo/Sources/Sample.swift"
  if (cd "$repo" && PATH="$test_path" "$hook_path" >/dev/null 2>&1); then
    fail "hook passed when staged content was unformatted"
  fi
}

# 2. Existing repository-local hook ending in `exit 0` must remain untouched.
test_existing_local_hook_ending_in_exit() {
  local repo="$TMP_ROOT/repo-existing"
  setup_isolated_repo "$repo"

  local hook_path="$repo/.git/hooks/pre-commit"
  cat > "$hook_path" <<'EOF'
#!/bin/sh
echo "existing local hook"
exit 0
EOF
  chmod 750 "$hook_path"

  local expected_copy="$TMP_ROOT/existing-hook.expected"
  cp "$hook_path" "$expected_copy"

  local out=""
  if out="$(cd "$repo" && bash Scripts/install-hooks.sh 2>&1)"; then
    fail "expected installer to refuse overwriting existing local hook, got: $out"
  fi

  assert_contains "$out" "leaving it and its permissions untouched" "existing local hook"
  assert_contains "$out" ".githooks/pre-commit" "existing local hook manual instructions"
  assert_contains "$out" "before any 'exit' statement" "existing local hook exit warning"

  cmp -s "$expected_copy" "$hook_path" || fail "existing local hook content was modified"
  local mode_after
  mode_after="$(file_mode "$hook_path")"
  [[ "$mode_after" == "750" ]] || fail "existing local hook permissions changed to $mode_after (expected 750)"

  # Non-executable existing hook must also remain non-executable.
  chmod 640 "$hook_path"
  if out="$(cd "$repo" && bash Scripts/install-hooks.sh 2>&1)"; then
    fail "expected installer to refuse modifying non-executable local hook, got: $out"
  fi
  cmp -s "$expected_copy" "$hook_path" || fail "non-executable local hook content was modified"
  mode_after="$(file_mode "$hook_path")"
  [[ "$mode_after" == "640" ]] || fail "non-executable local hook permissions changed to $mode_after (expected 640)"
}

# 3. Shared core.hooksPath (both via isolated global config and mock git) must remain untouched.
test_shared_hooks_path() {
  local repo="$TMP_ROOT/repo-shared"
  setup_isolated_repo "$repo"

  local shared_dir="$TMP_ROOT/shared-hooks"
  mkdir -p "$shared_dir"
  local shared_hook="$shared_dir/pre-commit"
  cat > "$shared_hook" <<'EOF'
#!/bin/sh
echo "shared global hook"
exit 0
EOF
  chmod 644 "$shared_hook"

  local expected_copy="$TMP_ROOT/shared-hook.expected"
  cp "$shared_hook" "$expected_copy"

  local global_cfg="$TMP_ROOT/shared-gitconfig"
  : > "$global_cfg"
  GIT_CONFIG_GLOBAL="$global_cfg" git config --global core.hooksPath "$shared_dir"
  local expected_cfg="$TMP_ROOT/shared-gitconfig.expected"
  cp "$global_cfg" "$expected_cfg"

  local out=""
  if out="$(cd "$repo" && GIT_CONFIG_GLOBAL="$global_cfg" bash Scripts/install-hooks.sh 2>&1)"; then
    fail "expected installer to refuse modifying shared core.hooksPath, got: $out"
  fi

  assert_contains "$out" "core.hooksPath is configured" "shared hooksPath"
  assert_contains "$out" ".githooks/pre-commit" "shared hooksPath manual instructions"
  assert_contains "$out" "before any 'exit' statement" "shared hooksPath exit warning"

  cmp -s "$expected_copy" "$shared_hook" || fail "shared hook content was modified"
  local mode_after
  mode_after="$(file_mode "$shared_hook")"
  [[ "$mode_after" == "644" ]] || fail "shared hook permissions changed to $mode_after (expected 644)"
  cmp -s "$expected_cfg" "$global_cfg" || fail "global git config was modified"
  [[ ! -e "$repo/.git/hooks/pre-commit" ]] || fail "repo-local hook should not be created when core.hooksPath is set"

  # Also verify with a mock git command pointing to a shared hooks directory.
  local mock_git_bin="$TMP_ROOT/mock-git-bin"
  mkdir -p "$mock_git_bin"
  local real_git
  real_git="$(command -v git)"
  cat > "$mock_git_bin/git" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == "config" && "\$*" == *"core.hooksPath"* ]]; then
  printf '%s\n' "$shared_dir"
  exit 0
fi
exec "$real_git" "\$@"
EOF
  chmod +x "$mock_git_bin/git"

  if out="$(cd "$repo" && PATH="$mock_git_bin:$PATH" bash Scripts/install-hooks.sh 2>&1)"; then
    fail "expected installer to refuse modifying mock-git shared core.hooksPath, got: $out"
  fi

  assert_contains "$out" "core.hooksPath is configured" "mock-git shared hooksPath"
  cmp -s "$expected_copy" "$shared_hook" || fail "mock-git run modified shared hook content"
  mode_after="$(file_mode "$shared_hook")"
  [[ "$mode_after" == "644" ]] || fail "mock-git run changed shared hook permissions to $mode_after (expected 644)"
  [[ ! -e "$repo/.git/hooks/pre-commit" ]] || fail "mock-git run created repo-local hook"

  # Shared core.hooksPath with no pre-commit file must still not create one.
  local empty_shared_dir="$TMP_ROOT/empty-shared-hooks"
  mkdir -p "$empty_shared_dir"
  GIT_CONFIG_GLOBAL="$global_cfg" git config --global core.hooksPath "$empty_shared_dir"
  if out="$(cd "$repo" && GIT_CONFIG_GLOBAL="$global_cfg" bash Scripts/install-hooks.sh 2>&1)"; then
    fail "expected installer to refuse writing into empty shared core.hooksPath, got: $out"
  fi
  [[ ! -e "$empty_shared_dir/pre-commit" ]] || fail "installer created pre-commit inside shared hooksPath"
  [[ ! -e "$repo/.git/hooks/pre-commit" ]] || fail "installer created repo-local hook when shared hooksPath is empty"

  # core.hooksPath pointing directly to .githooks is already active and succeeds without changes.
  GIT_CONFIG_GLOBAL="$global_cfg" git config --global core.hooksPath ".githooks"
  out="$(cd "$repo" && GIT_CONFIG_GLOBAL="$global_cfg" bash Scripts/install-hooks.sh 2>&1)" \
    || fail "expected core.hooksPath=.githooks to report already active, got: $out"
  assert_contains "$out" "already active via core.hooksPath" "core.hooksPath=.githooks"
}

test_fresh_and_repeated_install
test_existing_local_hook_ending_in_exit
test_shared_hooks_path

echo "PASS: install-hooks.sh isolated tests passed"
