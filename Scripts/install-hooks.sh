#!/usr/bin/env bash
set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

repo_hook="$repo_root/.githooks/pre-commit"
if [[ ! -f "$repo_hook" ]]; then
  echo "error: repository hook not found at $repo_hook" >&2
  exit 1
fi
chmod +x "$repo_hook"

hooks_dir="$(git config --path --get core.hooksPath 2>/dev/null || true)"
if [[ -z "$hooks_dir" ]]; then
  hooks_dir="$(git rev-parse --git-path hooks)"
fi
if [[ "$hooks_dir" != /* ]]; then
  hooks_dir="$repo_root/$hooks_dir"
fi

if [[ -e "$hooks_dir" && ! -d "$hooks_dir" ]]; then
  echo "error: configured core.hooksPath is not a directory: $hooks_dir" >&2
  echo "Update or unset core.hooksPath before running Scripts/install-hooks.sh." >&2
  exit 1
fi

mkdir -p "$hooks_dir"
target_hook="$hooks_dir/pre-commit"

if [[ -e "$target_hook" && "$target_hook" -ef "$repo_hook" ]]; then
  echo "pre-commit hook already active via core.hooksPath ($target_hook)."
  exit 0
fi

marker_begin="# BEGIN repo-githooks pre-commit (managed by Scripts/install-hooks.sh)"
marker_end="# END repo-githooks pre-commit"

read -r -d '' hook_block <<EOF || true
$marker_begin
_repo_pre_commit="\$(git rev-parse --show-toplevel)/.githooks/pre-commit"
if [ -x "\$_repo_pre_commit" ]; then
  "\$_repo_pre_commit" "\$@"
fi
$marker_end
EOF

if [[ ! -e "$target_hook" ]]; then
  {
    printf '#!/usr/bin/env bash\n'
    printf 'set -euo pipefail\n\n'
    printf '%s\n' "$hook_block"
  } > "$target_hook"
  chmod +x "$target_hook"
  echo "Installed pre-commit hook at $target_hook."
  exit 0
fi

if grep -Fq "$marker_begin" "$target_hook" || grep -Fq ".githooks/pre-commit" "$target_hook"; then
  chmod +x "$target_hook"
  echo "pre-commit hook already chained in $target_hook."
  exit 0
fi

first_line="$(head -n 1 "$target_hook" || true)"
if [[ "$first_line" == "#!"* ]]; then
  case "$first_line" in
    *bash*|*sh*|*zsh*|*dash*)
      ;;
    *)
      echo "error: existing pre-commit hook at $target_hook is not a shell script ($first_line)." >&2
      echo "Please invoke \"\$(git rev-parse --show-toplevel)/.githooks/pre-commit\" from it manually." >&2
      exit 1
      ;;
  esac
fi

if [[ -s "$target_hook" ]] && [[ -n "$(tail -c 1 "$target_hook" || true)" ]]; then
  printf '\n' >> "$target_hook"
fi

{
  printf '\n%s\n' "$hook_block"
} >> "$target_hook"
chmod +x "$target_hook"
echo "Chained repository pre-commit hook into existing $target_hook."
