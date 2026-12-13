#!/usr/bin/env bash
# ci_local.sh — run the full pr-check.yml gate suite locally, zero Actions minutes.
#
# Born from GH #500 (Actions spending limit exhausted): any environment with the
# repo's dev deps can produce the exact same verification GitHub-hosted runners
# would. Run before merging any PR and paste the summary as merge evidence.
#
#   bash scripts/ci_local.sh                  # compare against origin/main
#   bash scripts/ci_local.sh origin/develop   # custom compare ref
#
# Gate parity with .github/workflows/pr-check.yml. Network-dependent audits
# (semgrep, pip-audit, npm audit) are OPTIONAL: they warn when the tool or
# network is unavailable instead of failing the run.

set -u
COMPARE_BRANCH="${1:-origin/main}"
COMPARE_REF="$(git merge-base "$COMPARE_BRANCH" HEAD 2>/dev/null || echo "$COMPARE_BRANCH")"
ROOT="$(git rev-parse --show-toplevel)"
cd "$ROOT"

# npm guarantees Node is present for this gate. Route every Python command
# through the same cross-platform interpreter selector used by package.json,
# so macOS, Windows, worktrees, and AGENTNEXLIFY_PYTHON behave identically.
python() { node scripts/run_python.cjs "$@"; }

PASS=()
FAIL=()
SKIP=()

run_gate() { # name, required(1/0), command...
  local name="$1" required="$2"
  shift 2
  echo ""
  echo "=== GATE: $name ==="
  if "$@"; then
    PASS+=("$name")
  else
    if [ "$required" = "1" ]; then
      FAIL+=("$name")
    else
      SKIP+=("$name (optional — tool/network unavailable or advisory failure)")
    fi
  fi
}

dangerous_patterns() {
  local errors=0
  if grep -rnE "^[[:space:]]*from __future__ import annotations" backend/routers/ 2>/dev/null; then
    echo "ERROR: from __future__ import annotations in router files"
    errors=$((errors + 1))
  fi
  if grep -rn "sk_live_\|sk_test_\|sk-ant-" backend/ frontend/src/ \
      --include="*.py" --include="*.ts" --include="*.tsx" --include="*.js" --include="*.jsx" 2>/dev/null; then
    echo "ERROR: possible hardcoded secrets"
    errors=$((errors + 1))
  fi
  if git diff --name-only "$COMPARE_REF" HEAD 2>/dev/null | grep -q "\.env"; then
    echo "ERROR: .env file in diff"
    errors=$((errors + 1))
  fi
  [ "$errors" -eq 0 ]
}

migration_numbering() {
  local changed
  changed=$(git diff --name-only "$COMPARE_REF" HEAD -- migrations/ 2>/dev/null | grep -E '^migrations/[0-9]+' || true)
  [ -z "$changed" ] && { echo "No migration changes."; return 0; }
  local ok=0
  for f in $changed; do
    num=$(basename "$f" | grep -oE '^[0-9]+')
    count=$(ls migrations/ | grep -cE "^${num}_") || true
    if [ "$count" -gt 1 ]; then
      echo "ERROR: migration number $num collides ($count files)"
      ok=1
    fi
  done
  return $ok
}

