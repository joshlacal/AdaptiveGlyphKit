#!/usr/bin/env bash
# Offline integration test suite for Scripts/sync-main-rulesets.sh and
# .github/rulesets/main-branch-rulesets.json.
#
# Runs against a local loopback mock GitHub Repository Rulesets REST API server
# bound to 127.0.0.1 on an ephemeral port. Never contacts GitHub or applies any
# live rulesets.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SYNC_SCRIPT="$SCRIPT_DIR/sync-main-rulesets.sh"
MANIFEST_PATH="$REPO_ROOT/.github/rulesets/main-branch-rulesets.json"

for cmd in bash jq curl python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "error: required command '$cmd' is not installed" >&2
    exit 1
  fi
done

bash -n "$SYNC_SCRIPT"
jq empty "$MANIFEST_PATH"

python3 - "$SYNC_SCRIPT" "$MANIFEST_PATH" "$REPO_ROOT" <<'PY'
import http.server
import itertools
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import threading
import urllib.parse

sync_script = sys.argv[1]
manifest_path = sys.argv[2]
repo_root = Path(sys.argv[3])


def load_yaml_file(path):
    """Parse a YAML file using PyYAML if available, falling back to ruby or yq."""
    try:
        import yaml  # type: ignore

        with open(path, "r", encoding="utf-8") as fh:
            return yaml.safe_load(fh)
    except ModuleNotFoundError:
        pass

    if shutil.which("ruby"):
        res = subprocess.run(
            [
                "ruby",
                "-ryaml",
                "-rjson",
                "-e",
                "puts JSON.generate(YAML.load_file(ARGV[0]))",
                str(path),
            ],
            capture_output=True,
            text=True,
            check=True,
        )
        return json.loads(res.stdout)

    if shutil.which("yq"):
        res = subprocess.run(
            ["yq", ".", str(path)],
            capture_output=True,
            text=True,
            check=True,
        )
        return json.loads(res.stdout)

    raise RuntimeError(f"no YAML parser available (PyYAML, ruby, or yq) to read {path}")


def workflow_triggers_on_pull_request(doc):
    # YAML 1.1 parsers decode unquoted `on:` as boolean True (or JSON string "true").
    triggers = doc.get("on")
    if triggers is None:
        triggers = doc.get(True)
    if triggers is None:
        triggers = doc.get("true")
    if isinstance(triggers, str):
        return triggers == "pull_request"
    if isinstance(triggers, list):
        return "pull_request" in triggers
    if isinstance(triggers, dict):
        return "pull_request" in triggers
    return False


def job_skipped_on_pull_request(job_def):
    cond = job_def.get("if")
    if cond is False:
        return True
    if not isinstance(cond, str):
        return False
    normalized = re.sub(r"\s+", " ", cond.strip())
    return (
        "github.event_name != 'pull_request'" in normalized
        or 'github.event_name != "pull_request"' in normalized
    )


def _parse_pr_matrix_axis(value):
    if isinstance(value, list):
        return value
    if isinstance(value, str):
        m = re.match(
            r"^\$\{\{\s*fromJSON\(\s*github\.event_name\s*==\s*['\"]pull_request['\"]\s*&&\s*'(\[.*?\])'\s*\|\|",
            value.strip(),
        )
        if m:
            parsed = json.loads(m.group(1))
            if isinstance(parsed, list):
                return parsed
    return None


def expand_matrix_combinations(matrix_def):
    if not isinstance(matrix_def, dict):
        return []
    axes = []
    for k, v in matrix_def.items():
        if k in ("include", "exclude"):
            continue
        parsed = _parse_pr_matrix_axis(v)
        if parsed is not None:
            axes.append((k, parsed))
    excludes = matrix_def.get("exclude") or []
    includes = matrix_def.get("include") or []

    combos = []
    if axes:
        keys = [k for k, _ in axes]
        for values in itertools.product(*(v for _, v in axes)):
            combo = dict(zip(keys, values))
            if any(
                isinstance(ex, dict) and all(combo.get(ek) == ev for ek, ev in ex.items())
                for ex in excludes
            ):
                continue
            combos.append(combo)

    axis_keys = {k for k, _ in axes}
    for inc in includes:
        if not isinstance(inc, dict):
            continue
        matched = False
        for combo in combos:
            if all(combo.get(k) == inc[k] for k in axis_keys if k in inc):
                combo.update(inc)
                matched = True
        if not matched:
            combos.append(dict(inc))

    return combos


