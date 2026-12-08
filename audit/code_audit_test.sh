#!/bin/bash
# -----------------------------------------------------------------------------
# Unit test suite for code_audit.sh (code_audit_test.sh)
# v1.0.1xg  2026/05/12  XDG
#
# -----------------------------------------------------------------------------
# OBJECTIVES:
#   1. Orchestration Validation: Verify that code_audit.sh correctly initializes
#      and executes all registered tools across Python, Go, Node.js, and Bash.
#   2. Flag Integrity: Ensure that auto-correction flags (--fix, --write) are
#      propagated ONLY when explicitly requested, maintaining a zero-impact default.
#   3. Environment Isolation: Provide a self-contained, high-fidelity sandbox
#      that does not require actual security binaries to be installed.
#
# CORE COMPONENTS:
#   1. Sandbox Engine: Uses isolated TEST_ROOT and PATH injection to intercept
#      orchestrator calls.
#   2. Mock Generator: Dynamically creates tracking binaries based on the
#      orchestrator's internal tool registries.
#   3. Verification Matrix: Comparative logic that evaluates cumulative mock
#      argument history against expected test vectors.
#
# FUNCTIONALITY:
#   The suite performs "Black Box" testing of the orchestrator. It extracts the
#   official tool list from the source code, generates mock replacements, and
#   verifies that each replacement was called with the correct environmental
#   context and flags across all supported ecosystems (Python, Go, Node, Bash).
#
# DATA FLOW:
#   [Registry Discovery] -> [Mock Generation] -> [PATH Injection] ->
#   [Orchestrator Execution] -> [Mock Signal Capture] -> [Result Analysis]
# -----------------------------------------------------------------------------

# Purpose: Mocks toolchain and validates orchestration logic.

set -Eeuo pipefail

# 0. Platform Detection & Path Normalization Helper
# -----------------------------------------------------------------------------
os_type=$(uname -s)
[[ "$os_type" == *"CYGWIN"* ]] && IS_CYGWIN=true || IS_CYGWIN=false
[[ "$os_type" == *"MSYS"* || "$os_type" == *"MINGW"* ]] && IS_MSYS=true || IS_MSYS=false

format_path() {
  local path="$1"
  if command -v cygpath > /dev/null 2>&1; then
    cygpath -m "$path"
  else
    echo "$path"
  fi
}

# 1. Environment Setup & Configuration
# -----------------------------------------------------------------------------
CONST_SUB_MOCK="mock_bin"
CONST_SUB_WS="workspace"
CONST_SUB_MARKS="marks"
CONST_SUB_ROOT="unitests"

# We use a unique TEST_UUID to prevent collisions between parallel test runs.
if command -v uuidgen > /dev/null 2>&1; then
  TEST_UUID="$(uuidgen)"
else
  # Fallback: Use kernel random uuid if available, else use hashed timestamp
  TEST_UUID=$(cat /proc/sys/kernel/random/uuid 2> /dev/null || date +%s%N | cksum | cut -d' ' -f1)
fi
# TEST_ROOT is the global sandbox where mocks, workspace, and results reside.
# We keep the RAW POSIX path for internal shell commands.
TEST_ROOT_RAW="${TMPDIR:-$TEMP}/$CONST_SUB_ROOT/$TEST_UUID"

# Export FORMATTED paths for the orchestrator consumption
MOCK_BIN=$(format_path "$TEST_ROOT_RAW/$CONST_SUB_MOCK")
export MOCK_BIN
WORKSPACE=$(format_path "$TEST_ROOT_RAW/$CONST_SUB_WS")
export WORKSPACE
MARKS=$(format_path "$TEST_ROOT_RAW/$CONST_SUB_MARKS")
export MARKS

echo "--> Initializing Test Environment: $TEST_ROOT_RAW"
mkdir -p "$TEST_ROOT_RAW/$CONST_SUB_MOCK" "$TEST_ROOT_RAW/$CONST_SUB_WS" "$TEST_ROOT_RAW/$CONST_SUB_MARKS"

# Redirect all temporary file generation and tool caches to the isolated test root
export TEMP="$TEST_ROOT_RAW"
export TMP="$TEST_ROOT_RAW"
export HOME="$TEST_ROOT_RAW/fake_home"
mkdir -p "$HOME"
export TMPDIR="$TEST_ROOT_RAW"

# Ensure cleanup on exit or interruption
trap 'echo "Cleaning up test environment..."; rm -rf "$TEST_ROOT_RAW"; rmdir "$(dirname "$TEST_ROOT_RAW")" 2>/dev/null || true' EXIT INT TERM

# 2. Tool Registry Extraction & Mock Generation
# -----------------------------------------------------------------------------
# We dynamically pull the checklist from the source script to ensure
# the test suite is always synchronized with the current tool registries.
# -----------------------------------------------------------------------------
SCRIPT_DIR_RAW="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="$SCRIPT_DIR_RAW/code_audit.sh"

if [ ! -f "$SCRIPT_PATH" ]; then
  echo "Error: code_audit.sh not found at expected location: $SCRIPT_PATH" >&2
  exit 1
fi

