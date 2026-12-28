#!/usr/bin/env bash
set -euo pipefail

mode="all"
if [[ "${1:-}" == "--staged" ]]; then
  mode="staged"
  shift
fi

if [[ "$#" -gt 0 ]]; then
  echo "usage: $0 [--staged]" >&2
  exit 2
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

files=()
if [[ "$mode" == "staged" ]]; then
  while IFS= read -r -d '' file; do
    case "$file" in
      Tests/CompileFixtures/*)
        continue
        ;;
    esac
    if [[ -f "$file" ]]; then
      files+=("$file")
    fi
  done < <(git diff --cached --name-only --diff-filter=ACM -z -- '*.swift')

  if [[ "${#files[@]}" -eq 0 ]]; then
    exit 0
  fi
else
  while IFS= read -r -d '' file; do
    files+=("$file")
  done < <(find Package.swift Sources Tests Scripts -name '*.swift' ! -path 'Tests/CompileFixtures/*' -print0)

  if [[ "${#files[@]}" -eq 0 ]]; then
    echo "error: no hand-written Swift files found to lint." >&2
    exit 1
  fi
fi

if [[ "$(uname -s)" == "Darwin" ]] && [[ -x /usr/bin/xcrun ]]; then
  swift_format=(/usr/bin/xcrun swift format)
elif [[ "$(uname -s)" == "Darwin" ]] && command -v xcrun >/dev/null 2>&1; then
  swift_format=(xcrun swift format)
elif command -v swift >/dev/null 2>&1; then
  swift_format=(swift format)
else
  echo "error: Swift toolchain with 'swift format' not found in PATH." >&2
  exit 1
fi

if ! "${swift_format[@]}" lint --strict --configuration .swift-format "${files[@]}"; then
  echo "" >&2
  echo "swift format lint failed. To auto-format these files, run:" >&2
  printf '  %s format --in-place --configuration .swift-format' "${swift_format[*]}" >&2
  printf ' %q' "${files[@]}" >&2
  printf '\n' >&2
  exit 1
fi