def expand_job_check_names(job_id, job_def):
    base_name = job_def.get("name") or job_id
    strategy = job_def.get("strategy")
    if not isinstance(strategy, dict) or not isinstance(strategy.get("matrix"), dict):
        return [base_name]

    combos = expand_matrix_combinations(strategy["matrix"])
    if not combos:
        return [base_name]

    expr_re = re.compile(r"\$\{\{\s*matrix\.([A-Za-z0-9_-]+)\s*\}\}")
    names = []
    for combo in combos:
        if expr_re.search(base_name):
            rendered = expr_re.sub(lambda m: str(combo.get(m.group(1), "")), base_name)
            names.append(rendered)
        else:
            suffix = ", ".join(str(v) for v in combo.values())
            names.append(f"{base_name} ({suffix})")
    return names


def collect_pr_check_names(root_dir):
    workflows_dir = root_dir / ".github" / "workflows"
    workflow_files = sorted(
        p for p in workflows_dir.iterdir() if p.suffix in (".yml", ".yaml")
    )
    checks = []
    for wf_path in workflow_files:
        doc = load_yaml_file(wf_path)
        if not isinstance(doc, dict) or not workflow_triggers_on_pull_request(doc):
            continue
        jobs = doc.get("jobs") or {}
        for job_id, job_def in jobs.items():
            if not isinstance(job_def, dict) or job_skipped_on_pull_request(job_def):
                continue
            uses = job_def.get("uses")
            if isinstance(uses, str) and uses.startswith("./"):
                caller_name = job_def.get("name") or job_id
                reusable_path = root_dir / uses[2:]
                reusable_doc = load_yaml_file(reusable_path)
                reusable_jobs = (reusable_doc or {}).get("jobs") or {}
                for sub_id, sub_def in reusable_jobs.items():
                    if not isinstance(sub_def, dict) or job_skipped_on_pull_request(sub_def):
                        continue
                    for sub_name in expand_job_check_names(sub_id, sub_def):
                        checks.append(f"{caller_name} / {sub_name}")
            else:
                checks.extend(expand_job_check_names(job_id, job_def))
    return checks


def validate_manifest_against_workflow_checks(repo_name, workflow_checks, manifest_checks):
    dup_workflow = [c for c in set(workflow_checks) if workflow_checks.count(c) > 1]
    if dup_workflow:
        raise AssertionError(
            f"{repo_name}: duplicate workflow check names derived from YAML: {sorted(dup_workflow)}"
        )
    dup_manifest = [c for c in set(manifest_checks) if manifest_checks.count(c) > 1]
    if dup_manifest:
        raise AssertionError(
            f"{repo_name}: duplicate required_status_checks in manifest: {sorted(dup_manifest)}"
        )
    missing_from_manifest = sorted(set(workflow_checks) - set(manifest_checks))
    stale_in_manifest = sorted(set(manifest_checks) - set(workflow_checks))
    if missing_from_manifest or stale_in_manifest:
        parts = [f"{repo_name}: workflow/manifest status check drift detected:"]
        if missing_from_manifest:
            parts.append(f"  missing from manifest: {missing_from_manifest}")
        if stale_in_manifest:
            parts.append(f"  stale in manifest:     {stale_in_manifest}")
        raise AssertionError("\n".join(parts))


with open(manifest_path, "r", encoding="utf-8") as fh:
    manifest = json.load(fh)

# 1. Manifest defaults and reconciled check names
assert manifest["owner"] == "joshlacal", manifest["owner"]
assert manifest["ruleset"]["enforcement"] == "active", (
    f"expected default manifest enforcement 'active', got {manifest['ruleset']['enforcement']!r}"
)

expected_checks = {
    "AdaptiveGlyphKit": [
        "minimum-xcode",
        "platform-matrix (macos)",
        "platform-matrix (ios)",
        "watchos",
        "docs-pages / Build DocC site",
    ],
    "BluemojiKit": [
        "Run Swift tests",
        "Build iOS simulator SDK in Release",
        "docs-pages / Build DocC site",
    ],
    "CatbirdBrand": [
        "Validate tokens and codegen parity",
        "Test and build SDKs",
        "docs-pages / Build DocC site",
    ],
    "PetrelBluemoji": [
        "Validate lexicons and codegen drift",
        "Run Swift tests",
        "Build iOS simulator SDK in Release",
        "docs-pages / Build DocC site",
    ],
}

actual_checks = {r["name"]: r["required_status_checks"] for r in manifest["repositories"]}
assert actual_checks == expected_checks, (
    f"manifest required_status_checks mismatch:\nactual:   {actual_checks}\nexpected: {expected_checks}"
)
for repo_name, checks in actual_checks.items():
    assert len(checks) == len(set(checks)), f"{repo_name}: duplicate checks in manifest: {checks}"