# Dynamically extract all registered tools from the orchestrator source code.
# The regex captures everything inside the parentheses of any AUDIT_*_TOOLS array.
TOOLS="$(grep -E "AUDIT_.*_TOOLS=\(" "$SCRIPT_PATH" | sed 's/.*(\([^)]*\)).*/\1/' | tr -d '"' | tr ' ' '\n' | sort -u | grep -v '^$')"
TOOLS="$TOOLS uv go npm curl pwsh python3" # Add core installation/bootstrap tools and PowerShell to registry

generate_mocks() {
  echo "--> Generating Mock Binaries with Execution/Flag Tracking..."
  mkdir -p "$TEST_ROOT_RAW/$CONST_SUB_MOCK"
  for tool in $TOOLS; do
    # Functional Mock: Every mock records its own execution into $MARKS.
    # $tool.args captures the cumulative command line string for later verification.
    bin_path="$TEST_ROOT_RAW/$CONST_SUB_MOCK/$tool"
    case "$tool" in
      "nilness")
        printf '#!/bin/bash\necho "$*" >> "%s/nilness.args"\necho "0" > "%s/nilness"\nif [[ "$*" == *"-V=full"* ]]; then echo "nilness version devel buildID=ce7dad79295bbba0c591668e9fe38c31efc94c4cfbf3d8c5e8f6034703567209"; fi\n' "$MARKS" "$MARKS" > "$bin_path"
        ;;
      "python3")
        cat << EOF > "$bin_path"
#!/bin/bash
# Mock binary for python3
[ "\$1" = "--version" ] && echo "Python 3.14.5"
if [ -n "\$MARKS" ]; then
    echo "0" > "\$MARKS/python3"
    echo "\$*" >> "\$MARKS/python3.args"
fi
# Handle -m <tool> logic to allow existing tests to pass
if [ "\$1" = "-m" ]; then
    tool="\$2"
    shift 2
    # Normalization: pip_audit -> pip-audit
    [ "\$tool" = "pip_audit" ] && tool="pip-audit"
    if command -v "\$tool" > /dev/null 2>&1; then
        "\$tool" "\$@"
    fi
fi
exit 0
EOF
        ;;
      *)
        cat << EOF > "$bin_path"
#!/bin/bash
# Mock binary for $tool
[ "\$1" = "--version" ] && echo "Mock $tool version 1.0.0"
if [ -n "\$MARKS" ]; then
    echo "0" > "\$MARKS/$tool"
    echo "\$*" >> "\$MARKS/$tool.args"
    echo "PATH=\$PATH" >> "\$MARKS/$tool.env"
    [ "$tool" = "npm" ] && echo "NPM_CONFIG_PREFIX=\${NPM_CONFIG_PREFIX:-}" >> "\$MARKS/$tool.env"
fi
# Handle curl -o <file> downloads and legacy stdout shims
if [ "$tool" = "curl" ]; then
    out_file=""
    prev=""
    for a in "\$@"; do
        if [ "\$prev" = "-o" ]; then
            out_file="\$a"
            break
        fi
        prev="\$a"
    done
    if [ -n "\$out_file" ]; then
        printf '#!/bin/sh\necho "Mock shim executed"\n' > "\$out_file"
    else
        echo "echo 'Mock shim executed'"
    fi
fi
exit 0
EOF
        ;;
    esac
    chmod +x "$bin_path"
  done
}

generate_mocks

# 3. Project Seeding
echo "--> Seeding Workspace..."
touch "$TEST_ROOT_RAW/$CONST_SUB_WS/main.py" "$TEST_ROOT_RAW/$CONST_SUB_WS/requirements.txt" "$TEST_ROOT_RAW/$CONST_SUB_WS/main.go" "$TEST_ROOT_RAW/$CONST_SUB_WS/go.mod" "$TEST_ROOT_RAW/$CONST_SUB_WS/package.json" "$TEST_ROOT_RAW/$CONST_SUB_WS/index.js" "$TEST_ROOT_RAW/$CONST_SUB_WS/script.ps1" "$TEST_ROOT_RAW/$CONST_SUB_WS/module.psm1" "$TEST_ROOT_RAW/$CONST_SUB_WS/settings.psd1"

# 4. PATH Injection
# We prepend MOCK_BIN (POSIX style) to the PATH so the orchestrator calls our mocks
# instead of searching for system-installed binaries.
export OLD_PATH="$PATH"
export PATH="$TEST_ROOT_RAW/$CONST_SUB_MOCK:$PATH"

# 5. Test Suite Execution
FAILED_TESTS=0

# Helper to assert that a command fails (returns non-zero)
# shellcheck disable=SC2329
test_fails() {
  ! "$@"
}

run_test() {
  local label="$1"
  shift
  echo "---------------------------------------------------------"
  echo "TEST: $label"
  local out_file
  # Explicitly use the test sandbox root for all temporary test logs
  out_file="$(mktemp -p "$TEST_ROOT_RAW")"
  if "$@" > "$out_file" 2>&1; then
    cat "$out_file"
    echo "RESULT: PASS"
    rm -f "$out_file"
    return 0
  else
    echo "RESULT: FAIL"
    echo "--- OUTPUT SNIPPET (START) ---"
    head -n 20 "$out_file"
    echo "--- OUTPUT SNIPPET (END) ---"
    tail -n 20 "$out_file"
    echo "----------------------"
    rm -f "$out_file"
    FAILED_TESTS=$((FAILED_TESTS + 1))
    return 1
  fi
}