hooks_installed() {
  # GitHub Actions have been dark since 2026-07-20 (GH #500), so the pre-push
  # hook is not a belt-and-braces extra any more — it is the only thing between
  # a bad commit and `main`. It is easy to miss because a fresh clone has no
  # hooks at all: .git/hooks ships only *.sample files.
  local hook_dir
  hook_dir="$(git rev-parse --git-path hooks 2>/dev/null || echo .git/hooks)"
  local missing=()
  for h in pre-commit pre-push prepare-commit-msg; do
    [ -x "$hook_dir/$h" ] || missing+=("$h")
  done
  if [ ${#missing[@]} -gt 0 ]; then
    echo "ERROR: git hooks not installed: ${missing[*]}"
    echo "  Fix: bash scripts/install-hooks.sh"
    echo "  Why it matters: Actions are dark (GH #500); these hooks are the gate."
    return 1
  fi
  echo "All git hooks installed."
  return 0
}

js_coverage() {
  # Only needed when JS/TS sources changed — the coverage gate skips otherwise.
  if git diff --name-only "$COMPARE_REF" HEAD | grep -qE '^(frontend/src/|demo-platform/src/|widget/|chrome-extension/).*\.(js|jsx|ts|tsx)$'; then
    (cd frontend && npm run test:coverage)
  else
    echo "No JS/TS source changes — lcov not required."
  fi
}

# Backend floor is cryptography>=50.0.2,<51. The off-site backup pin is
# cryptography>=42,<46. Those ranges cannot share an interpreter.
assert_backend_cryptography() {
  python - <<'PY'
import importlib.metadata
import sys

FLOOR = (50, 0, 2)
CEILING = (51,)


def parse_version(value):
    numbers = []
    for part in value.split("."):
        digits = []
        for char in part:
            if char.isdigit():
                digits.append(char)
            else:
                break
        if not digits:
            break
        numbers.append(int("".join(digits)))
    if not numbers:
        print(f"ERROR: cryptography version {value!r} is not numeric", file=sys.stderr)
        raise SystemExit(1)
    return tuple(numbers)


def compare(left, right):
    width = max(len(left), len(right))
    left = left + (0,) * (width - len(left))
    right = right + (0,) * (width - len(right))
    if left < right:
        return -1
    if left > right:
        return 1
    return 0


try:
    raw = importlib.metadata.version("cryptography")
except importlib.metadata.PackageNotFoundError:
    print("ERROR: cryptography is not installed in the backend interpreter", file=sys.stderr)
    raise SystemExit(1)

version = parse_version(raw)
if compare(version, FLOOR) < 0 or compare(version, CEILING) >= 0:
    print(
        f"ERROR: backend cryptography {raw} does not satisfy >=50.0.2,<51",
        file=sys.stderr,
    )
    raise SystemExit(1)
print(f"backend cryptography {raw} satisfies >=50.0.2,<51 ({sys.executable})")
PY
}

assert_backup_cryptography() {
  local venv_python="$1"
  "$venv_python" - <<'PY'
import importlib.metadata
import re
import sys
from pathlib import Path


def parse_version(value):
    numbers = []
    for part in value.split("."):
        digits = []
        for char in part:
            if char.isdigit():
                digits.append(char)
            else:
                break
        if not digits:
            break
        numbers.append(int("".join(digits)))
    if not numbers:
        print(f"ERROR: cryptography version {value!r} is not numeric", file=sys.stderr)
        raise SystemExit(1)
    return tuple(numbers)


def compare(left, right):
    width = max(len(left), len(right))
    left = left + (0,) * (width - len(left))
    right = right + (0,) * (width - len(right))
    if left < right:
        return -1
    if left > right:
        return 1
    return 0


requirement = None
for line in Path("ops/db-backup/requirements.txt").read_text(encoding="utf-8").splitlines():
    stripped = line.strip()
    if stripped.startswith("cryptography"):
        requirement = stripped
        break
match = None
if requirement is not None:
    match = re.fullmatch(r"cryptography>=([0-9]+(?:\.[0-9]+)*),<([0-9]+(?:\.[0-9]+)*)", requirement)
if match is None:
    print("ERROR: ops/db-backup/requirements.txt has no cryptography>=X,<Y pin", file=sys.stderr)
    raise SystemExit(1)

try:
    raw = importlib.metadata.version("cryptography")
except importlib.metadata.PackageNotFoundError:
    print("ERROR: cryptography is not installed in the backup interpreter", file=sys.stderr)
    raise SystemExit(1)

version = parse_version(raw)
floor = parse_version(match.group(1))
ceiling = parse_version(match.group(2))
if compare(version, floor) < 0 or compare(version, ceiling) >= 0:
    print(
        f"ERROR: backup cryptography {raw} does not satisfy {requirement}",
        file=sys.stderr,
    )
    raise SystemExit(1)
print(f"backup cryptography {raw} satisfies {requirement} ({sys.executable})")
PY
}

backup_venv_python() {
  local venv_dir="$1"
  if [ -x "$venv_dir/Scripts/python.exe" ]; then
    printf '%s\n' "$venv_dir/Scripts/python.exe"
    return 0
  fi
  if [ -x "$venv_dir/bin/python" ]; then
    printf '%s\n' "$venv_dir/bin/python"
    return 0
  fi
  echo "ERROR: isolated backup venv is missing Scripts/python.exe and bin/python: $venv_dir" >&2
  return 1
}

cleanup_backup_venv() {
  local venv_dir="$1"
  if [ -n "$venv_dir" ] && [ -d "$venv_dir" ]; then
    rm -rf "$venv_dir"
    return $?
  fi
  return 0
}

# pg_dump --version must succeed. age must be discoverable and must not run.
# Native Windows CreateProcess does not execute .bat/.cmd for an extensionless
# argv, so the Windows files are real console-launcher executables.
prepare_backup_command_shims() {
  local shim_dir="$1"
  local venv_python="$2"
  mkdir -p "$shim_dir" || return $?
  printf '%s\n' '#!/bin/sh' 'if [ "$#" -eq 1 ] && [ "$1" = "--version" ]; then' 'echo "pg_dump (PostgreSQL) 16.0 shim"' 'exit 0' 'fi' 'exit 1' > "$shim_dir/pg_dump" || return $?
  printf '%s\n' '#!/bin/sh' 'exit 1' > "$shim_dir/age" || return $?
  chmod +x "$shim_dir/pg_dump" "$shim_dir/age" || return $?
  "$venv_python" - "$shim_dir" << 'PY' || return $?
import pathlib
import platform
import struct
import sys
import zipfile
from io import BytesIO

from pip._vendor.distlib.scripts import enquote_executable
import pip._vendor.distlib as distlib

shim_dir = pathlib.Path(sys.argv[1])
bits = "64" if struct.calcsize("P") == 8 else "32"
machine = platform.machine().lower()
arm = "-arm" if machine in {"arm64", "aarch64"} else ""
launcher_name = "t%s%s.exe" % (bits, arm)
launcher_path = pathlib.Path(distlib.__file__).resolve().parent / launcher_name
if not launcher_path.is_file():
    print("ERROR: missing Windows console launcher %s" % launcher_path, file=sys.stderr)
    raise SystemExit(1)
launcher = launcher_path.read_bytes()
executable = enquote_executable(str(pathlib.Path(sys.executable)))
shebang = b"#!" + executable.encode("utf-8") + b"\n"
script = b"""import pathlib
import sys
name = pathlib.Path(sys.argv[0]).stem.lower()
if name.startswith("pg_dump") and sys.argv[1:] == ["--version"]:
    print("pg_dump (PostgreSQL) 16.0 shim")
    raise SystemExit(0)
raise SystemExit(1)
"""
stream = BytesIO()
with zipfile.ZipFile(stream, "w") as archive:
    archive.writestr("__main__.py", script)
payload = launcher + shebang + stream.getvalue()
for stem in ("pg_dump", "age"):
    (shim_dir / (stem + ".exe")).write_bytes(payload)
PY
  printf '%s\n' "$shim_dir"
}

run_isolated_offsite_backup_tests() {
  local venv_dir=""
  local venv_python=""
  local shim_dir=""
  local status=0
  local rm_status=0
  local crypto_status=0

  assert_backend_cryptography || return $?

  venv_dir="$(python -c 'import tempfile; print(tempfile.mkdtemp(prefix="agentnexlify-backup-tests-"))')" || return $?
  if [ -z "$venv_dir" ] || [ ! -d "$venv_dir" ]; then
    echo "ERROR: backup isolation did not create a native temporary directory" >&2
    return 1
  fi

  python -m venv "$venv_dir" || status=$?
  if [ "$status" -eq 0 ]; then
    venv_python="$(backup_venv_python "$venv_dir")" || status=$?
  fi
  # PyPI pip ships the distlib console launchers used for the Windows exes.
  # Debian ensurepip does not.
  if [ "$status" -eq 0 ]; then
    "$venv_python" -m pip install -q --upgrade pip || status=$?
  fi
  # Root tests/conftest.py imports the backend app. Install that stack first,
  # then apply the backup pin so this interpreter ends on cryptography>=42,<46.
  # pywebpush cannot be installed beside that pin (it requires cryptography>=47).
  if [ "$status" -eq 0 ]; then
    grep -v -E '^[[:space:]]*pywebpush([<=>!~[:space:]]|$)' "backend/requirements.txt" > "$venv_dir/backend-requirements-isolated.txt" || status=$?
  fi
  if [ "$status" -eq 0 ]; then
    "$venv_python" -m pip install -q -r "$venv_dir/backend-requirements-isolated.txt" pytest pytest-asyncio pytest-timeout || status=$?
  fi
  if [ "$status" -eq 0 ]; then
    "$venv_python" -m pip install -q -r "ops/db-backup/requirements.txt" || status=$?
  fi
  if [ "$status" -eq 0 ]; then
    "$venv_python" -m pip check || status=$?
  fi
  if [ "$status" -eq 0 ]; then
    assert_backup_cryptography "$venv_python" || status=$?
  fi
  if [ "$status" -eq 0 ]; then
    shim_dir="$(prepare_backup_command_shims "$venv_dir/backup-shims" "$venv_python")" || status=$?
  fi
  if [ "$status" -eq 0 ]; then
    PATH="$shim_dir:$PATH" "$venv_python" -m pytest "tests/test_postgres_offsite_backup.py" -q || status=$?
  fi

  cleanup_backup_venv "$venv_dir" || rm_status=$?
  assert_backend_cryptography || crypto_status=$?
  if [ "$status" -ne 0 ]; then
    return "$status"
  fi
  if [ "$rm_status" -ne 0 ]; then
    return "$rm_status"
  fi
  return "$crypto_status"
}

run_backend_tests_with_coverage() {
  local status=0
  local crypto_status=0
  assert_backend_cryptography || return $?
  python -m pytest backend/tests/ tests/ --ignore=tests/test_postgres_offsite_backup.py -q --cov=backend --cov-report=xml:coverage-python.xml || status=$?
  assert_backend_cryptography || crypto_status=$?
  if [ "$status" -ne 0 ]; then
    return "$status"
  fi
  return "$crypto_status"
}

# Sourcing this file loads the gate functions without launching the suite.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
run_gate "diff hygiene (git diff --check)" 1 git diff --check "$COMPARE_REF" HEAD
run_gate "dangerous patterns" 1 dangerous_patterns
run_gate "agent system guardrails" 1 python scripts/check_agent_system.py
run_gate "project invariants" 1 python scripts/check_project_invariants.py
run_gate "instruction budget" 1 python scripts/check_instruction_budget.py
run_gate "root quick check" 1 npm run check:quick --silent
# The Agent OS engine (departments, orchestrator, action layer) lives in
# agent-service; node:test, no network or database, so it is cheap to gate here.
run_gate "Agent OS engine (agent-service)" 1 sh -c "cd agent-service && npm run typecheck --silent && npm test"
run_gate "JS/TS test quality lint" 1 npm run lint:test-quality --silent
run_gate "Python test quality lint" 1 python scripts/lint_python_test_quality.py
run_gate "local Python test refs" 1 python scripts/check_test_local_refs.py
run_gate "managed agents preflight" 1 python scripts/managed_agents/preflight.py
# `tests/` as well as `backend/tests/`. pr-check.yml runs `tests` plus an
# explicit ~90-file list; this used to run backend/tests/ alone, so the root
# `tests/` directory (admin analytics, widget API, marketing infra, stripe
# webhook, …) was covered by CI but NOT by the local gate that is supposed to
# stand in for it while Actions are dark. That is the parity gap most likely
# to let a real regression through.
# tests/test_postgres_offsite_backup.py is the one root node run in the
# isolated backup interpreter above. Every other collected node stays here.
run_gate "off-site backup tests (isolated)" 1 run_isolated_offsite_backup_tests
run_gate "backend tests + coverage" 1 run_backend_tests_with_coverage
run_gate "key vault 100% coverage" 1 python -m pytest backend/tests/test_integration_key_vault.py -q \
  --cov=backend.services.integration_key_vault --cov-branch --cov-fail-under=100
run_gate "JS coverage (when JS changed)" 1 js_coverage
run_gate "changed-lines coverage >=85% py / >=80% js" 1 python scripts/check_changed_lines_coverage.py \
  --compare-branch "$COMPARE_REF" \
  --python-report coverage-python.xml --python-fail-under 85 \
  --js-report frontend/coverage/lcov.info --js-fail-under 80
run_gate "migration numbering" 1 migration_numbering
# Blocking in pr-check.yml and in scripts/hooks/pre-push (CHECK 10), but was
# missing here — so it was enforced only for people who had installed the hook.
run_gate "migrations logged in schema-log" 1 python scripts/check_migration_schema_log.py \
  --compare-branch "$COMPARE_REF"
# Actions are dark (GH #500), so this local gate is the real gate. If the
# pre-push hook is not installed, nothing catches a bad push before it lands.
run_gate "git hooks installed" 1 hooks_installed
if git diff --name-only "$COMPARE_REF" HEAD | grep -q '^frontend/'; then
  run_gate "frontend tests" 1 sh -c "cd frontend && npm run test -- --run"
  run_gate "frontend build" 1 sh -c "cd frontend && npm run build"
else
  SKIP+=("frontend tests/build (no frontend/ changes)")
fi
run_gate "AgentShield config scan" 1 npm run agent-config:scan --silent
run_gate "semgrep appsec scan (optional)" 0 sh -c "command -v semgrep >/dev/null && semgrep scan --config auto --error -q"
run_gate "pip-audit backend deps (optional)" 0 sh -c "command -v pip-audit >/dev/null && pip-audit -r backend/requirements.txt --progress-spinner off"
run_gate "npm audit frontend (optional)" 0 sh -c "cd frontend && npm audit --audit-level=high"
# pr-check.yml audits the ROOT package too; this gate was missing here.
run_gate "npm audit root (optional)" 0 npm audit --audit-level=high

echo ""
echo "==================== CI LOCAL SUMMARY ===================="
echo "Compare ref: $COMPARE_REF ($(git rev-parse --short HEAD) vs $COMPARE_BRANCH)"
for g in "${PASS[@]}";  do echo "  PASS  $g"; done
for g in "${SKIP[@]+"${SKIP[@]}"}"; do echo "  SKIP  $g"; done
for g in "${FAIL[@]+"${FAIL[@]}"}"; do echo "  FAIL  $g"; done
echo "=========================================================="
if [ "${#FAIL[@]}" -gt 0 ]; then
  echo "RESULT: FAIL (${#FAIL[@]} required gate(s) failed)"
  exit 1
fi
echo "RESULT: PASS (${#PASS[@]} required gates green)"
fi