# 1b. Workflow YAML drift validation for AdaptiveGlyphKit
workflow_checks = collect_pr_check_names(repo_root)
validate_manifest_against_workflow_checks(
    "AdaptiveGlyphKit", workflow_checks, actual_checks["AdaptiveGlyphKit"]
)

# Verify CI concurrency only cancels pull_request runs (never main pushes)
ci_doc = load_yaml_file(repo_root / ".github" / "workflows" / "ci.yml")
assert ci_doc["concurrency"]["cancel-in-progress"] == "${{ github.event_name == 'pull_request' }}", (
    f"expected pull_request-only cancel-in-progress in ci.yml, got {ci_doc['concurrency']!r}"
)

# Negative drift checks: validator must fail and name the mismatched check
try:
    validate_manifest_against_workflow_checks(
        "AdaptiveGlyphKit",
        workflow_checks + ["renamed-job"],
        actual_checks["AdaptiveGlyphKit"],
    )
    raise AssertionError("expected drift validator to fail on extra workflow check")
except AssertionError as exc:
    assert "renamed-job" in str(exc), str(exc)

try:
    validate_manifest_against_workflow_checks(
        "AdaptiveGlyphKit",
        [c for c in workflow_checks if c != "platform-matrix (ios)"],
        actual_checks["AdaptiveGlyphKit"],
    )
    raise AssertionError("expected drift validator to fail on stale manifest check")
except AssertionError as exc:
    assert "platform-matrix (ios)" in str(exc), str(exc)


class MockGitHubState:
    def __init__(self):
        self.lock = threading.Lock()
        self.next_id = 100
        self.rulesets = {}  # (owner, repo) -> {id: payload}
        self.requests = []  # list of (method, path, body, auth)

    def reset_requests(self):
        with self.lock:
            self.requests.clear()

    def snapshot_requests(self):
        with self.lock:
            return list(self.requests)


state = MockGitHubState()


class MockGitHubHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def _send_json(self, code, payload):
        encoded = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def _handle(self, method):
        parsed = urllib.parse.urlparse(self.path)
        parts = [p for p in parsed.path.split("/") if p]
        length = int(self.headers.get("Content-Length", "0"))
        raw_body = self.rfile.read(length).decode("utf-8") if length > 0 else ""
        body = json.loads(raw_body) if raw_body else None
        auth = self.headers.get("Authorization", "")

        with state.lock:
            state.requests.append((method, parsed.path, body, auth))

            if len(parts) < 4 or parts[0] != "repos" or parts[3] != "rulesets":
                self._send_json(404, {"message": "Not Found"})
                return

            owner, repo = parts[1], parts[2]
            repo_store = state.rulesets.setdefault((owner, repo), {})

            if len(parts) == 4 and method == "GET":
                summaries = [
                    {
                        "id": rs_id,
                        "name": rs["name"],
                        "target": rs["target"],
                        "enforcement": rs["enforcement"],
                    }
                    for rs_id, rs in sorted(repo_store.items())
                ]
                self._send_json(200, summaries)
                return

            if len(parts) == 4 and method == "POST":
                rs_id = state.next_id
                state.next_id += 1
                stored = dict(body)
                stored["id"] = rs_id
                stored["source_type"] = "Repository"
                stored["source"] = f"{owner}/{repo}"
                repo_store[rs_id] = stored
                self._send_json(201, stored)
                return

            if len(parts) == 5:
                rs_id = int(parts[4])
                if rs_id not in repo_store:
                    self._send_json(404, {"message": "Not Found"})
                    return
                if method == "GET":
                    self._send_json(200, repo_store[rs_id])
                    return
                if method == "PUT":
                    stored = dict(body)
                    stored["id"] = rs_id
                    stored["source_type"] = "Repository"
                    stored["source"] = f"{owner}/{repo}"
                    repo_store[rs_id] = stored
                    self._send_json(200, stored)
                    return

            self._send_json(405, {"message": "Method Not Allowed"})

    def do_GET(self):
        self._handle("GET")

    def do_POST(self):
        self._handle("POST")

    def do_PUT(self):
        self._handle("PUT")


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockGitHubHandler)
port = server.server_address[1]
api_base = f"http://127.0.0.1:{port}"
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()


def run_sync(args, token="test-token"):
    env = dict(os.environ)
    env.pop("GITHUB_TOKEN", None)
    env.pop("GH_TOKEN", None)
    if token is not None:
        env["GITHUB_TOKEN"] = token
    cmd = ["bash", sync_script, "--api-base", api_base] + args
    return subprocess.run(cmd, env=env, capture_output=True, text=True)