# Coverage Verification Helper
# Dynamically extracts tool lists from code_audit.sh to ensure tests are self-healing.
# shellcheck disable=SC2329
extract_registry() {
  local name="$1"
  grep "AUDIT_${name}_TOOLS=(" "$SCRIPT_PATH" | cut -d'(' -f2 | cut -d')' -f1 | tr -d '"'
}

# Specialized check for inverted/mandatory flags.
# shellcheck disable=SC2329
verify_flag_present() {
  local tool="$1"
  local expected_flag="$2"
  local args=""
  [ -f "$MARKS/$tool.args" ] && args="$(cat "$MARKS/$tool.args")"
  if [[ "$args" == *"$expected_flag"* ]]; then
    printf "  [✓] %-15s : Correctly received '%s'\n" "$tool" "$expected_flag"
    return 0
  else
    printf "  [✗] %-15s : MISSING expected flag '%s'. Got: '%s'\n" "$tool" "$expected_flag" "$args"
    return 1
  fi
}

# shellcheck disable=SC2329
verify_language_coverage() {
  local lang="$1"
  local reg_name="$2"
  local tools
  tools="$(extract_registry "$reg_name")"
  local all_success=0
  local status

  echo "---------------------------------------------------------"
  echo "  CHECKLIST: $lang"
  echo "---------------------------------------------------------"
  for tool in $tools; do
    if [ "$tool" == "node" ]; then continue; fi # Node is detection-only
    if [ -f "$MARKS/$tool" ]; then
      status="$(cat "$MARKS/$tool")"
      if [ "$status" -eq 0 ]; then
        printf "  [✓] %-15s : EXECUTED, PASS\n" "$tool"
      else
        printf "  [✗] %-15s : EXECUTED, FAIL\n" "$tool"
        all_success=1
      fi
    else
      printf "  [✗] %-15s : NOT CALLED\n" "$tool"
      all_success=1
    fi
  done
  echo "---------------------------------------------------------"
  return "$all_success"
}

# Helper to verify specific isolation logic
# shellcheck disable=SC2329
verify_isolation() {
  local lang_label="$1"
  shift
  (bash "$SCRIPT_PATH" "$@" || true) | grep "$lang_label" > /dev/null
}

# Test 1: Diagnostic Readiness
run_test "Tool Detection Report: Binary Check" bash "$SCRIPT_PATH" --detect
run_test "Tool Detection Report: PowerShell Assets Check" bash -c "bash $SCRIPT_PATH --detect | grep -A 3 '\[PowerShell Quality Tools\]' | grep 'pslint.ps1' | grep 'FOUND'"

# Test 2: Full Integration & Coverage Matrix
# We allow non-zero exit codes here because the orchestrator correctly reports mock findings as failures.
# The actual logic verification happens in the 'verify_language_coverage' steps below.
run_test "Full Polyglot Coverage Execution" bash -c "bash $SCRIPT_PATH --path $WORKSPACE --auto --extended --extra-scan || true"

# Verify Language Packages (Dynamic Extraction)
run_test "Python Toolset Coverage" verify_language_coverage Python PYTHON
run_test "Golang Toolset Coverage" verify_language_coverage Golang GOLANG
run_test "Node.js Toolset Coverage" verify_language_coverage Node.js NODEJS
run_test "Bash Toolset Coverage" verify_language_coverage Bash BASH
run_test "PowerShell Toolset Coverage" verify_language_coverage PowerShell POWERSHELL
run_test "General Security Coverage" verify_language_coverage Security GENERAL

# Test Logic: pip-audit Manifest Targeting
run_test "pip-audit: Correctly targets requirements.txt" verify_flag_present pip-audit "-r requirements.txt"

run_test "pip-audit: Informative warning on missing manifest" bash -c "rm -f $WORKSPACE/requirements.txt $WORKSPACE/pyproject.toml; bash $SCRIPT_PATH --path $WORKSPACE --python --run-supplychain 2>&1 | grep 'WARNING'"
# Reseed workspace after destructive test to restore baseline for downstream verification
touch "$WORKSPACE/requirements.txt" "$WORKSPACE/pyproject.toml"

# Test Logic: Bandit Security Scan
run_test "Bandit: Correctly receives security flags" verify_flag_present bandit "-q -r -l -iii"

# Test Logic: ast-grep Rule-Based Scanning
# We verify that ast-grep leverages the rules/ directory instead of inline patterns.
echo " --> Verifying ast-grep Rule-Based Scan Trigger..."
rm -f "$MARKS"/ast-grep*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --python --run-logic > /dev/null 2>&1 || true
run_test "ast-grep: Correctly triggers python-audit.yml" verify_flag_present ast-grep "scan --config"
run_test "ast-grep: Targeted config verified" verify_flag_present ast-grep "python-audit.yml"

