#!/usr/bin/env bash
set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

repo_hook="$repo_root/.githooks/pre-commit"
if [[ ! -f "$repo_hook" ]]; then
  echo "error: repository hook not found at $repo_hook" >&2
  exit 1
fi

print_manual_instructions() {
  local reason="$1"
  local hook_path="$2"
  cat >&2 <<EOF
$reason
Automatic installation only creates a repository-local hook when none exists.

To chain this repository's pre-commit hook manually, add the following snippet
to your active pre-commit hook ($hook_path) before any 'exit' statement:

  _repo_pre_commit="\$(git rev-parse --show-toplevel)/.githooks/pre-commit"
  if [ -x "\$_repo_pre_commit" ]; then
    "\$_repo_pre_commit" "\$@"
  fi

Or run the linter directly before committing:
  bash Scripts/lint-swift-format.sh --staged
EOF
}

configured_hooks_path="$(git config --path --get core.hooksPath 2>/dev/null || git config --get core.hooksPath 2>/dev/null || true)"
if [[ -n "$configured_hooks_path" ]]; then
  resolved_hooks_path="$configured_hooks_path"
  if [[ "$resolved_hooks_path" != /* ]]; then
    resolved_hooks_path="$repo_root/$resolved_hooks_path"
  fi

  if [[ -e "$resolved_hooks_path/pre-commit" && "$resolved_hooks_path/pre-commit" -ef "$repo_hook" && -x "$repo_hook" ]]; then
    echo "pre-commit hook is already active via core.hooksPath ($resolved_hooks_path/pre-commit)."
    exit 0
  fi

  print_manual_instructions \
    "core.hooksPath is configured ($configured_hooks_path); leaving configured hooks, permissions, and Git configuration untouched." \
    "$resolved_hooks_path/pre-commit"
  exit 1
fi

hooks_dir="$(git rev-parse --git-path hooks)"
if [[ "$hooks_dir" != /* ]]; then
  hooks_dir="$repo_root/$hooks_dir"
fi

if [[ -e "$hooks_dir" && ! -d "$hooks_dir" ]]; then
  echo "error: repository hooks path is not a directory: $hooks_dir" >&2
  exit 1
fi

target_hook="$hooks_dir/pre-commit"

managed_hook_content="$(cat <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# Managed by Scripts/install-hooks.sh
repo_root="$(git rev-parse --show-toplevel)"
exec "$repo_root/.githooks/pre-commit" "$@"
EOF
)"

if [[ -e "$target_hook" || -L "$target_hook" ]]; then
  if [[ -f "$target_hook" && ! -L "$target_hook" && -x "$target_hook" ]] \
    && cmp -s "$target_hook" <(printf '%s\n' "$managed_hook_content"); then
    echo "pre-commit hook is already installed at $target_hook."
    exit 0
  fi

  print_manual_instructions \
    "Existing repository-local pre-commit hook found at $target_hook; leaving it and its permissions untouched." \
    "$target_hook"
  exit 1
fi

if [[ ! -x "$repo_hook" ]]; then
  chmod +x "$repo_hook"
fi

mkdir -p "$hooks_dir"
printf '%s\n' "$managed_hook_content" > "$target_hook"
chmod +x "$target_hook"
echo "Installed pre-commit hook at $target_hook."