try:
    # 2. Dry-run path: no token required, zero HTTP calls, defaults to active
    state.reset_requests()
    res = run_sync(["--dry-run"], token=None)
    assert res.returncode == 0, res.stderr
    assert state.snapshot_requests() == [], f"dry-run made unexpected HTTP calls: {state.snapshot_requests()}"
    for repo_name in expected_checks:
        assert f"=== joshlacal/{repo_name} (enforcement=active) ===" in res.stdout, res.stdout
    assert '"platform-matrix (macos)"' in res.stdout
    assert '"docs-pages / Build DocC site"' in res.stdout
    assert '"Run Swift tests"' in res.stdout
    assert '"Validate lexicons and codegen drift"' in res.stdout

    # Dry-run with --repo filter and --evaluate override
    state.reset_requests()
    res = run_sync(["--dry-run", "--evaluate", "--repo", "BluemojiKit"], token=None)
    assert res.returncode == 0, res.stderr
    assert state.snapshot_requests() == []
    assert "=== joshlacal/BluemojiKit (enforcement=evaluate) ===" in res.stdout
    assert "AdaptiveGlyphKit" not in res.stdout
    json_payload_str = res.stdout.split("\n", 1)[1]
    dry_payload = json.loads(json_payload_str)
    assert dry_payload["enforcement"] == "evaluate"
    checks_rule = [r for r in dry_payload["rules"] if r["type"] == "required_status_checks"][0]
    assert [c["context"] for c in checks_rule["parameters"]["required_status_checks"]] == expected_checks["BluemojiKit"]

    # 3. Default path (no mode flag): read-only audit, GET-only, never mutates
    state.reset_requests()
    res = run_sync([])
    assert res.returncode == 1, f"expected drift exit 1, got {res.returncode}: {res.stdout}\n{res.stderr}"
    reqs = state.snapshot_requests()
    assert len(reqs) == 4, f"expected 4 GET requests, got {reqs}"
    assert all(method == "GET" for method, _, _, _ in reqs), f"default mode sent non-GET request: {reqs}"
    assert all(auth == "Bearer test-token" for _, _, _, auth in reqs)
    for repo_name in expected_checks:
        assert f"joshlacal/{repo_name}: DRIFT (missing ruleset 'Protect main')" in res.stdout
    assert state.rulesets == {("joshlacal", r): {} for r in expected_checks}

    # Explicit --check matches default behavior
    state.reset_requests()
    res = run_sync(["--check", "--repo", "BluemojiKit"])
    assert res.returncode == 1
    reqs = state.snapshot_requests()
    assert len(reqs) == 1 and reqs[0][0] == "GET" and "/repos/joshlacal/BluemojiKit/rulesets" == reqs[0][1]

    # 4. Write guardrails: --apply without --repo, invalid --repo, conflicting flags, missing token
    state.reset_requests()
    res = run_sync(["--apply"])
    assert res.returncode == 2, f"expected exit 2 when --apply omits --repo, got {res.returncode}"
    assert "--repo" in res.stderr
    assert state.snapshot_requests() == [], "refused --apply must make zero HTTP requests"

    state.reset_requests()
    res = run_sync(["--apply", "--repo", "DoesNotExist"])
    assert res.returncode == 1
    assert state.snapshot_requests() == []

    for combo in (
        ["--apply", "--dry-run", "--repo", "AdaptiveGlyphKit"],
        ["--dry-run", "--apply", "--repo", "AdaptiveGlyphKit"],
        ["--apply", "--check", "--repo", "AdaptiveGlyphKit"],
        ["--check", "--dry-run"],
    ):
        state.reset_requests()
        res = run_sync(combo)
        assert res.returncode == 2, f"expected exit 2 for {combo}, got {res.returncode}"
        assert state.snapshot_requests() == [], f"conflicting flags {combo} made HTTP calls"

    state.reset_requests()
    res = run_sync(["--apply", "--repo", "AdaptiveGlyphKit"], token=None)
    assert res.returncode == 1
    assert state.snapshot_requests() == []

    # 5. Explicit apply path: staged rollout starting with --evaluate
    state.reset_requests()
    res = run_sync(["--apply", "--evaluate", "--repo", "AdaptiveGlyphKit"])
    assert res.returncode == 0, res.stderr
    assert "joshlacal/AdaptiveGlyphKit: CREATED ruleset 'Protect main' (id=100, enforcement=evaluate)" in res.stdout
    reqs = state.snapshot_requests()
    assert [(m, p) for m, p, _, _ in reqs] == [
        ("GET", "/repos/joshlacal/AdaptiveGlyphKit/rulesets"),
        ("POST", "/repos/joshlacal/AdaptiveGlyphKit/rulesets"),
    ]
    assert len(state.rulesets[("joshlacal", "AdaptiveGlyphKit")]) == 1
    for untouched in ("BluemojiKit", "CatbirdBrand", "PetrelBluemoji"):
        assert state.rulesets[("joshlacal", untouched)] == {}, f"{untouched} should remain untouched"

    # Read-only check succeeds with --evaluate, detects drift against default active manifest
    state.reset_requests()
    res = run_sync(["--evaluate", "--repo", "AdaptiveGlyphKit"])
    assert res.returncode == 0, res.stdout + res.stderr
    assert "joshlacal/AdaptiveGlyphKit: UNCHANGED ruleset 'Protect main' (id=100, enforcement=evaluate, zero drift)" in res.stdout
    assert all(m == "GET" for m, _, _, _ in state.snapshot_requests())

    state.reset_requests()
    res = run_sync(["--repo", "AdaptiveGlyphKit"])
    assert res.returncode == 1
    assert all(m == "GET" for m, _, _, _ in state.snapshot_requests())

    # Idempotent re-apply in evaluate mode performs zero writes
    state.reset_requests()
    res = run_sync(["--apply", "--evaluate", "--repo", "AdaptiveGlyphKit", "--repo", "AdaptiveGlyphKit"])
    assert res.returncode == 0, res.stderr
    assert "UNCHANGED" in res.stdout
    assert all(m == "GET" for m, _, _, _ in state.snapshot_requests())

    # Explicit apply with --active on multiple named targets: PUT existing + POST new
    state.reset_requests()
    res = run_sync(["--apply", "--active", "--repo", "AdaptiveGlyphKit", "--repo", "BluemojiKit"])
    assert res.returncode == 0, res.stderr
    assert "joshlacal/AdaptiveGlyphKit: UPDATED ruleset 'Protect main' (id=100, enforcement=active)" in res.stdout
    assert "joshlacal/BluemojiKit: CREATED ruleset 'Protect main' (id=101, enforcement=active)" in res.stdout
    assert state.rulesets[("joshlacal", "CatbirdBrand")] == {}
    assert state.rulesets[("joshlacal", "PetrelBluemoji")] == {}

    bluemoji_rs = state.rulesets[("joshlacal", "BluemojiKit")][101]
    assert bluemoji_rs["enforcement"] == "active"
    assert bluemoji_rs["conditions"] == {"ref_name": {"include": ["~DEFAULT_BRANCH"], "exclude": []}}
    assert bluemoji_rs["bypass_actors"] == [
        {"actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "pull_request"}
    ]
    rules_by_type = {r["type"]: r for r in bluemoji_rs["rules"]}
    assert set(rules_by_type.keys()) == {"deletion", "non_fast_forward", "pull_request", "required_status_checks"}
    assert rules_by_type["pull_request"]["parameters"] == {
        "dismiss_stale_reviews_on_push": True,
        "require_code_owner_review": True,
        "require_last_push_approval": False,
        "required_approving_review_count": 1,
        "required_review_thread_resolution": False,
    }
    assert [
        c["context"] for c in rules_by_type["required_status_checks"]["parameters"]["required_status_checks"]
    ] == expected_checks["BluemojiKit"]

    # Remote drift detection in default read-only mode (active) followed by targeted repair
    rules_by_type["required_status_checks"]["parameters"]["required_status_checks"] = [
        {"context": "docs-pages / Build DocC site"}
    ]
    state.reset_requests()
    res = run_sync(["--repo", "BluemojiKit"])
    assert res.returncode == 1
    assert "joshlacal/BluemojiKit: DRIFT ruleset 'Protect main' (id=101)" in res.stdout
    assert all(m == "GET" for m, _, _, _ in state.snapshot_requests())

    state.reset_requests()
    res = run_sync(["--apply", "--repo", "BluemojiKit"])
    assert res.returncode == 0, res.stderr
    assert "joshlacal/BluemojiKit: UPDATED ruleset 'Protect main' (id=101, enforcement=active)" in res.stdout
    assert any(m == "PUT" for m, _, _, _ in state.snapshot_requests())

    state.reset_requests()
    res = run_sync(["--repo", "BluemojiKit"])
    assert res.returncode == 0, res.stdout + res.stderr
    assert "joshlacal/BluemojiKit: UNCHANGED ruleset 'Protect main' (id=101, enforcement=active, zero drift)" in res.stdout
    assert all(m == "GET" for m, _, _, _ in state.snapshot_requests())

    print("PASS: all offline sync-main-rulesets tests passed")
finally:
    server.shutdown()
    server.server_close()
PY