# Test 3: Flag Integrity & Fix Mode Logic
# We verify that 'Fix' flags are ONLY propagated when --fix is set.
# shellcheck disable=SC2329
verify_fix_flags() {
  local mode="$1"
  local tool="$2"
  local expected_flag="$3"
  local args=""
  [ -f "$MARKS/$tool.args" ] && args="$(cat "$MARKS/$tool.args")"

  # We use grep-style matching because tools might be called multiple times (e.g. ruff)
  if [[ "$mode" == "FIX_ON" ]]; then
    if [[ "$args" == *"$expected_flag"* ]]; then
      printf "  [✓] %-15s : Correctly received '%s'\n" "$tool" "$expected_flag"
      return 0
    else
      printf "  [✗] %-15s : MISSING expected flag '%s'. Got: '%s'\n" "$tool" "$expected_flag" "$args"
      return 1
    fi
  else
    if [[ "$args" == *"$expected_flag"* ]]; then
      printf "  [✗] %-15s : INCORRECTLY received '%s' in check-only mode!\n" "$tool" "$expected_flag"
      return 1
    else
      printf "  [✓] %-15s : Correctly omitted '%s'\n" "$tool" "$expected_flag"
      return 0
    fi
  fi
}

# Specialized check for inverted/mandatory flags.
# shellcheck disable=SC2329

echo "--> Verifying Default Mode (Check-Only)..."
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --auto > /dev/null 2>&1
run_test "Fix Safeguard: ruff check (No --fix)" verify_fix_flags FIX_OFF ruff --fix
run_test "Fix Safeguard: biome check (No --write)" verify_fix_flags FIX_OFF biome --write
run_test "Fix Safeguard: gofumpt (Check-Only -> -l)" verify_flag_present gofumpt -l
run_test "Fix Safeguard: oxfmt (Check-Only -> --check)" verify_flag_present oxfmt --check

echo "--> Verifying Fix Mode (Active Corrections)..."
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --auto --fix > /dev/null 2>&1
run_test "Fix Propagation: ruff check --fix" verify_fix_flags FIX_ON ruff --fix
run_test "Fix Propagation: biome check --write" verify_fix_flags FIX_ON biome --write
run_test "Fix Propagation: oxlint --fix" verify_fix_flags FIX_ON oxlint --fix
run_test "Fix Propagation: gofumpt -l -w" verify_fix_flags FIX_ON gofumpt -w
run_test "Fix Propagation: golangci-lint --fix" verify_fix_flags FIX_ON golangci-lint --fix
run_test "Fix Propagation: semgrep --autofix" verify_fix_flags FIX_ON semgrep --autofix
run_test "Fix Propagation: pip-audit --fix" verify_fix_flags FIX_ON pip-audit --fix
run_test "Fix Propagation: pslint -Fix" verify_fix_flags FIX_ON pwsh -Fix
run_test "Fix Propagation: oxfmt (Fix -> omit --check)" verify_fix_flags FIX_OFF oxfmt --check

# Test 4: Isolation Logic
run_test "Python Isolation" verify_isolation "[Python]" --path "$WORKSPACE" --python
run_test "Python Binary Isolation" bash -c "rm -f $MARKS/*; bash $SCRIPT_PATH --path $WORKSPACE --python --pybin $MOCK_BIN/python3 > /dev/null 2>&1; grep -q '\-m ruff' $MARKS/python3.args"
run_test "Python Binary Reporting" bash -c "bash $SCRIPT_PATH --detect --pybin $MOCK_BIN/python3 | grep -q 'Python Binary: $MOCK_BIN/python3'"
run_test "Golang Isolation" verify_isolation "[Golang]" --path "$WORKSPACE" --golang
run_test "PowerShell Isolation" verify_isolation "[PowerShell]" --path "$WORKSPACE" --powershell

# Test 5: Go Core Security Promotion
echo " --> Verifying Go Core Security Promotion (Non-Extended)..."
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --golang > /dev/null 2>&1
run_test "Go Core Security: gosec executed" test -f "$MARKS/gosec"
run_test "Go Core Security: govulncheck executed" test -f "$MARKS/govulncheck"
run_test "Go Core Security: nilaway skipped (Extended-only)" test ! -f "$MARKS/nilaway"

# Test 6: PowerShell Extended Logic
echo " --> Verifying PowerShell Extended Logic (Strict Mode)..."
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --powershell --extended > /dev/null 2>&1
run_test "PowerShell Extended: pslint -Strict executed" verify_flag_present pwsh "-Strict"

# Test 5: Selective Phase Execution & Applicability
echo "--> Verifying Selective Phase: Quality Logic..."
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --run-quality > /dev/null 2>&1
run_test "Selective Quality: Ruff Called" test -f "$MARKS/ruff"
run_test "Selective Quality: TruffleHog Skipped" test ! -f "$MARKS/trufflehog"

echo "--> Verifying Selective Phase: Logic/Safety..."
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --run-logic > /dev/null 2>&1
run_test "Selective Logic: Semgrep Called" test -f "$MARKS/semgrep"
run_test "Selective Logic: Ruff Skipped" test ! -f "$MARKS/ruff"

