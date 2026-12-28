#!/usr/bin/env bash
# Audits or synchronizes GitHub Repository Rulesets protecting `main` (~DEFAULT_BRANCH)
# across the repositories declared in .github/rulesets/main-branch-rulesets.json.
#
# By default, this script runs in read-only audit mode (--check) and never
# modifies remote rulesets. Applying changes requires BOTH --apply and one or
# more explicit --repo <name> targets.
#
# Credentials are read from GITHUB_TOKEN (or GH_TOKEN) in the environment.
# The token needs "Administration: Read" for default/--check mode,
# "Administration: Write" for --apply mode, and is not required for --dry-run.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MANIFEST_PATH="$REPO_ROOT/.github/rulesets/main-branch-rulesets.json"
API_BASE="${GITHUB_API_URL:-https://api.github.com}"
ENFORCEMENT_OVERRIDE=""
MODE="check"
MODE_SET=""
FILTER_REPOS=()

usage() {
  cat <<'EOF'
Usage: Scripts/sync-main-rulesets.sh [OPTIONS]

Audits (default, read-only) or applies GitHub Repository Rulesets for `main`
(~DEFAULT_BRANCH) from a declarative JSON manifest using the GitHub Repository
Rulesets API.

Modes (mutually exclusive):
  --check              Read-only drift audit against live GitHub rulesets
                       (DEFAULT). Never creates or modifies rulesets. Exits
                       non-zero if any target repository is missing the ruleset
                       or differs from the manifest.
  --dry-run            Render and print the exact API payload for each target
                       repository locally without calling the GitHub API or
                       requiring a token.
  --apply              Create or update live GitHub rulesets to match the
                       manifest. Requires at least one explicit --repo <name>
                       target; refuses to modify all repositories implicitly.

Options:
  --repo <name>        Limit execution to a specific repository from the
                       manifest (may be passed multiple times; REQUIRED with
                       --apply).
  --evaluate           Use enforcement="evaluate" for safe rollout (matches the
                       default manifest).
  --active             Override enforcement to "active".
  --manifest <path>    Path to the ruleset manifest JSON file
                       (default: .github/rulesets/main-branch-rulesets.json).
  --api-base <url>     Override GitHub REST API base URL
                       (default: $GITHUB_API_URL or https://api.github.com).
  -h, --help           Show this help message and exit.

Environment:
  GITHUB_TOKEN         GitHub personal access token (fallback: GH_TOKEN).
                       Requires "Administration: Read" for default/--check mode
                       and "Administration: Write" for --apply mode.
                       Not required when --dry-run is used.

Examples:
  # Preview payloads locally without a token or network calls
  Scripts/sync-main-rulesets.sh --dry-run

  # Read-only drift audit across all manifest repositories (default mode)
  GITHUB_TOKEN="$TOKEN" Scripts/sync-main-rulesets.sh

  # Roll out in evaluate mode to one named repository
  GITHUB_TOKEN="$TOKEN" Scripts/sync-main-rulesets.sh --apply --repo AdaptiveGlyphKit

  # Switch named repositories to active enforcement
  GITHUB_TOKEN="$TOKEN" Scripts/sync-main-rulesets.sh --apply --active \
    --repo AdaptiveGlyphKit --repo BluemojiKit
EOF
}

set_mode() {
  local requested="$1"
  if [ -n "$MODE_SET" ] && [ "$MODE_SET" != "$requested" ]; then
    echo "error: --${requested} cannot be combined with --${MODE_SET}" >&2
    exit 2
  fi
  MODE="$requested"
  MODE_SET="$requested"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --evaluate)
      ENFORCEMENT_OVERRIDE="evaluate"
      shift
      ;;
    --active)
      ENFORCEMENT_OVERRIDE="active"
      shift
      ;;
    --check)
      set_mode "check"
      shift
      ;;
    --dry-run)
      set_mode "dry-run"
      shift
      ;;
    --apply)
      set_mode "apply"
      shift
      ;;
    --repo)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "error: --repo requires a repository name" >&2
        exit 2
      fi
      FILTER_REPOS+=("$2")
      shift 2
      ;;
    --manifest)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "error: --manifest requires a file path" >&2
        exit 2
      fi
      MANIFEST_PATH="$2"
      shift 2
      ;;
    --api-base)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "error: --api-base requires a URL" >&2
        exit 2
      fi
      API_BASE="${2%/}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ "$MODE" = "apply" ] && [ "${#FILTER_REPOS[@]}" -eq 0 ]; then
  echo "error: --apply requires at least one explicit --repo <name> target (refusing to modify all repositories implicitly)" >&2
  exit 2
fi

for cmd in jq curl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "error: required command '$cmd' is not installed" >&2
    exit 1
  fi
done

if [ ! -f "$MANIFEST_PATH" ]; then
  echo "error: manifest not found at $MANIFEST_PATH" >&2
  exit 1
fi

if ! jq -e '.owner and .ruleset.name and (.repositories | type == "array" and length > 0)' "$MANIFEST_PATH" >/dev/null 2>&1; then
  echo "error: manifest $MANIFEST_PATH is invalid or missing required fields" >&2
  exit 1
fi

OWNER="$(jq -r '.owner' "$MANIFEST_PATH")"
RULESET_NAME="$(jq -r '.ruleset.name' "$MANIFEST_PATH")"
MANIFEST_ENFORCEMENT="$(jq -r '.ruleset.enforcement // "evaluate"' "$MANIFEST_PATH")"
EFFECTIVE_ENFORCEMENT="${ENFORCEMENT_OVERRIDE:-$MANIFEST_ENFORCEMENT}"

if [ "$EFFECTIVE_ENFORCEMENT" != "active" ] && [ "$EFFECTIVE_ENFORCEMENT" != "evaluate" ]; then
  echo "error: unsupported enforcement mode '$EFFECTIVE_ENFORCEMENT' (expected 'active' or 'evaluate')" >&2
  exit 1
fi

# Collect target repositories and validate --repo filters before any API calls.
TARGET_REPOS=()
if [ "${#FILTER_REPOS[@]}" -gt 0 ]; then
  for req_repo in "${FILTER_REPOS[@]}"; do
    if ! jq -e --arg repo "$req_repo" '.repositories[] | select(.name == $repo)' "$MANIFEST_PATH" >/dev/null; then
      echo "error: repository '$req_repo' is not declared in $MANIFEST_PATH" >&2
      exit 1
    fi
    already_added=0
    for existing in ${TARGET_REPOS[@]+"${TARGET_REPOS[@]}"}; do
      if [ "$existing" = "$req_repo" ]; then
        already_added=1
        break
      fi
    done
    if [ "$already_added" -eq 0 ]; then
      TARGET_REPOS+=("$req_repo")
    fi
  done
else
  while IFS= read -r repo_name; do
    [ -n "$repo_name" ] && TARGET_REPOS+=("$repo_name")
  done < <(jq -r '.repositories[].name' "$MANIFEST_PATH")
fi

TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
if [ "$MODE" != "dry-run" ] && [ -z "$TOKEN" ]; then
  if [ "$MODE" = "apply" ]; then
    echo "error: GITHUB_TOKEN (or GH_TOKEN) must be set with Administration: Write permission for --apply" >&2
  else
    echo "error: GITHUB_TOKEN (or GH_TOKEN) must be set with Administration: Read permission (or use --dry-run for local preview)" >&2
  fi
  exit 1
fi

# Build the exact GitHub Repository Rulesets API payload for a repository.
build_payload() {
  local repo_name="$1"
  jq -c \
    --arg repo "$repo_name" \
    --arg enforcement "$EFFECTIVE_ENFORCEMENT" \
    '
    .ruleset as $rs
    | (.repositories[] | select(.name == $repo)) as $r
    | {
        name: $rs.name,
        target: ($rs.target // "branch"),
        enforcement: $enforcement,
        conditions: {
          ref_name: {
            include: ($rs.conditions.ref_name.include // ["~DEFAULT_BRANCH"]),
            exclude: ($rs.conditions.ref_name.exclude // [])
          }
        },
        bypass_actors: ($rs.bypass_actors // []),
        rules: (
          (if ($rs.block_deletion // true) then [{type: "deletion"}] else [] end)
          + (if ($rs.block_non_fast_forward // true) then [{type: "non_fast_forward"}] else [] end)
          + [
              {
                type: "pull_request",
                parameters: {
                  dismiss_stale_reviews_on_push: $rs.pull_request.dismiss_stale_reviews_on_push,
                  require_code_owner_review: $rs.pull_request.require_code_owner_review,
                  require_last_push_approval: ($rs.pull_request.require_last_push_approval // false),
                  required_approving_review_count: $rs.pull_request.required_approving_review_count,
                  required_review_thread_resolution: ($rs.pull_request.required_review_thread_resolution // false)
                }
              },
              {
                type: "required_status_checks",
                parameters: {
                  strict_required_status_checks_policy: $rs.strict_required_status_checks_policy,
                  do_not_enforce_on_create: ($rs.do_not_enforce_on_create // false),
                  required_status_checks: [
                    $r.required_status_checks[] | {context: .}
                  ]
                }
              }
            ]
        )
      }
    ' "$MANIFEST_PATH"
}

# Normalize a ruleset (live API response or desired payload) for idempotent drift comparison.
# Projects managed fields and sorts arrays so server-supplied metadata or ordering differences
# do not trigger false drift, while still flagging any missing/extra rules or altered parameters.
normalize_ruleset() {
  jq -S '
    {
      name: .name,
      target: .target,
      enforcement: .enforcement,
      conditions: {
        ref_name: {
          include: ((.conditions.ref_name.include // []) | sort),
          exclude: ((.conditions.ref_name.exclude // []) | sort)
        }
      },
      bypass_actors: (
        (.bypass_actors // [])
        | map({
            actor_id: .actor_id,
            actor_type: .actor_type,
            bypass_mode: .bypass_mode
          })
        | sort_by(.actor_type, .actor_id, .bypass_mode)
      ),
      rules: (
        (.rules // [])
        | map(
            if .type == "deletion" or .type == "non_fast_forward" then
              {type: .type}
            elif .type == "pull_request" then
              {
                type: "pull_request",
                parameters: {
                  dismiss_stale_reviews_on_push: .parameters.dismiss_stale_reviews_on_push,
                  require_code_owner_review: .parameters.require_code_owner_review,
                  require_last_push_approval: .parameters.require_last_push_approval,
                  required_approving_review_count: .parameters.required_approving_review_count,
                  required_review_thread_resolution: .parameters.required_review_thread_resolution
                }
              }
            elif .type == "required_status_checks" then
              {
                type: "required_status_checks",
                parameters: {
                  strict_required_status_checks_policy: .parameters.strict_required_status_checks_policy,
                  do_not_enforce_on_create: (.parameters.do_not_enforce_on_create // false),
                  required_status_checks: (
                    (.parameters.required_status_checks // [])
                    | map({context: .context})
                    | sort_by(.context)
                  )
                }
              }
            else
              .
            end
          )
        | sort_by(.type)
      )
    }
  '
}

HTTP_STATUS=""
HTTP_BODY=""

github_api() {
  local method="$1"
  local path="$2"
  local body="${3:-}"
  local tmp_body
  tmp_body="$(mktemp "${TMPDIR:-/tmp}/sync-main-rulesets.XXXXXX")"

  local curl_args=(
    -sS
    -X "$method"
    -o "$tmp_body"
    -w '%{http_code}'
    -H 'Accept: application/vnd.github+json'
    -H 'X-GitHub-Api-Version: 2022-11-28'
    -H 'User-Agent: joshlacal-sync-main-rulesets'
    --config -
  )

  if [ -n "$body" ]; then
    curl_args+=(-H 'Content-Type: application/json' --data-binary "$body")
  fi

  HTTP_STATUS="$(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" | curl "${curl_args[@]}" "${API_BASE}${path}")"
  HTTP_BODY="$(cat "$tmp_body")"
  rm -f "$tmp_body"

  if [ "$HTTP_STATUS" -lt 200 ] || [ "$HTTP_STATUS" -ge 300 ]; then
    local api_msg
    api_msg="$(printf '%s' "$HTTP_BODY" | jq -r '(.message // empty) + (if .errors then " (" + (.errors | tojson) + ")" else "" end)' 2>/dev/null || true)"
    echo "error: GitHub API $method $path failed with HTTP $HTTP_STATUS${api_msg:+: $api_msg}" >&2
    return 1
  fi
}

DRIFT_FOUND=0

for repo in "${TARGET_REPOS[@]}"; do
  desired_payload="$(build_payload "$repo")"

  if [ "$MODE" = "dry-run" ]; then
    echo "=== ${OWNER}/${repo} (enforcement=${EFFECTIVE_ENFORCEMENT}) ==="
    printf '%s\n' "$desired_payload" | jq .
    continue
  fi

  github_api GET "/repos/${OWNER}/${repo}/rulesets?includes_parents=false&per_page=100"
  matching_ids="$(printf '%s' "$HTTP_BODY" | jq -r --arg name "$RULESET_NAME" '[.[] | select(.name == $name and .target == "branch") | .id] | @tsv')"

  if [ -z "$matching_ids" ]; then
    if [ "$MODE" = "check" ]; then
      echo "${OWNER}/${repo}: DRIFT (missing ruleset '${RULESET_NAME}')"
      DRIFT_FOUND=1
    else
      github_api POST "/repos/${OWNER}/${repo}/rulesets" "$desired_payload"
      created_id="$(printf '%s' "$HTTP_BODY" | jq -r '.id')"
      echo "${OWNER}/${repo}: CREATED ruleset '${RULESET_NAME}' (id=${created_id}, enforcement=${EFFECTIVE_ENFORCEMENT})"
    fi
    continue
  fi

  match_count="$(printf '%s' "$HTTP_BODY" | jq -r --arg name "$RULESET_NAME" '[.[] | select(.name == $name and .target == "branch")] | length')"
  if [ "$match_count" -gt 1 ]; then
    echo "error: ${OWNER}/${repo} has ${match_count} branch rulesets named '${RULESET_NAME}' (ids: ${matching_ids}); resolve duplicates manually" >&2
    exit 1
  fi

  ruleset_id="$matching_ids"
  github_api GET "/repos/${OWNER}/${repo}/rulesets/${ruleset_id}"
  live_norm="$(printf '%s' "$HTTP_BODY" | normalize_ruleset)"
  desired_norm="$(printf '%s' "$desired_payload" | normalize_ruleset)"

  if [ "$live_norm" = "$desired_norm" ]; then
    echo "${OWNER}/${repo}: UNCHANGED ruleset '${RULESET_NAME}' (id=${ruleset_id}, enforcement=${EFFECTIVE_ENFORCEMENT}, zero drift)"
  elif [ "$MODE" = "check" ]; then
    echo "${OWNER}/${repo}: DRIFT ruleset '${RULESET_NAME}' (id=${ruleset_id})"
    diff -u <(printf '%s\n' "$live_norm") <(printf '%s\n' "$desired_norm") || true
    DRIFT_FOUND=1
  else
    github_api PUT "/repos/${OWNER}/${repo}/rulesets/${ruleset_id}" "$desired_payload"
    echo "${OWNER}/${repo}: UPDATED ruleset '${RULESET_NAME}' (id=${ruleset_id}, enforcement=${EFFECTIVE_ENFORCEMENT})"
  fi
done

if [ "$MODE" = "check" ] && [ "$DRIFT_FOUND" -ne 0 ]; then
  exit 1
fi
