# Shared Xcode toolchain preflight helpers for Scripts/*.sh.
# Sourced by scripts running under `set -euo pipefail` (Bash 3.2+ compatible).

toolchain_canonicalize_dir() {
  (cd "$1" && pwd -P)
}

toolchain_canonicalize_file() {
  printf '%s/%s\n' "$(cd "$(dirname "$1")" && pwd -P)" "$(basename "$1")"
}

# Verify DEVELOPER_DIR and /usr/bin/xcrun --find swift.
#
# Options:
#   --developer-dir-message <msg>  Error message when DEVELOPER_DIR is unset
#   --require-swift-bin            Require SWIFT_BIN to be set, executable,
#                                  and match the active Xcode default swift
#   --check-release-swift          When RELEASE_SWIFT is set, require active
#                                  Swift to match it canonically
#
# Sets:
#   CANONICAL_DEVELOPER_DIR
#   ACTIVE_SWIFT
#   CANONICAL_ACTIVE_SWIFT
toolchain_require_active_swift() {
  local developer_dir_message="run through the reviewed toolchain preflight"
  local require_swift_bin=0
  local check_release_swift=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --developer-dir-message)
        if [[ $# -lt 2 ]]; then
          echo "toolchain_require_active_swift: --developer-dir-message requires an argument" >&2
          return 2
        fi
        developer_dir_message="$2"
        shift 2
        ;;
      --require-swift-bin)
        require_swift_bin=1
        shift
        ;;
      --check-release-swift)
        check_release_swift=1
        shift
        ;;
      *)
        echo "toolchain_require_active_swift: unknown option: $1" >&2
        return 2
        ;;
    esac
  done

  : "${DEVELOPER_DIR:?$developer_dir_message}"
  if [[ "$require_swift_bin" -eq 1 ]]; then
    : "${SWIFT_BIN:?workflow must export the verified Xcode Swift binary first}"
  fi
  [[ -d "$DEVELOPER_DIR" ]] || {
    echo "DEVELOPER_DIR does not exist: $DEVELOPER_DIR" >&2
    exit 1
  }

  # Compare canonical paths: runner images expose the same Xcode under alias
  # symlinks (Xcode_26.3.app vs Xcode_26.3.0.app), and xcrun reports the
  # canonical one.
  CANONICAL_DEVELOPER_DIR="$(toolchain_canonicalize_dir "$DEVELOPER_DIR")"

  local canonical_swift_bin=""
  if [[ "$require_swift_bin" -eq 1 ]]; then
    local expected_swift="$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
    local canonical_expected_swift
    canonical_swift_bin="$(toolchain_canonicalize_file "$SWIFT_BIN")"
    canonical_expected_swift="$(toolchain_canonicalize_file "$expected_swift")"
    if [[ "$canonical_swift_bin" != "$canonical_expected_swift" ]]; then
      echo "SWIFT_BIN does not match expected Xcode Swift: $SWIFT_BIN" >&2
      exit 1
    fi
    if [[ ! -x "$SWIFT_BIN" ]]; then
      echo "SWIFT_BIN is not executable: $SWIFT_BIN" >&2
      exit 1
    fi
  fi

  ACTIVE_SWIFT="$(/usr/bin/xcrun --find swift)"
  CANONICAL_ACTIVE_SWIFT="$(toolchain_canonicalize_file "$ACTIVE_SWIFT")"
  case "$CANONICAL_ACTIVE_SWIFT" in
    "$CANONICAL_DEVELOPER_DIR"/*) ;;
    *)
      echo "Active Swift is outside DEVELOPER_DIR: $ACTIVE_SWIFT" >&2
      exit 1
      ;;
  esac

  if [[ "$require_swift_bin" -eq 1 ]]; then
    if [[ "$CANONICAL_ACTIVE_SWIFT" != "$canonical_swift_bin" ]]; then
      echo "Active Swift does not match SWIFT_BIN: $ACTIVE_SWIFT" >&2
      exit 1
    fi
  fi

  if [[ "$check_release_swift" -eq 1 && -n "${RELEASE_SWIFT:-}" ]]; then
    local canonical_release_swift
    canonical_release_swift="$(toolchain_canonicalize_file "$RELEASE_SWIFT")"
    if [[ "$CANONICAL_ACTIVE_SWIFT" != "$canonical_release_swift" ]]; then
      echo "Active Swift does not match RELEASE_SWIFT: $ACTIVE_SWIFT" >&2
      exit 1
    fi
  fi
}