echo "--> Verifying Selective Phase: Secrets Logic..."
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --run-detectsecrets > /dev/null 2>&1
run_test "Selective Secrets: TruffleHog Called" test -f "$MARKS/trufflehog"
run_test "Selective Secrets: Ruff Skipped" test ! -f "$MARKS/ruff"

echo "--> Verifying Selective Phase: Supply Chain..."
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --run-supplychain > /dev/null 2>&1
run_test "Selective SupplyChain: Grype Called" test -f "$MARKS/grype"
run_test "Selective SupplyChain: Ruff Skipped" test ! -f "$MARKS/ruff"

echo "--> Verifying Applicability Warning: Cleanup on Golang..."
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --run-cleanup --golang > "$TEST_ROOT_RAW/app_warn" 2>&1
run_test "Applicability INFO: Cleanup correctly skipped for Go" grep "INFO: Phase 3 (Cleanup) is currently only applicable for Python projects." "$TEST_ROOT_RAW/app_warn"

echo " --> Verifying PowerShell Project Audit (Heuristic)..."
# Create a fresh workspace with ONLY PowerShell files
PS_WORKSPACE_RAW="$TEST_ROOT_RAW/ps_project"
mkdir -p "$PS_WORKSPACE_RAW"
touch "$PS_WORKSPACE_RAW/main.ps1" "$PS_WORKSPACE_RAW/Helper.psm1"
PS_WORKSPACE=$(format_path "$PS_WORKSPACE_RAW")
rm -f "$MARKS"/*
# Run with --auto and check if pslint was called but Python/Go were not
(bash "$SCRIPT_PATH" --path "$PS_WORKSPACE" --auto --detect > /dev/null 2>&1)
run_test "PS Project: pslint.ps1 identified via auto-detect" grep "pslint.ps1" "$MARKS/pwsh.args"
run_test "PS Project: Python tools skipped" test ! -f "$MARKS/ruff"
run_test "PS Project: Golang tools skipped" test ! -f "$MARKS/gosec"

# Test 6: Installation Logic & Scope Validation
echo " --> Verifying Scope Validation for Installation..."
# Flag --install without scope should fail
run_test "Install Rejection: Missing Scope" test_fails bash "$SCRIPT_PATH" --path "$WORKSPACE" --install

# We use a restricted path to ensure the orchestrator doesn't find real system tools.
RESTRICTED_PATH="$TEST_ROOT_RAW/$CONST_SUB_MOCK:/usr/bin:/bin:/usr/sbin:/sbin:/c/Windows/system32"

echo " --> Verifying Installation Trigger: Python (UV)..."
rm -f "$MOCK_BIN/vulture" # Simulate missing tool to trigger install
rm -f "$MARKS"/*
PATH="$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$WORKSPACE" --python --install-only > "$TEST_ROOT_RAW/install_debug" 2>&1
run_test "Installation: uv tool called" grep 'tool install' "$MARKS/uv.args"
run_test "Installation: pip fallback avoided (mock uv exists)" test_fails grep 'pip install' "$MARKS/python3.args"

echo " --> Verifying Installation Trigger: Node (NPM Prefix)..."
rm -f "$MOCK_BIN/biome" # Simulate missing tool
rm -f "$MARKS"/*
PATH="$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$WORKSPACE" --nodejs --install-only > /dev/null 2>&1
run_test "Installation: npm prefix configured via NPM_CONFIG_PREFIX" grep "NPM_CONFIG_PREFIX=$HOME/.npm-global" "$MARKS/npm.env"
run_test "Installation: npm global install called" grep 'install -g' "$MARKS/npm.args"

echo " --> Verifying Installation Trigger: Golang..."
rm -f "$MOCK_BIN/govulncheck" # Simulate missing tool
rm -f "$MARKS"/*
PATH="$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$WORKSPACE" --golang --install-only > /dev/null 2>&1
run_test "Installation: go install called" grep 'install' "$MARKS/go.args"

echo "--> Verifying Environment Isolation (PATH Sanitization)..."
# Inject a "dirty" path containing conflicting POSIX markers
DIRTY_PATH="/usr/bin:/bin:C:/cygwin64/bin:D:/msys64/usr/bin:E:/Git/bin"
# Run --detect and capture the PATH as seen by a tool (we can use our mock marks)
rm -f "$MARKS"/*
# Test Case 1: Hardcoded Patterns
PATH="$DIRTY_PATH:$RESTRICTED_PATH" bash "$SCRIPT_PATH" --detect > /dev/null 2>&1 || true
if [ "$IS_CYGWIN" = true ]; then
  run_test "Isolation: MSYS/Git-Bash paths purged" bash -c "! grep -Ei 'msys64|Git/bin' \$MARKS/bandit.env"
else
  run_test "Isolation: Cygwin paths purged" bash -c "! grep -Ei 'cygwin64' \$MARKS/bandit.env"
fi

# Test Case 2: Dynamic *_HOME patterns
if [ "$IS_MSYS" = true ]; then
  OTHER_HOME_VAR="CYGWIN_HOME"
  OTHER_PATTERN="Custom/Cygwin"
else
  OTHER_HOME_VAR="MSYS_HOME"
  OTHER_PATTERN="Custom/MSYS"
fi
CUSTOM_DIRTY_PATH="/usr/bin:D:/$OTHER_PATTERN/bin"
rm -f "$MARKS"/*
# We set the 'other' home variable to trigger dynamic purging
env "$OTHER_HOME_VAR=D:/$OTHER_PATTERN" PATH="$CUSTOM_DIRTY_PATH:$RESTRICTED_PATH" bash "$SCRIPT_PATH" --detect > /dev/null 2>&1 || true
# Test Case 3: Backslash Normalization & Warnings
BACKSLASH_PATH="/usr/bin:C:\\cygwin64\\bin:E:\\Git\\bin"
rm -f "$MARKS"/*
# Set MSYS_HOME with backslashes and regex metacharacters to verify literal matching
MSYS_HOME="C:\\Program Files (x86)\\MSYS" PATH="$BACKSLASH_PATH:C:/Program Files (x86)/MSYS/bin:$RESTRICTED_PATH" bash "$SCRIPT_PATH" --detect > "$TEST_ROOT_RAW/backslash.log" 2>&1 || true
# Verify no grep warnings were produced
run_test "Isolation: No stray backslash or grep regex warnings" test_fails grep -Eqi 'stray \\|Trailing backslash|Unmatched|Invalid' "$TEST_ROOT_RAW/backslash.log"
if [ "$IS_CYGWIN" = true ]; then
  run_test "Isolation: Regex metacharacter MSYS_HOME path purged" bash -c "! grep -Fqi 'Program Files (x86)' \$MARKS/bandit.env"
fi
# Verify paths were purged
if [ "$IS_CYGWIN" = true ]; then
  run_test "Isolation: Backslash paths purged" bash -c "! grep -Ei 'cygwin64|Git/bin' \$MARKS/bandit.env"
else
  run_test "Isolation: Backslash paths purged" bash -c "! grep -Ei 'cygwin64' \$MARKS/bandit.env"
fi

echo " --> Verifying Installation Trigger: General (Script)..."
rm -f "$MOCK_BIN/grype" "$MOCK_BIN/syft" "$MOCK_BIN/trufflehog" "$MOCK_BIN/trivy" # Simulate missing tools
rm -f "$MARKS"/*
PATH="$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$WORKSPACE" --general --install-only > /dev/null 2>&1
run_test "Installation: curl script called for grype/syft/trufflehog/trivy" grep "raw.githubusercontent.com" "$MARKS/curl.args"

# 7. Failure Propagation & Remediation Regression Tests
# -----------------------------------------------------------------------------
generate_mocks
echo "--> Verifying Audit Failure Propagation..."
FAIL_MOCK_BIN="$TEST_ROOT_RAW/fail_bin"
mkdir -p "$FAIL_MOCK_BIN"
printf '#!/bin/bash\nexit 1\n' > "$FAIL_MOCK_BIN/ruff"
chmod +x "$FAIL_MOCK_BIN/ruff"
run_test "Failure Propagation: failing ruff exits non-zero" test_fails env PATH="$FAIL_MOCK_BIN:$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$WORKSPACE" --python --run-quality

echo "--> Verifying Security & Check-Only Exit Gates..."
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --general --run-logic --run-detectsecrets --run-supplychain > /dev/null 2>&1 || true
run_test "TruffleHog: Receives --fail flag" verify_flag_present trufflehog "--fail"
run_test "Grype: Receives --fail-on high" verify_flag_present grype "--fail-on high"
run_test "Semgrep: Receives --metrics=off" verify_flag_present semgrep "--metrics=off"
run_test "Semgrep: Receives explicit p/default config" verify_flag_present semgrep "--config p/default"

printf '#!/bin/bash\necho "unformatted.go"\nexit 0\n' > "$FAIL_MOCK_BIN/gofumpt"
chmod +x "$FAIL_MOCK_BIN/gofumpt"
run_test "Gofumpt: Check-only fails when files listed on stdout" test_fails env PATH="$FAIL_MOCK_BIN:$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$WORKSPACE" --golang --run-quality

echo "--> Verifying CLI & Isolation Edge Cases..."
run_test "CLI: Missing --path value rejected cleanly" test_fails bash "$SCRIPT_PATH" --path
run_test "CLI: Missing --log value rejected cleanly" test_fails bash "$SCRIPT_PATH" --log
run_test "CLI: Missing --pybin value rejected cleanly" test_fails bash "$SCRIPT_PATH" --pybin

rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --general --run-logic > /dev/null 2>&1 || true
run_test "Isolation: --general --run-logic invokes ast-grep" test -f "$MARKS/ast-grep"

PRUNE_WS_RAW="$TEST_ROOT_RAW/prune_ws"
mkdir -p "$PRUNE_WS_RAW/node_modules/pkg" "$PRUNE_WS_RAW/.venv/lib"
touch "$PRUNE_WS_RAW/index.js" "$PRUNE_WS_RAW/node_modules/pkg/helper.py" "$PRUNE_WS_RAW/.venv/lib/site.py"
PRUNE_WS=$(format_path "$PRUNE_WS_RAW")
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$PRUNE_WS" --auto --run-quality > /dev/null 2>&1 || true
run_test "Auto-Detect: Ignores .py inside node_modules and .venv" test ! -f "$MARKS/ruff"

rm -f "$MOCK_BIN/vulture"
run_test "Strict Tools: --strict-tools fails when tool missing" test_fails env PATH="$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$WORKSPACE" --python --run-cleanup --strict-tools

echo "--> Verifying Startup, Logging, Lockfiles & Selective Install..."
run_test "Startup: --help succeeds without TEMP or go in PATH" env -u TEMP PATH="/usr/bin:/bin" bash "$SCRIPT_PATH" --help

NO_PY_BIN="$TEST_ROOT_RAW/no_py_bin"
mkdir -p "$NO_PY_BIN"
cp "$MOCK_BIN"/* "$NO_PY_BIN/"
rm -f "$NO_PY_BIN/python3"
run_test "Diagnosis: --detect succeeds when python3 is missing" bash -c "PATH='$NO_PY_BIN:/usr/bin:/bin' bash '$SCRIPT_PATH' --detect --python | grep -q 'NOT FOUND'"

(
  cd "$TEST_ROOT_RAW"
  bash "$SCRIPT_PATH" --path "$WORKSPACE" --python --run-cleanup --log "rel_audit.log" > /dev/null 2>&1 || true
)
run_test "Logging: Relative --log captures resolved TARGET" grep -F "# TARGET     : $WORKSPACE" "$TEST_ROOT_RAW/rel_audit.log"
run_test "Logging: Log file flushes final summary" grep -F "# STATUS     :" "$TEST_ROOT_RAW/rel_audit.log"

rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$PRUNE_WS" --auto --python --run-quality > /dev/null 2>&1 || true
run_test "Auto-Detect Override: --auto --python runs ruff without .py files" test -f "$MARKS/ruff"

REQ_WS_RAW="$TEST_ROOT_RAW/req_ws"
mkdir -p "$REQ_WS_RAW/requirements"
touch "$REQ_WS_RAW/requirements/prod.txt" "$REQ_WS_RAW/yarn.lock"
REQ_WS=$(format_path "$REQ_WS_RAW")
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$REQ_WS" --python --nodejs --run-supplychain > /dev/null 2>&1 || true
run_test "pip-audit: Discovers requirements/prod.txt" verify_flag_present pip-audit "-r requirements/prod.txt"
run_test "Node.js SupplyChain: yarn.lock does not trigger npm audit" test ! -f "$MARKS/npm.args"

generate_mocks
rm -f "$MOCK_BIN/trufflehog" "$MOCK_BIN/trivy" "$MOCK_BIN/ruff"
rm -f "$MARKS"/*
PATH="$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$WORKSPACE" --run-detectsecrets --install-only > /dev/null 2>&1
run_test "Selective Install: --run-detectsecrets installs trufflehog" grep "trufflesecurity/trufflehog" "$MARKS/curl.args"
run_test "Selective Install: --run-detectsecrets skips trivy" test_fails grep "aquasecurity/trivy" "$MARKS/curl.args"
run_test "Selective Install: --run-detectsecrets skips python tools" test ! -f "$MARKS/uv.args"

echo "--> Verifying Update Resilience: Local vs Global & Missing..."
generate_mocks
rm -f "$MOCK_BIN/vulture"
rm -f "$MARKS"/*
PATH="$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$WORKSPACE" --python --update-only > /dev/null 2>&1
run_test "Update: --update-only does not install missing tools" test ! -f "$MARKS/uv.args"
generate_mocks

# Setup global bin simulation
GLOBAL_MOCK_BIN="$TEST_ROOT_RAW/global_bin"
mkdir -p "$GLOBAL_MOCK_BIN"
cp "$MOCK_BIN/ruff" "$GLOBAL_MOCK_BIN/"

# Setup local node simulation
LOCAL_NODE_BIN="$HOME/.npm-global/bin"
mkdir -p "$LOCAL_NODE_BIN"
cp "$MOCK_BIN/biome" "$LOCAL_NODE_BIN/"

# We use a PATH that includes our global mock bin first, then our local mocks.
# In the real script, it appends local bins, so we need to be careful.
# Actually, the script checks if $(command -v tool) starts with local prefix.
# If we put ruff in GLOBAL_MOCK_BIN and put GLOBAL_MOCK_BIN in PATH, command -v ruff returns global path.

echo " --> Verifying Update Trigger: Local (Biome)..."
rm -f "$MARKS"/*
PATH="$LOCAL_NODE_BIN:$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$WORKSPACE" --nodejs --update-only > /dev/null 2>&1
run_test "Update: Local tool (biome) triggered npm" grep 'install -g @biomejs/biome@latest' "$MARKS/npm.args"

echo " --> Verifying Update Skip: Global (Ruff)..."
rm -f "$MARKS"/*
# We put ruff in global bin and ensure it's found there.
PATH="$GLOBAL_MOCK_BIN:$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$WORKSPACE" --python --update-only > /dev/null 2>&1
run_test "Update: Global tool (ruff) skipped uv" test ! -f "$MARKS/uv.args"

echo " --> Verifying Node.js Config-Aware & Polyglot Behavior..."
generate_mocks

# Case A: ESLint project with bare Biome exclusion stub skips unconfigured Biome/Oxfmt
ESLINT_WS_RAW="$TEST_ROOT_RAW/eslint_ws"
mkdir -p "$ESLINT_WS_RAW"
printf '{"devDependencies":{"eslint":"^10.0.0"}}\n' > "$ESLINT_WS_RAW/package.json"
printf 'export default [];\n' > "$ESLINT_WS_RAW/eslint.config.mjs"
printf '{"files":{"includes":["**","!*.tpl.js"]}}\n' > "$ESLINT_WS_RAW/biome.json"
ESLINT_WS=$(format_path "$ESLINT_WS_RAW")
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$ESLINT_WS" --nodejs --run-quality > /dev/null 2>&1 || true
run_test "Node.js Config: ESLint repo runs oxlint" test -f "$MARKS/oxlint.args"
run_test "Node.js Config: ESLint repo skips unconfigured oxfmt" test ! -f "$MARKS/oxfmt.args"
run_test "Node.js Config: ESLint repo skips stub biome.json" test ! -f "$MARKS/biome.args"

# Case B: Active Biome config runs biome check
BIOME_WS_RAW="$TEST_ROOT_RAW/biome_ws"
mkdir -p "$BIOME_WS_RAW"
printf '{"dependencies":{"@biomejs/biome":"2.6.0"}}\n' > "$BIOME_WS_RAW/package.json"
printf '{"formatter":{"enabled":true}}\n' > "$BIOME_WS_RAW/biome.json"
BIOME_WS=$(format_path "$BIOME_WS_RAW")
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$BIOME_WS" --nodejs --run-quality > /dev/null 2>&1 || true
run_test "Node.js Config: Active Biome repo runs biome check" test -f "$MARKS/biome.args"
run_test "Node.js Config: Active Biome repo skips unconfigured oxfmt" test ! -f "$MARKS/oxfmt.args"

# Case C: Polyglot subdir package (frontend/tsconfig.json + frontend/pnpm-lock.yaml)
POLY_WS_RAW="$TEST_ROOT_RAW/poly_ws"
mkdir -p "$POLY_WS_RAW/frontend" "$POLY_WS_RAW/.next"
printf '{}\n' > "$POLY_WS_RAW/frontend/package.json"
printf '{}\n' > "$POLY_WS_RAW/frontend/tsconfig.json"
touch "$POLY_WS_RAW/frontend/pnpm-lock.yaml" "$POLY_WS_RAW/.next/ignored.js"
POLY_WS=$(format_path "$POLY_WS_RAW")
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$POLY_WS" --nodejs > /dev/null 2>&1 || true
run_test "Node.js Polyglot: Discovers sub-project tsconfig for tsc" grep -q "tsconfig.json --noEmit" "$MARKS/tsc.args"
run_test "Node.js Polyglot: Discovers sub-project pnpm-lock.yaml" grep -q "audit --audit-level=high" "$MARKS/pnpm.args"

# Case D: Yarn Berry v4 uses 'yarn npm audit --severity high'
YARN_BERRIES_BIN="$TEST_ROOT_RAW/yarn4_bin"
mkdir -p "$YARN_BERRIES_BIN"
cp "$MOCK_BIN"/* "$YARN_BERRIES_BIN/"
cat << EOF > "$YARN_BERRIES_BIN/yarn"
#!/bin/bash
[ "\$1" = "--version" ] && echo "4.5.1" && exit 0
echo "\$*" >> "$MARKS/yarn.args"
exit 0
EOF
chmod +x "$YARN_BERRIES_BIN/yarn"
YARN4_WS_RAW="$TEST_ROOT_RAW/yarn4_ws"
mkdir -p "$YARN4_WS_RAW"
touch "$YARN4_WS_RAW/yarn.lock"
YARN4_WS=$(format_path "$YARN4_WS_RAW")
rm -f "$MARKS"/*
PATH="$YARN_BERRIES_BIN:$RESTRICTED_PATH" bash "$SCRIPT_PATH" --path "$YARN4_WS" --nodejs --run-supplychain > /dev/null 2>&1 || true
run_test "Node.js Yarn v4: Uses 'yarn npm audit --severity high'" grep -q "npm audit --severity high" "$MARKS/yarn.args"

# Case E: Windows npm-global prefix root is present in PATH
rm -f "$MARKS"/*
bash "$SCRIPT_PATH" --path "$WORKSPACE" --nodejs --run-quality > /dev/null 2>&1 || true
run_test "Node.js PATH: Includes .npm-global root alongside /bin" grep -qE "\.npm-global(:|$)" "$MARKS/oxlint.env"

# 8. Final Summary
# -----------------------------------------------------------------------------
echo ""
echo "---------------------------------------------------------"
if [ "$FAILED_TESTS" -eq 0 ]; then
  echo "SUCCESS: All unit tests passed with 100% tool coverage."
  echo "Cleaning up test environment..."
  exit 0
else
  echo "FAILURE: $FAILED_TESTS tests failed."
  exit 1
fi
