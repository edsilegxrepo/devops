#!/bin/bash
# -----------------------------------------------------------------------------
# Code Audit Pipeline (code_audit.sh)
# v1.1.7xg  2026/12/07  XDG
#
# -----------------------------------------------------------------------------
# OBJECTIVE:
#   To provide a multi-tiered, polyglot static analysis and security audit
#   framework that enforces syntactic correctness, security hardening, and
#   supply chain integrity for Python, Go, Node.js, Bash, and PowerShell projects.
#
# CORE COMPONENTS:
#   1. Flag Parser: Resolves execution scope and environment isolation.
#   2. Detection Engine: Verifies binary availability and heuristic project context.
#   3. Phased Orchestrator: Executes 5 specialized audit layers (Style -> Security).
#
# DATA FLOW:
#   Input: CLI Arguments -> Target Path Resolution -> Autodetection (Optional).
#   Execution: Phase 1 (Core Quality) -> Phase 2 (Safety/Complexity) ->
#              Phase 3 (Cleanup) -> Phase 4 (Secrets) -> Phase 5 (Supply Chain).
#   Output: Unified console report and optional log file output.
# -----------------------------------------------------------------------------

# ===== MODULES: INITIALIZATION =====

# --- MODULE: ENVIRONMENT SETUP ---
# PURPOSE: Initializes the global shell environment, hardening flags, and
#          default configuration state for the audit orchestrator.
# USAGE:   Called at the start of main() to establish the baseline configuration.
# -----------------------------------------------------------------------------
# Establish the script's absolute root directory for relative asset resolution.
# We use Mixed Path format (E:/...) for universal Bash and Native Tool compatibility.
CONF_SCRIPT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if command -v cygpath > /dev/null 2>&1; then
  CONF_SCRIPT_ROOT=$(cygpath -m "$CONF_SCRIPT_ROOT")
fi
# SIDE EFFECTS: Sets shell options (set -Eeuo pipefail) and initializes globals.
# shellcheck disable=SC2034
setup_environment() {
  set -Eeuo pipefail

  # Platform Detection Logic: Distinguishes between Cygwin, MSYS2/Git-Bash, and Linux.
  local os_type
  os_type=$(uname -s)
  [[ "$os_type" == *"CYGWIN"* ]] && IS_CYGWIN=true || IS_CYGWIN=false
  [[ "$os_type" == *"MSYS"* || "$os_type" == *"MINGW"* ]] && IS_MSYS=true || IS_MSYS=false

  # Operational Heuristic: If we are in MSYS, we often need to disable automatic path conversion
  # when calling Windows binaries to prevent "double-mangling".
  MSYS_PREFIX_CMD=()
  if [ "$IS_MSYS" = true ]; then
    MSYS_PREFIX_CMD=("MSYS_NO_PATHCONV=1")
  fi

  # Global Audit Status: Accumulates failures across all tools.
  # 0 = All tools passed; 1 = One or more tools failed.
  GLOBAL_EXIT_STATUS=0
  SKIPPED_TOOLS_COUNT=0
  FAILED_TOOLS_COUNT=0
  STRICT_TOOLS=false
  DIAG_TMP_DIR=""
  ACTIVE_TMP_FILE=""
  LOG_FDS_SAVED=false
  AUDIT_START_TIME=$(date +%s) # Performance marker for duration analytics.

  # Configuration Persistence: Baseline state for audit operations.
  TARGET_PATH="."         # Baseline directory for all audit operations.
  PROCESS_PYTHON=true     # Flag to enable/disable Python toolset.
  PROCESS_GENERAL=true    # Flag for language-agnostic security tools.
  PROCESS_GOLANG=true     # Flag to enable/disable Go toolset.
  PROCESS_NODEJS=true     # Flag to enable/disable Node.js toolset.
  PROCESS_BASH=true       # Flag to enable/disable Bash toolset.
  PROCESS_POWERSHELL=true # Flag to enable/disable PowerShell toolset.
  NODE_HAS_OXFMT_CFG=false
  NODE_HAS_BIOME_CFG=false
  NODE_HAS_ESLINT_CFG=false
  NODE_HAS_OXLINT_CFG=false
  PROCESS_AUTO=false        # When true, script uses heuristic file detection.
  PROCESS_DETECT=false      # Diagnostic mode to verify installed binaries.
  PROCESS_EXTENDED=false    # Enables high-depth quality tools (Standalone + Extra Lints).
  PROCESS_EXTRA_SCAN=false  # Enables heavy supply chain/SBOM tasks (Syft/Trivy).
  PROCESS_FIX=false         # If true, enables deterministic formatting/linter fixes.
  PROCESS_SEMGREP_FIX=false # Opt-in flag enabling Semgrep --autofix (disabled under --fix to avoid unsafe AST rewrites).
  LOG_PATH=""               # Optional file path to capture the audit report.
  HAS_ISOLATION=false       # Track if the user explicitly requested a specific scope.

  # Isolation tracking: Internal state for manual ecosystem overrides.
  SPEC_PYTHON=false     # Tracks explicit --python request for scope isolation.
  SPEC_GOLANG=false     # Tracks explicit --golang request for scope isolation.
  SPEC_NODEJS=false     # Tracks explicit --nodejs request for scope isolation.
  SPEC_BASH=false       # Tracks explicit --bash request for scope isolation.
  SPEC_POWERSHELL=false # Tracks explicit --powershell request for scope isolation.
  SPEC_GENERAL=false    # Tracks explicit --general request for scope isolation.

  # Phase Selective Execution Toggles:
  # -------------------------------------------------------------------------
  # By default, all phases are enabled. If any --run-* flag is provided,
  # SELECTIVE_PHASES becomes true and only explicitly enabled phases run.
  RUN_PHASE_1=true         # Toggle for Phase 1 (Quality)
  RUN_PHASE_2=true         # Toggle for Phase 2 (Logic)
  RUN_PHASE_3=true         # Toggle for Phase 3 (Cleanup)
  RUN_PHASE_4=true         # Toggle for Phase 4 (Secrets)
  RUN_PHASE_5=true         # Toggle for Phase 5 (Supply Chain)
  SELECTIVE_PHASES=false   # Internal tracker for selective mode activation.
  PROCESS_INSPECTION=false # Toggle for NilAway and deep inspection tools.

  # Installation & Update Engine State:
  PROCESS_INSTALL=false      # If true, install undetected tools and execute audit.
  PROCESS_INSTALL_ONLY=false # If true, install undetected tools and exit.
  PROCESS_UPDATE=false       # If true, update detected LOCAL tools and execute audit.
  PROCESS_UPDATE_ONLY=false  # If true, update detected LOCAL tools and exit.

  # Tool Ecosystem Registries: Centralized checklists for audit tools.
  AUDIT_PYTHON_TOOLS=("bandit" "pip-audit" "pyright" "radon" "ruff" "vulture")
  AUDIT_GOLANG_TOOLS=("go" "gofumpt" "golangci-lint" "gosec" "govulncheck" "nilaway" "nilness")
  AUDIT_NODEJS_TOOLS=("oxlint" "oxfmt" "biome" "tsc" "pnpm" "yarn" "npm" "node")
  AUDIT_BASH_TOOLS=("shellcheck" "shfmt")
  AUDIT_POWERSHELL_TOOLS=("pwsh")
  AUDIT_GENERAL_TOOLS=("ast-grep" "grype" "semgrep" "syft" "trivy" "trufflehog")

  # --- CONFIGURATION CONSTANTS (CENTRALIZED) ---
  # These variables eliminate hardcoding within the audit execution phases.

  # 1. COMMON CONFIGURATION
  CONF_SEARCH_DEPTH=5     # Max depth for heuristic language detection.
  CONF_GENERAL_TARGET="." # Target pattern for workspace-wide tools.
  CURL_OPTS=(-sSfL)       # Silent, fail-on-error, follow-redirects logic.
  CONF_BIN_DIR="${CONF_SCRIPT_ROOT}/bin"

  # 2. COMMON SECURITY & SAFETY TOOLS
  CONF_SEMGREP_CONFIG="p/default"                                                                                        # Rule set selection for Semgrep (explicit pack required with --metrics=off).
  CONF_SEMGREP_FLAGS=(--quiet --metrics=off)                                                                             # Suppress summary box and telemetry.
  CONF_TRUFFLEHOG_FLAGS=(--json --no-update --fail --only-verified)                                                      # Native JSON mode with non-zero exit on verified findings.
  CONF_TRIVY_FLAGS=(--severity "HIGH,CRITICAL" --exit-code 1 --scanners "vuln,misconfig,secret" --skip-version-check -q) # Flags for defense-in-depth SCA.
  CONF_GRYPE_FLAGS=(-q --fail-on high)                                                                                   # Quiet mode; fail on HIGH/CRITICAL vulns.
  CONF_PIPAUDIT_FLAGS=(-q)                                                                                               # Suppress non-critical cache warnings etc.
  CONF_BANDIT_FLAGS=(-q -r -l -iii -x "**/.git/**,**/.venv/**,**/venv/**,**/node_modules/**,**/dist/**,**/build/**")     # Security linting flags for Python.
  CONF_VERSION="1.1.7xg"                                                                                                 # Application lifecycle version.

  # 3. SECURITY & RULE CONFIGURATION (ast-grep)
  # Rules are stored in the 'rules/' subdirectory relative to the script location.
  # We use 'scan' mode for rule-based detection and 'run' for ad-hoc patterns.
  CONF_RULES_DIR="${CONF_SCRIPT_ROOT}/rules"

  # 4. LANGUAGE-SPECIFIC: PYTHON
  CONF_PYTHON_BIN="python3" # Default Python binary
  PYBIN_EXPLICIT=false      # Flag for strict -m isolation
  CONF_PYTHON_TARGET="."    # Target pattern for Python tools.
  CONF_RUFF_CACHE="${TEMP:-${TMPDIR:-/tmp}}/cache/python/ruff"
  CONF_VULTURE_CONFIDENCE=90 # Confidence threshold for dead code detection.
  CONF_RADON_FLAGS=(-a -nc)  # Flags for complexity analysis.

  # 5. LANGUAGE-SPECIFIC: GOLANG
  CONF_GOLANG_TARGET="."                              # Root directory path for Go config/ast-grep checks.
  CONF_GOLANG_TARGET_CDN="."                          # Target pattern for Go tools - current directory root only.
  CONF_GOLANG_TARGET_CDR="./..."                      # Target pattern for Go tools - current directory and subdirectories recursively.
  GO_OPTS=(-ldflags="-s -w" -trimpath -buildmode=pie) # Hardened build flags for Go installations.
  CONF_GOFUMPT_FLAGS=(-l)                             # Go formatter gofumpt - List files to reformat.
  CONF_GOLANGCI_FLAGS=(--no-config)                   # Go Aggregate Linter golangci-lint - Forced clean state for the meta-linter.
  CONF_GOSEC_FLAGS=(-terse)                           # Go security scanner gosec - Suppress per-file progress logs, keep results and summary.

  # 6. LANGUAGE-SPECIFIC: NODE.JS
  CONF_NODEJS_TARGET="."                       # Target pattern for Node.js tools.
  CONF_BIOME_FLAGS=()                          # Default flags for Biome check command.
  CONF_OXLINT_FLAGS=()                         # Default flags for Oxlint linter.
  CONF_OXFMT_FLAGS=()                          # Default flags for oxfmt formatter.
  CONF_NPM_AUDIT_FLAGS=(--audit-level=high -q) # Flags for registry-direct advisory checks.

  # 7. LANGUAGE-SPECIFIC: BASH
  CONF_BASH_TARGET="."                       # Target pattern for Bash tools.
  CONF_SHELLCHECK_FLAGS=(-x --severity=info) # Linter flags for common bug detection.
  CONF_SHFMT_FLAGS=(-i 2 -ci -sr)            # Formatter flags (check-only).

  # 8. LANGUAGE-SPECIFIC: POWERSHELL
  CONF_POWERSHELL_TARGET="." # Target pattern for PowerShell tools.
  CONF_PSLINT_FLAGS=()       # Default flags for the pslint.ps1 wrapper.

  # 9. LOCAL INSTALLATION CONSTANTS (NON-SUDO)
  CONF_USER_BIN="${HOME}/.local/bin"
  CONF_NPM_PREFIX="${HOME}/.npm-global"

  # Path Management: Isolate from conflicting POSIX environments and prioritize local toolsets.
  local unwanted_patterns=()
  if [ "$IS_CYGWIN" = true ]; then
    unwanted_patterns=("msys64" "git/bin" "git/usr/bin" "mingw64")
    if [ -n "${MSYS_HOME:-}" ]; then
      unwanted_patterns+=("$MSYS_HOME")
    fi
    sanitize_session_path "${unwanted_patterns[@]}"
  elif [ "$IS_MSYS" = true ]; then
    unwanted_patterns=("cygwin64" "cygwin/bin")
    if [ -n "${CYGWIN_HOME:-}" ]; then
      unwanted_patterns+=("$CYGWIN_HOME")
    fi
    sanitize_session_path "${unwanted_patterns[@]}"
  fi

  # Prepend local managed bin folder and append user-local tool folders (Windows npm puts global shims in prefix root).
  export PATH="${CONF_BIN_DIR}:${PATH}:${CONF_USER_BIN}:${CONF_NPM_PREFIX}/bin:${CONF_NPM_PREFIX}"

  # Go specific: Append GOPATH/bin if Go is available and GOPATH is non-empty.
  local gopath_bin
  gopath_bin=$(get_gopath_bin)
  [ -n "$gopath_bin" ] && export PATH="${PATH}:${gopath_bin}"

  # Environment Hardening:
  # 1. Force UTF-8 for Python tools (Prevents Semgrep encoding crashes on Windows).
  # 2. Disable Syft update checks for deterministic pipeline behavior.
  export PYTHONUTF8=1
  export SYFT_CHECK_FOR_APP_UPDATE=false
}

# --- MODULE: ENVIRONMENT SANITIZATION ---
# PURPOSE: Purges conflicting POSIX environment paths from the session PATH.
# USAGE:   Called during setup_environment to ensure isolation (Cygwin vs MSYS).
sanitize_session_path() {
  local patterns=("$@")
  [ "${#patterns[@]}" -eq 0 ] && return 0

  # Normalize patterns to forward-slash lowercase literals (immune to regex metacharacters).
  local norm_patterns=""
  local p
  for p in "${patterns[@]}"; do
    p="${p//\\//}"
    p="${p%/}"
    p=$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]')
    [ -n "$p" ] && norm_patterns="${norm_patterns}${norm_patterns:+$'\n'}${p}"
  done
  [ -z "$norm_patterns" ] && return 0

  # 1. Protect Windows drive letters (C:) by replacing colon with a temporary token.
  local protected
  protected=$(printf '%s' "$PATH" | sed -E 's/(^|:)([a-zA-Z]):/\1\2__DRIVE__/g')

  # 2. Filter path entries using literal case-insensitive substring matching (no regex).
  local filtered
  filtered=$(awk -v pats="$norm_patterns" '
    BEGIN {
      n = split(pats, p_arr, "\n")
    }
    {
      m = split($0, entries, ":")
      out = ""
      for (i = 1; i <= m; i++) {
        e = entries[i]
        if (e == "") continue
        norm = tolower(e)
        gsub(/\\/, "/", norm)
        gsub(/__drive__/, ":", norm)
        matched = 0
        for (j = 1; j <= n; j++) {
          if (p_arr[j] != "" && index(norm, p_arr[j]) > 0) {
            matched = 1
            break
          }
        }
        if (!matched) {
          out = (out == "" ? e : out ":" e)
        }
      }
      printf "%s", out
    }
  ' <<< "$protected")

  # 3. Restore drive letters and update the session PATH.
  export PATH="${filtered//__DRIVE__/:}"
}

# --- MODULE: AUDIT EXECUTION WRAPPER ---
# PURPOSE: Executional wrapper that captures tool status without script exit.
# USAGE:   run_audit_tool <Label> <Command> [Args...]
# INPUTS:  $1: Label, $2: Command, $3+: Args.
_exec_audit_tool() {
  local fail_on_output="$1"
  local label="$2"
  shift 2
  local cmd_args=()

  # Filter empty arguments to prevent tool failures on optional flags.
  local arg
  for arg in "$@"; do
    [ -n "$arg" ] && cmd_args+=("$arg")
  done
  [ "${#cmd_args[@]}" -eq 0 ] && return 0

  local cmd_bin
  if ! cmd_bin=$(resolve_bin "${cmd_args[0]}"); then
    echo "[SKIP] --> $label ('${cmd_args[0]}' not found in PATH)"
    SKIPPED_TOOLS_COUNT=$((SKIPPED_TOOLS_COUNT + 1))
    if [ "$STRICT_TOOLS" = true ]; then
      echo "FAIL  : $label skipped under --strict-tools."
      GLOBAL_EXIT_STATUS=1
      FAILED_TOOLS_COUNT=$((FAILED_TOOLS_COUNT + 1))
    fi
    echo ""
    return 0
  fi
  cmd_args[0]="$cmd_bin"

  local resolved_bin=""
  resolved_bin=$(command -v "$cmd_bin" 2> /dev/null || true)
  local -a run_env_prefix=("${MSYS_PREFIX_CMD[@]}")
  if [ "$IS_MSYS" = true ] && [ -n "$resolved_bin" ]; then
    local shebang=""
    if [ -f "$resolved_bin" ]; then
      IFS= read -r shebang < "$resolved_bin" 2> /dev/null || true
    fi
    # POSIX shell shims (#! scripts like pnpm, npm, node_modules/.bin/*) translate internal
    # POSIX paths (/d/...) for Windows node.exe; disabling pathconv breaks module resolution.
    if [[ "$shebang" == "#!"* ]] || [ "${cmd_bin##*/}" = "bash" ] || [ "${cmd_bin##*/}" = "sh" ]; then
      run_env_prefix=(-u MSYS_NO_PATHCONV)
    fi
  fi

  echo "[TOOL] --> $label"
  # Logic: We use env with MSYS_NO_PATHCONV=1 in MSYS environments for native Windows
  # binaries so Mixed-Style paths are passed unchanged without double-mangling.
  if [ "$fail_on_output" = true ]; then
    local out
    local rc=0
    out=$(env "${run_env_prefix[@]}" "${cmd_args[@]}" 2>&1) || rc=$?
    [ -n "$out" ] && printf '%s\n' "$out"
    if [ "$rc" -ne 0 ] || [ -n "$out" ]; then
      echo "FAIL  : $label encountered issues."
      GLOBAL_EXIT_STATUS=1
      FAILED_TOOLS_COUNT=$((FAILED_TOOLS_COUNT + 1))
    fi
  else
    if ! env "${run_env_prefix[@]}" "${cmd_args[@]}" 2>&1; then
      echo "FAIL  : $label encountered issues."
      GLOBAL_EXIT_STATUS=1
      FAILED_TOOLS_COUNT=$((FAILED_TOOLS_COUNT + 1))
    fi
  fi
  echo ""
}

run_audit_tool() {
  _exec_audit_tool false "$@"
}

# Helper: Runs a check-only tool that reports issues on stdout without a non-zero exit code.
run_audit_tool_nonzero_output() {
  _exec_audit_tool true "$@"
}

# --- MODULE: PATH & BINARY RESOLUTION HELPERS ---
# PURPOSE: Centralizes cross-platform path normalization and .exe binary lookup.
format_path() {
  local path="$1"
  if command -v cygpath > /dev/null 2>&1; then
    cygpath -m "$path"
  else
    echo "$path"
  fi
}

to_posix_path() {
  local path="$1"
  if command -v cygpath > /dev/null 2>&1; then
    cygpath -u "$path" 2> /dev/null || printf '%s' "$path"
  else
    printf '%s' "$path"
  fi
}

resolve_bin() {
  local bin="$1"
  if command -v "$bin" > /dev/null 2>&1; then
    printf '%s' "$bin"
    return 0
  elif command -v "${bin}.exe" > /dev/null 2>&1; then
    printf '%s' "${bin}.exe"
    return 0
  fi
  return 1
}

get_gopath_bin() {
  local go_bin
  go_bin=$(resolve_bin "go" 2> /dev/null) || return 0
  local gopath
  gopath=$("$go_bin" env GOPATH 2> /dev/null || true)
  if [ -n "$gopath" ]; then
    printf '%s/bin' "$(to_posix_path "$gopath")"
  fi
}

# --- MODULE: TOOL AVAILABILITY CHECK ---
# PURPOSE: Diagnostic utility to verify and report tool binary availability.
# USAGE:   check_tool <BinaryName>
# INPUTS:  $1: The command name to check via 'resolve_bin'.
# SIDE EFFECTS: Outputs a formatted status line to stdout.
check_tool() {
  local bin="$1"
  local actual_bin

  if actual_bin=$(resolve_bin "$bin"); then
    local path
    path=$(command -v "$actual_bin")
    local ver=""

    # Heuristic version extraction across common version flags.
    local vflag
    for vflag in "--version" "version" "-v"; do
      ver=$("$actual_bin" "$vflag" < /dev/null 2>&1 | head -n 5 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?([-+][a-zA-Z0-9.]+)?' | head -n 1 | tr -d '\r' || true)
      [ -n "$ver" ] && break
    done

    # Fallback for Go-style build IDs (common in NilAway and custom Go binaries)
    [ -z "$ver" ] && ver=$("$actual_bin" -V=full < /dev/null 2>&1 | grep -oE 'buildID=[a-f0-9]+' | cut -d= -f2 | head -n 1 | tr -d '\r' || true)

    # Format version string, truncating overly long build IDs gracefully.
    if [ -n "$ver" ]; then
      if [ ${#ver} -gt 12 ]; then
        ver="v${ver:0:7}.."
      else
        ver="v$ver"
      fi
    else
      ver="              "
    fi

    local display_path
    display_path=$(format_path "$path" 2> /dev/null || printf '%s' "$path")
    printf "  %-30s : [FOUND]   %-14s %s\n" "$bin" "$ver" "$display_path"
  else
    printf "  %-30s : [MISSING]\n" "$bin"
  fi
}

# --- MODULE: LOCAL ASSET CHECK ---
# PURPOSE: Diagnostic utility to verify the presence of non-binary project assets.
# USAGE:   check_asset <FilePath>
# INPUTS:  $1: The absolute path to the file.
check_asset() {
  local file="$1"
  local base
  base=$(basename "$file")
  local ver="              "

  if [ -f "$file" ]; then
    # Logic: Extract internal versions for helper orchestrators (pslint.ps1, shlint.sh).
    if [[ "$base" == "pslint.ps1" ]]; then
      local pwsh_bin
      if pwsh_bin=$(resolve_bin "pwsh" 2> /dev/null); then
        # We explicitly strip \r to prevent terminal cursor-reset issues on Windows.
        ver=$("$pwsh_bin" -ExecutionPolicy Bypass -File "$file" -Version < /dev/null 2> /dev/null | head -n 1 | tr -d '\r' || echo "")
        [ -n "$ver" ] && ver="v$ver"
      fi
    elif [[ "$base" == "shlint.sh" ]]; then
      ver=$(grep -E '^# v[0-9]' "$file" 2> /dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?([a-z0-9.]+)?' | head -n 1 | tr -d '\r' || echo "")
      [ -n "$ver" ] && ver="v$ver"
    fi
    local display_file
    display_file=$(format_path "$file" 2> /dev/null || printf '%s' "$file")
    printf "  %-30s : [FOUND]   %-14s %s\n" "$base" "$ver" "$display_file"
  else
    printf "  %-30s : [MISSING]\n" "$base"
  fi
}

# --- MODULE: INTERFACE USAGE GUIDE ---
# PURPOSE: Displays the command-line interface usage guide and available flags.
# USAGE:   show_usage
# INPUTS:  None (reads from HEREDOC).
# SIDE EFFECTS: Outputs manual to stdout.
show_usage() {
  cat << EOF

Usage: $0 [--path <dir>] [--auto] [--detect] [--extended] [--inspection] [--extra-scan] [--fix] [--semgrep-fix] [--strict-tools] [--log <path>] [--python] [--pybin <path|env>] [--golang] [--nodejs] [--bash] [--powershell] [--general] [--run-quality] [--run-logic] [--run-cleanup] [--run-detectsecrets] [--run-supplychain] [--install] [--install-only] [--update] [--update-only] [--help]

Code Audit Pipeline v${CONF_VERSION}

Options:
  --path <dir>:        Run the audit in the specified directory.
  --auto:              Autodetect toolsets based on files (plus general checks).
  --detect:            Check and report which audit tools are installed.
  --extended:          Run deep code quality tools (strict formatting, nilness, extra Go linters).
  --inspection:        Run deep pointer/panic inspection tools (e.g., NilAway for Go).
  --extra-scan:        Run heavy security/supply chain scans (Syft SBOM, Trivy config scans).
  --fix:               Enable safe deterministic auto-fixes/formatting (DEFAULT is zero-impact check only).
  --semgrep-fix:       Opt-in to Semgrep --autofix security rewrites (excluded from --fix due to rule template edge cases).
  --strict-tools:      Fail the audit if any applicable audit tool is missing from PATH.
  --log <path>:        Redirect and append all output to the specified log file.
  --python:            Force include/isolate Python tools.
  --pybin <path|env>:  Specify Python binary (e.g., /usr/bin/python3.14). Use 'env' for \$PYTHON.
  --golang:            Force include/isolate Go tools.
  --nodejs:            Force include/isolate Node.js tools.
  --bash:              Force include/isolate Bash tools.
  --powershell:        Force include/isolate PowerShell tools.
  --general:           Force include/isolate general tools.
  --run-quality:       Execute Phase 1 only (Quality/Style).
  --run-logic:         Execute Phase 2 only (Logic/Safety).
  --run-cleanup:       Execute Phase 3 only (Cleanup/Hygiene).
  --run-detectsecrets: Execute Phase 4 only (Secrets).
  --run-supplychain:   Execute Phase 5 only (Supply Chain/SBOM).
  --install:           Install missing tools for specified scope and run audit.
  --install-only:      Install missing tools only (Pre-stage) and exit.
  --update:            Update existing local tools for specified scope and run audit.
  --update-only:       Update existing local tools only and exit.
  --help:              Show this help message.

EOF
}

# ===== MODULES: LOGIC BLOCKS =====

# --- MODULE: CLI ARGUMENT PARSER ---
# PURPOSE: Iterative parser to resolve user intent into internal state flags.
# USAGE:   parse_arguments "$@"
# INPUTS:  $@: The global argument list from the script invocation.
# SIDE EFFECTS: Modifies global PROCESS_* and SPEC_* configuration flags.
parse_arguments() {
  # If no arguments are passed, show usage and exit
  if [ "$#" -eq 0 ]; then
    show_usage
    exit 0
  fi

  # Helper: Transitions the orchestrator into 'Selective Mode' on first hit.
  activate_selective_mode() {
    if [ "$SELECTIVE_PHASES" = false ]; then
      RUN_PHASE_1=false
      RUN_PHASE_2=false
      RUN_PHASE_3=false
      RUN_PHASE_4=false
      RUN_PHASE_5=false
      SELECTIVE_PHASES=true
    fi
  }

  # Helper: Validates that an option expecting a value actually received one.
  require_arg_value() {
    local flag="$1"
    local remaining="$2"
    local val="${3:-}"
    if [ "$remaining" -lt 2 ] || [ -z "$val" ]; then
      echo "Error: Option '$flag' requires a non-empty value." >&2
      exit 1
    fi
  }

  # Flag Parsing: Decouples user intent from internal execution logic.
  while [[ "$#" -gt 0 ]]; do
    case $1 in
      --path)
        require_arg_value "$1" "$#" "${2:-}"
        TARGET_PATH="$2"
        shift
        ;;
      --auto)
        PROCESS_AUTO=true
        HAS_ISOLATION=true
        ;;
      --detect) PROCESS_DETECT=true ;;
      --extended) PROCESS_EXTENDED=true ;;
      --inspection) PROCESS_INSPECTION=true ;;
      --extra-scan) PROCESS_EXTRA_SCAN=true ;;
      --fix) PROCESS_FIX=true ;;
      --semgrep-fix) PROCESS_SEMGREP_FIX=true ;;
      --strict-tools) STRICT_TOOLS=true ;;
      --log)
        require_arg_value "$1" "$#" "${2:-}"
        LOG_PATH="$2"
        # Resolve relative log path against initial working directory before resolve_context runs cd.
        if [[ "$LOG_PATH" != /* && ! "$LOG_PATH" =~ ^[a-zA-Z]:[/\\] ]]; then
          LOG_PATH="$(pwd)/${LOG_PATH}"
        fi
        shift
        ;;
      --python)
        HAS_ISOLATION=true
        SPEC_PYTHON=true
        ;;
      --pybin)
        require_arg_value "$1" "$#" "${2:-}"
        PYBIN_EXPLICIT=true
        local py_val="$2"
        if [ "$py_val" = "env" ]; then
          if [ -n "${PYTHON:-}" ] && command -v "$PYTHON" > /dev/null 2>&1; then
            CONF_PYTHON_BIN="$PYTHON"
          else
            echo "Error: --pybin env specified but \$PYTHON is not set or not executable." >&2
            exit 1
          fi
        else
          if command -v "$py_val" > /dev/null 2>&1; then
            CONF_PYTHON_BIN="$py_val"
          else
            echo "Error: Specified Python binary '$py_val' not found or not executable." >&2
            exit 1
          fi
        fi
        shift
        ;;
      --golang)
        HAS_ISOLATION=true
        SPEC_GOLANG=true
        ;;
      --nodejs)
        HAS_ISOLATION=true
        SPEC_NODEJS=true
        ;;
      --bash)
        HAS_ISOLATION=true
        SPEC_BASH=true
        ;;
      --powershell)
        HAS_ISOLATION=true
        SPEC_POWERSHELL=true
        ;;
      --general)
        HAS_ISOLATION=true
        SPEC_GENERAL=true
        ;;
      --run-quality)
        activate_selective_mode
        RUN_PHASE_1=true
        ;;
      --run-logic)
        activate_selective_mode
        RUN_PHASE_2=true
        ;;
      --run-cleanup)
        activate_selective_mode
        RUN_PHASE_3=true
        ;;
      --run-detectsecrets)
        activate_selective_mode
        RUN_PHASE_4=true
        ;;
      --run-supplychain)
        activate_selective_mode
        RUN_PHASE_5=true
        ;;
      --install)
        PROCESS_INSTALL=true
        ;;
      --install-only)
        PROCESS_INSTALL_ONLY=true
        ;;
      --update)
        PROCESS_UPDATE=true
        ;;
      --update-only)
        PROCESS_UPDATE_ONLY=true
        ;;
      --help | -h)
        show_usage
        exit 0
        ;;
      *)
        echo "Unknown argument: $1" >&2
        exit 1
        ;;
    esac
    shift
  done
}

# --- MODULE: PARALLEL TOOL ORCHESTRATOR ---
# PURPOSE: Internal helper to queue tool checks for the global parallel report.
# USAGE:   queue_checks <CategoryIdx> <ToolArray[@]>
queue_checks() {
  local cat_idx="$1"
  shift
  local tools=("$@")
  local tool_idx=0
  local pad_cat
  pad_cat=$(printf "%02d" "$cat_idx")
  for tool in "${tools[@]}"; do
    tool_idx=$((tool_idx + 1))
    local pad_tool
    pad_tool=$(printf "%03d" "$tool_idx")
    # Launch check in background and capture to ordered buffer file + record PID.
    check_tool "$tool" > "$DIAG_TMP_DIR/${pad_cat}_${pad_tool}_${tool}" &
    DIAG_CAT_PIDS["$cat_idx"]="${DIAG_CAT_PIDS[$cat_idx]:-} $!"
  done
}

# --- MODULE: DIAGNOSTIC READINESS REPORT ---
# PURPOSE: Performs a global parallelized readiness check of the execution environment.
# USAGE:   Triggered by the --detect flag.
run_diagnosis() {
  if [ "$PROCESS_DETECT" = false ]; then return; fi

  local py_bin_resolved
  py_bin_resolved=$(command -v "$CONF_PYTHON_BIN" 2> /dev/null || echo "NOT FOUND ($CONF_PYTHON_BIN)")

  echo "---------------------------------------------------------"
  echo " TOOL DETECTION & READINESS REPORT"
  echo " Python Binary: ${py_bin_resolved}"
  echo "---------------------------------------------------------"

  # Establish a shared temporary buffer for all parallel tasks.
  DIAG_TMP_DIR=$(mktemp -d 2> /dev/null || (mkdir -p "${TMPDIR:-/tmp}/audit_diag_$$" && echo "${TMPDIR:-/tmp}/audit_diag_$$") )
  local -a DIAG_CAT_PIDS=("" "" "" "" "" "" "")
  local -a cat_enabled=(false false false false false false false)

  if [ "$HAS_ISOLATION" = false ]; then
    cat_enabled=(false true true true true true true)
  else
    cat_enabled[1]="$PROCESS_PYTHON"
    cat_enabled[2]="$PROCESS_GOLANG"
    cat_enabled[3]="$PROCESS_NODEJS"
    cat_enabled[4]="$PROCESS_BASH"
    cat_enabled[5]="$PROCESS_POWERSHELL"
    cat_enabled[6]="$PROCESS_GENERAL"
  fi

  print_diag_file() {
    local label="$1"
    local file="$2"
    if [ -s "$file" ]; then
      cat "$file"
    else
      printf "  %-30s : [ERROR]   Check failed to produce output\n" "$label"
    fi
  }

  local cat_num
  for cat_num in 1 2 3 4 5 6; do
    [ "${cat_enabled[$cat_num]}" = true ] || continue
    local pad_cat
    pad_cat=$(printf "%02d" "$cat_num")
    case $cat_num in
      1) queue_checks 1 "${AUDIT_PYTHON_TOOLS[@]}" ;;
      2) queue_checks 2 "${AUDIT_GOLANG_TOOLS[@]}" ;;
      3) queue_checks 3 "${AUDIT_NODEJS_TOOLS[@]}" ;;
      4)
        queue_checks 4 "${AUDIT_BASH_TOOLS[@]}"
        local sh_next
        sh_next=$(printf "%03d" $((${#AUDIT_BASH_TOOLS[@]} + 1)))
        check_asset "$CONF_SCRIPT_ROOT/shlint.sh" > "$DIAG_TMP_DIR/${pad_cat}_${sh_next}_shlint" &
        DIAG_CAT_PIDS[4]="${DIAG_CAT_PIDS[4]:-} $!"
        ;;
      5)
        queue_checks 5 "${AUDIT_POWERSHELL_TOOLS[@]}"
        local ps_next
        ps_next=$(printf "%03d" $((${#AUDIT_POWERSHELL_TOOLS[@]} + 1)))
        check_asset "$CONF_SCRIPT_ROOT/pslint.ps1" > "$DIAG_TMP_DIR/${pad_cat}_${ps_next}_pslint" &
        DIAG_CAT_PIDS[5]="${DIAG_CAT_PIDS[5]:-} $!"
        ;;
      6) queue_checks 6 "${AUDIT_GENERAL_TOOLS[@]}" ;;
    esac
  done

  # Synchronize and Stream: Wait for each category's PIDs directly (no polling).
  local category_names=("" "Python Quality & Security Tools" "Golang Quality & Security Tools" "Node.js Quality & Security Tools" "Bash Quality & Security Tools" "PowerShell Quality Tools" "General Purpose Audit Tools")

  for cat_num in 1 2 3 4 5 6; do
    [ "${cat_enabled[$cat_num]}" = true ] || continue
    local pad_cat
    pad_cat=$(printf "%02d" "$cat_num")
    echo "[${category_names[$cat_num]}]"

    local pid
    for pid in ${DIAG_CAT_PIDS[$cat_num]}; do
      wait "$pid" 2> /dev/null || true
    done

    local target_tools=()
    case $cat_num in
      1) target_tools=("${AUDIT_PYTHON_TOOLS[@]}") ;;
      2) target_tools=("${AUDIT_GOLANG_TOOLS[@]}") ;;
      3) target_tools=("${AUDIT_NODEJS_TOOLS[@]}") ;;
      4) target_tools=("${AUDIT_BASH_TOOLS[@]}") ;;
      5) target_tools=("${AUDIT_POWERSHELL_TOOLS[@]}") ;;
      6) target_tools=("${AUDIT_GENERAL_TOOLS[@]}") ;;
    esac

    local t_idx=0
    local t
    for t in "${target_tools[@]}"; do
      t_idx=$((t_idx + 1))
      local pad_t
      pad_t=$(printf "%03d" "$t_idx")
      print_diag_file "$t" "$DIAG_TMP_DIR/${pad_cat}_${pad_t}_${t}"
    done

    if [ "$cat_num" -eq 4 ]; then
      local sh_next
      sh_next=$(printf "%03d" $((${#AUDIT_BASH_TOOLS[@]} + 1)))
      print_diag_file "shlint.sh" "$DIAG_TMP_DIR/${pad_cat}_${sh_next}_shlint"
    elif [ "$cat_num" -eq 5 ]; then
      local ps_next
      ps_next=$(printf "%03d" $((${#AUDIT_POWERSHELL_TOOLS[@]} + 1)))
      print_diag_file "pslint.ps1" "$DIAG_TMP_DIR/${pad_cat}_${ps_next}_pslint"
    fi
    echo ""
  done

  wait 2> /dev/null || true
  rm -rf "$DIAG_TMP_DIR"
  DIAG_TMP_DIR=""
  echo "---------------------------------------------------------"
  exit 0
}

# --- MODULE: CONTEXT AND AUTODETECTION RESOLVER ---
# PURPOSE: Resolves the target directory and executes heuristic autodetection.
# USAGE:   Called after arguments are parsed to establish project focus.
# INPUTS:  Uses global TARGET_PATH and PROCESS_AUTO flags.
# SIDE EFFECTS: May change the current working directory (cd).
resolve_context() {
  # Step 1: Directory context validation and normalization
  if [ ! -d "$TARGET_PATH" ]; then
    echo "Error: Directory $TARGET_PATH does not exist." >&2
    exit 1
  fi

  # Normalize to absolute path and apply Mixed-Style formatting (E:/...)
  local abs_path
  abs_path=$(cd "$TARGET_PATH" && pwd)
  TARGET_PATH=$(format_path "$abs_path")

  cd "$abs_path" || exit 1

  # Step 2: Toolset isolation/autodetection logic
  if [ "$PROCESS_AUTO" = true ]; then
    PROCESS_GENERAL=true
    PROCESS_PYTHON=false
    PROCESS_GOLANG=false
    PROCESS_NODEJS=false
    PROCESS_BASH=false
    PROCESS_POWERSHELL=false

    # Single-pass pruned find avoids traversing VCS, virtualenv, and dependency trees.
    local detected_file
    while IFS= read -r -d '' detected_file; do
      case "$detected_file" in
        *.py) PROCESS_PYTHON=true ;;
        *.go | */go.mod) PROCESS_GOLANG=true ;;
        */package.json | *.js | *.ts | *.jsx | *.tsx | *.mjs | *.mts | *.cjs | *.cts | *.vue | *.svelte | *.astro)
          PROCESS_NODEJS=true
          ;;
        *.sh | *.bash | *.inc) PROCESS_BASH=true ;;
        *.ps1 | *.psm1 | *.psd1) PROCESS_POWERSHELL=true ;;
      esac
      if [ "$PROCESS_PYTHON" = true ] && [ "$PROCESS_GOLANG" = true ] && [ "$PROCESS_NODEJS" = true ] &&
        [ "$PROCESS_BASH" = true ] && [ "$PROCESS_POWERSHELL" = true ]; then
        break
      fi
    done < <(find . -maxdepth "${CONF_SEARCH_DEPTH:-5}" \
      -type d \( -name ".git" -o -name "node_modules" -o -name ".venv" -o -name "venv" -o -name "__pycache__" -o -name "vendor" -o -name "dist" -o -name "build" -o -name ".tox" -o -name ".cache" -o -name ".next" -o -name ".nuxt" -o -name ".output" -o -name ".svelte-kit" -o -name "coverage" \) -prune \
      -o -type f \( -name "*.py" -o -name "*.go" -o -name "go.mod" -o -name "package.json" -o -name "*.js" -o -name "*.ts" -o -name "*.jsx" -o -name "*.tsx" -o -name "*.mjs" -o -name "*.mts" -o -name "*.cjs" -o -name "*.cts" -o -name "*.vue" -o -name "*.svelte" -o -name "*.astro" -o -name "*.sh" -o -name "*.bash" -o -name "*.inc" -o -name "*.ps1" -o -name "*.psm1" -o -name "*.psd1" \) -print0 2> /dev/null)

    # Honor explicit ecosystem overrides when combined with --auto.
    [ "$SPEC_PYTHON" = true ] && PROCESS_PYTHON=true
    [ "$SPEC_GOLANG" = true ] && PROCESS_GOLANG=true
    [ "$SPEC_NODEJS" = true ] && PROCESS_NODEJS=true
    [ "$SPEC_BASH" = true ] && PROCESS_BASH=true
    [ "$SPEC_POWERSHELL" = true ] && PROCESS_POWERSHELL=true
    [ "$SPEC_GENERAL" = true ] && PROCESS_GENERAL=true
  elif [ "$HAS_ISOLATION" = true ]; then
    # If the user explicitly isolated the run, only those targets are active.
    PROCESS_PYTHON=$SPEC_PYTHON
    PROCESS_GOLANG=$SPEC_GOLANG
    PROCESS_NODEJS=$SPEC_NODEJS
    PROCESS_BASH=$SPEC_BASH
    PROCESS_POWERSHELL=$SPEC_POWERSHELL
    PROCESS_GENERAL=$SPEC_GENERAL
  elif [ "$SELECTIVE_PHASES" = true ]; then
    # Narrow active ecosystems when --run-* is used without explicit isolation flags.
    if [ "$RUN_PHASE_2" = false ] && [ "$RUN_PHASE_4" = false ] && [ "$RUN_PHASE_5" = false ]; then
      PROCESS_GENERAL=false
    fi
    if [ "$RUN_PHASE_1" = false ] && [ "$RUN_PHASE_2" = false ] && [ "$RUN_PHASE_5" = false ]; then
      if [ "$RUN_PHASE_3" = true ] && [ "$RUN_PHASE_4" = false ]; then
        PROCESS_GOLANG=false
        PROCESS_NODEJS=false
        PROCESS_BASH=false
        PROCESS_POWERSHELL=false
      elif [ "$RUN_PHASE_4" = true ] && [ "$RUN_PHASE_3" = false ]; then
        PROCESS_PYTHON=false
        PROCESS_GOLANG=false
        PROCESS_NODEJS=false
        PROCESS_BASH=false
        PROCESS_POWERSHELL=false
      fi
    fi
  fi

  # Conditional environment setup after final scope resolution.
  PY_EXEC=()
  if [ "$PYBIN_EXPLICIT" = true ]; then
    PY_EXEC=("$CONF_PYTHON_BIN" "-m")
  fi
  if [ "$PROCESS_PYTHON" = true ]; then
    export RUFF_CACHE_DIR="$CONF_RUFF_CACHE"
  fi

  # Synchronize ecosystem-specific targets with the now-normalized TARGET_PATH.
  CONF_PYTHON_TARGET="$TARGET_PATH"
  CONF_GOLANG_TARGET="$TARGET_PATH"
  CONF_NODEJS_TARGET="$TARGET_PATH"
  CONF_BASH_TARGET="$TARGET_PATH"
  CONF_POWERSHELL_TARGET="$TARGET_PATH"
  CONF_GENERAL_TARGET="$TARGET_PATH"

  # Dynamically configure golangci-lint config loading.
  local has_go_config=false
  local cfg
  for cfg in ".golangci.yml" ".golangci.yaml" ".golangci.toml" ".golangci.json"; do
    if [ -f "${CONF_GOLANG_TARGET}/${cfg}" ]; then
      has_go_config=true
      break
    fi
  done

  if [ "$has_go_config" = true ]; then
    CONF_GOLANGCI_FLAGS=()
  else
    CONF_GOLANGCI_FLAGS=(--no-config)
  fi

  # Dynamically detect Node.js formatter/linter conventions to avoid running
  # conflicting defaults (e.g., Biome tabs/double-quotes or unconfigured Oxfmt)
  # against ESLint/Prettier repositories (checking root, or pruned sub-packages if polyglot).
  _scan_nodejs_cfg_dir() {
    local dir="$1"
    local f
    for f in ".oxfmtrc" ".oxfmtrc.json" ".oxfmtrc.jsonc" "oxfmt.config.js" "oxfmt.config.mjs" "oxfmt.config.ts" ".prettierrc" ".prettierrc.json" ".prettierrc.yml" ".prettierrc.yaml" ".prettierrc.js" ".prettierrc.cjs" ".prettierrc.mjs" "prettier.config.js" "prettier.config.cjs" "prettier.config.mjs"; do
      if [ -f "${dir}/${f}" ]; then
        NODE_HAS_OXFMT_CFG=true
        break
      fi
    done
    if [ "$NODE_HAS_OXFMT_CFG" = false ] && [ -f "${dir}/package.json" ]; then
      if grep -Eq '"(prettier|oxfmt)"[[:space:]]*:' "${dir}/package.json" 2> /dev/null; then
        NODE_HAS_OXFMT_CFG=true
      fi
    fi

    for f in "biome.json" "biome.jsonc"; do
      if [ -f "${dir}/${f}" ]; then
        if grep -Eq '"(formatter|linter|assist|organizeImports|extends|javascript|typescript|css|json)"[[:space:]]*:' "${dir}/${f}" 2> /dev/null; then
          NODE_HAS_BIOME_CFG=true
          break
        fi
      fi
    done
    if [ "$NODE_HAS_BIOME_CFG" = false ] && [ -f "${dir}/package.json" ]; then
      if grep -Eq '"@biomejs/biome"[[:space:]]*:' "${dir}/package.json" 2> /dev/null; then
        NODE_HAS_BIOME_CFG=true
      fi
    fi

    for f in "eslint.config.js" "eslint.config.mjs" "eslint.config.cjs" "eslint.config.ts" "eslint.config.mts" "eslint.config.cts" ".eslintrc" ".eslintrc.js" ".eslintrc.cjs" ".eslintrc.json" ".eslintrc.yml" ".eslintrc.yaml"; do
      if [ -f "${dir}/${f}" ]; then
        NODE_HAS_ESLINT_CFG=true
        break
      fi
    done
    if [ "$NODE_HAS_ESLINT_CFG" = false ] && [ -f "${dir}/package.json" ]; then
      if grep -Eq '"(eslint|eslintConfig)"[[:space:]]*:' "${dir}/package.json" 2> /dev/null; then
        NODE_HAS_ESLINT_CFG=true
      fi
    fi

    for f in ".oxlintrc.json" ".oxlintrc.jsonc" "oxlint.json"; do
      if [ -f "${dir}/${f}" ]; then
        NODE_HAS_OXLINT_CFG=true
        break
      fi
    done
  }

  _scan_nodejs_cfg_dir "$CONF_NODEJS_TARGET"
  if [ ! -f "${CONF_NODEJS_TARGET}/package.json" ] && [ "$NODE_HAS_OXFMT_CFG" = false ] && [ "$NODE_HAS_BIOME_CFG" = false ] && [ "$NODE_HAS_ESLINT_CFG" = false ] && [ "$NODE_HAS_OXLINT_CFG" = false ]; then
    local sub_pkg
    while IFS= read -r -d '' sub_pkg; do
      _scan_nodejs_cfg_dir "$(dirname "$sub_pkg")"
    done < <(find "$CONF_NODEJS_TARGET" -maxdepth 3 \
      -type d \( -name ".git" -o -name "node_modules" -o -name ".venv" -o -name "venv" -o -name "vendor" -o -name "dist" -o -name "build" -o -name ".next" -o -name ".nuxt" -o -name ".output" -o -name ".svelte-kit" -o -name "coverage" \) -prune \
      -o -type f -name "package.json" -print0 2> /dev/null)
  fi
}

announce_resolved_scope() {
  if [ "$PROCESS_DETECT" = false ]; then
    echo "--> Audit Scope: ${TARGET_PATH}"
    if [ "$PROCESS_AUTO" = true ]; then
      if [ "$PROCESS_PYTHON" = true ]; then echo "--> [Auto-Detect] Python environment active."; fi
      if [ "$PROCESS_GOLANG" = true ]; then echo "--> [Auto-Detect] Golang environment active."; fi
      if [ "$PROCESS_NODEJS" = true ]; then echo "--> [Auto-Detect] Node.js environment active."; fi
      if [ "$PROCESS_BASH" = true ]; then echo "--> [Auto-Detect] Bash environment active."; fi
      if [ "$PROCESS_POWERSHELL" = true ]; then echo "--> [Auto-Detect] PowerShell environment active."; fi
    fi
  fi
}

# --- MODULE: GLOBAL REPORTING INITIALIZATION ---
# PURPOSE: Establishes a global output redirection layer for audit reporting.
# USAGE:   Triggered by the presence of a LOG_PATH variable.
# INPUTS:  Uses global LOG_PATH.
# SIDE EFFECTS: Redirects subsequent stdout and stderr via 'exec'.
# Helper: Displays a high-visibility phase banner with timestamping.
log_phase_banner() {
  local phase_num="$1"
  local phase_name="$2"
  local timestamp
  timestamp=$(date +"%Y-%m-%d %H:%M:%S")
  echo ""
  echo "========================================================="
  echo " PHASE ${phase_num}: ${phase_name}"
  echo " STARTED: ${timestamp}"
  echo "========================================================="
}

init_reporting() {
  # Step 3: Global Logging Initialization
  # If a log path is specified, captures both stdout and stderr into a single
  # comprehensive report for developer remediation and audit evidence.
  if [ -n "$LOG_PATH" ]; then
    local log_dir
    log_dir=$(dirname "$LOG_PATH")
    if ! mkdir -p "$log_dir"; then
      echo "Error: Failed to create log directory '$log_dir'." >&2
      exit 1
    fi
    if ! touch "$LOG_PATH"; then
      echo "Error: Cannot write to log file '$LOG_PATH'." >&2
      exit 1
    fi
    # Save original stdout/stderr so cleanup/finalize can close the tee pipe cleanly.
    exec 3>&1 4>&2
    LOG_FDS_SAVED=true
    exec > >(tee -a "$LOG_PATH") 2>&1

    # Executive Header (Only written if logging is active)
    local start_date
    start_date=$(date +"%A, %b %d, %Y %H:%M:%S")
    echo "#########################################################"
    echo "#          CODE AUDIT PIPELINE EXECUTIVE REPORT         #"
    echo "#########################################################"
    echo "# VERSION    : ${CONF_VERSION}"
    echo "# START TIME : ${start_date}"
    echo "# TARGET     : ${TARGET_PATH}"
    echo "# USER       : ${USER:-unknown}"
    echo "# HOST       : $(hostname 2> /dev/null || echo 'unknown')"
    echo "#########################################################"
    echo ""
  fi
}

# ===== MODULES: AUDIT PHASES =====

# --- AUDIT PHASE 1: CORE QUALITY & TYPES ---
# PURPOSE: Executes Phase 1 audit layers (Linting, Formatting, Type Safety).
# USAGE:   Called by main() during the sequential audit flow.
# INPUTS:  Uses PROCESS_PYTHON and PROCESS_GOLANG flags.
# SIDE EFFECTS: Outputs phase results to stdout/log.
run_phase_1_quality() {
  if [ "$PROCESS_PYTHON" = false ] && [ "$PROCESS_GOLANG" = false ] && [ "$PROCESS_NODEJS" = false ] && [ "$PROCESS_BASH" = false ] && [ "$PROCESS_POWERSHELL" = false ]; then
    if [ "$SELECTIVE_PHASES" = true ]; then
      echo "INFO: Phase 1 (Quality/Style) is not applicable for the current ecosystem selection."
    fi
    return
  fi

  # PHASE 1: Baseline Quality (Lints, Formatters, Type Safety)
  # -------------------------------------------------------------------------
  log_phase_banner "1" "SYNTAX, STYLE AND TYPES"

  if [ "$PROCESS_PYTHON" = true ]; then
    echo "[Python]"
    # Ruff: Industry-standard fast linter and formatter.
    # Implements logic checks, stylistic enforcement, and auto-fix capabilities.
    if [ "$PROCESS_FIX" = true ]; then
      run_audit_tool "Ruff Linter (Fix)" "${PY_EXEC[@]}" ruff check --fix "$CONF_PYTHON_TARGET"
      run_audit_tool "Ruff Formatter (Fix)" "${PY_EXEC[@]}" ruff format "$CONF_PYTHON_TARGET"
    else
      run_audit_tool "Ruff Linter (Check Only)" "${PY_EXEC[@]}" ruff check "$CONF_PYTHON_TARGET"
      run_audit_tool "Ruff Formatter (Check Only)" "${PY_EXEC[@]}" ruff format --check "$CONF_PYTHON_TARGET"
    fi
    # Pyright: Microsoft static type checker for enforcing type safety across the project.
    run_audit_tool "Pyright Type Checker" "${PY_EXEC[@]}" pyright "$CONF_PYTHON_TARGET"
  fi

  if [ "$PROCESS_GOLANG" = true ]; then
    echo "[Golang]"
    # gofumpt: Stricter, more opinionated Go formatter.
    # -l: list affected files, -w: write changes, -extra: enable extra rules
    local gofumpt_args=("${CONF_GOFUMPT_FLAGS[@]}")
    if [ "$PROCESS_EXTENDED" = true ]; then
      gofumpt_args+=(-extra)
    fi
    if [ "$PROCESS_FIX" = true ]; then
      # Commit reformatting to source files
      run_audit_tool "Gofumpt (Fix)" gofumpt "${gofumpt_args[@]}" -w "$CONF_GOLANG_TARGET_CDN"
    else
      # Default mode: Fail if any non-compliant files are listed on stdout.
      run_audit_tool_nonzero_output "Gofumpt (Check Only)" gofumpt "${gofumpt_args[@]}" "$CONF_GOLANG_TARGET_CDN"
    fi

    # golangci-lint: High-performance orchestrator for Go linters.
    local EXT_LINTERS=""
    local GOLANGCI_FIX_FLAG=""
    [ "$PROCESS_FIX" = true ] && GOLANGCI_FIX_FLAG="--fix"
    if [ "$PROCESS_EXTENDED" = true ]; then
      # Extended mode: adds linters for complexity, magic numbers, and stylistic edge cases.
      EXT_LINTERS="--enable=gocritic,goconst,mnd,interfacebloat,gocyclo,copyloopvar,bodyclose,nilerr,nilnil"

      # go fix: Modernizes legacy Go code patterns.
      if [ "$PROCESS_FIX" = true ]; then
        run_audit_tool "Go Fix (Fix Mode)" go fix "$CONF_GOLANG_TARGET_CDR"
      else
        run_audit_tool "Go Fix (Check Only)" go fix -diff "$CONF_GOLANG_TARGET_CDR"
      fi
    fi
    run_audit_tool "GolangCI Meta-Linter" golangci-lint run "$EXT_LINTERS" "${CONF_GOLANGCI_FLAGS[@]}" "$GOLANGCI_FIX_FLAG" "$CONF_GOLANG_TARGET_CDR"
  fi

  if [ "$PROCESS_NODEJS" = true ]; then
    echo "[Node.js]"
    local node_zero_cfg=false
    if [ "$NODE_HAS_OXFMT_CFG" = false ] && [ "$NODE_HAS_BIOME_CFG" = false ] && [ "$NODE_HAS_ESLINT_CFG" = false ] && [ "$NODE_HAS_OXLINT_CFG" = false ]; then
      node_zero_cfg=true
    fi

    # Oxlint: Ultra-fast JavaScript/TypeScript linter (honors .oxlintrc.json / .oxlintignore).
    local OXLINT_FIX_FLAG=""
    [ "$PROCESS_FIX" = true ] && OXLINT_FIX_FLAG="--fix"
    run_audit_tool "Oxlint Linter" oxlint "$OXLINT_FIX_FLAG" "$CONF_NODEJS_TARGET" "${CONF_OXLINT_FLAGS[@]}"

    # oxfmt: Enforce Prettier/Oxfmt formatting only when configured (or on zero-config repos).
    if [ "$NODE_HAS_OXFMT_CFG" = true ] || [ "$node_zero_cfg" = true ]; then
      local OXFMT_MODE_FLAG=""
      [ "$PROCESS_FIX" = false ] && OXFMT_MODE_FLAG="--check"
      run_audit_tool "Oxfmt Formatter" oxfmt "$OXFMT_MODE_FLAG" "$CONF_NODEJS_TARGET" "${CONF_OXFMT_FLAGS[@]}" '!**/*.tpl.*'
    else
      echo "[INFO] Oxfmt Formatter skipped: No .oxfmtrc* or Prettier configuration detected."
    fi

    # Biome: Run only when Biome rules/package are configured (or on zero-config repos).
    if [ "$NODE_HAS_BIOME_CFG" = true ] || [ "$node_zero_cfg" = true ]; then
      local BIOME_FIX_FLAG=""
      [ "$PROCESS_FIX" = true ] && BIOME_FIX_FLAG="--write"
      run_audit_tool "Biome Audit" biome check "$BIOME_FIX_FLAG" "$CONF_NODEJS_TARGET" "${CONF_BIOME_FLAGS[@]}"
    else
      echo "[INFO] Biome Audit skipped: No Biome formatter/linter configuration detected."
    fi

    # TypeScript: Run read-only typecheck when tsconfig.json (root or pruned sub-project) and tsc exist.
    local -a tsconfigs=()
    if [ -f "${CONF_NODEJS_TARGET}/tsconfig.json" ]; then
      tsconfigs+=("${CONF_NODEJS_TARGET}/tsconfig.json")
    else
      local sub_tsc
      while IFS= read -r -d '' sub_tsc; do
        tsconfigs+=("$(format_path "$sub_tsc")")
      done < <(find "$CONF_NODEJS_TARGET" -maxdepth 3 \
        -type d \( -name ".git" -o -name "node_modules" -o -name ".venv" -o -name "venv" -o -name "vendor" -o -name "dist" -o -name "build" -o -name ".next" -o -name ".nuxt" -o -name ".output" -o -name ".svelte-kit" -o -name "coverage" \) -prune \
        -o -type f -name "tsconfig.json" -print0 2> /dev/null)
    fi
    local ts_cfg
    for ts_cfg in "${tsconfigs[@]}"; do
      local ts_dir
      ts_dir=$(dirname "$ts_cfg")
      if [ -x "${ts_dir}/node_modules/.bin/tsc" ]; then
        run_audit_tool "TypeScript Typecheck (tsc)" "${ts_dir}/node_modules/.bin/tsc" -p "$ts_cfg" --noEmit
      elif [ -x "./node_modules/.bin/tsc" ]; then
        run_audit_tool "TypeScript Typecheck (tsc)" "./node_modules/.bin/tsc" -p "$ts_cfg" --noEmit
      elif resolve_bin "tsc" > /dev/null 2>&1; then
        run_audit_tool "TypeScript Typecheck (tsc)" tsc -p "$ts_cfg" --noEmit
      fi
    done
  fi

  if [ "$PROCESS_BASH" = true ]; then
    echo "[Bash]"
    local SHLINT_SCRIPT="$CONF_SCRIPT_ROOT/shlint.sh"
    if [ -f "$SHLINT_SCRIPT" ]; then
      local SHLINT_MODE_FLAG="--check"
      [ "$PROCESS_FIX" = true ] && SHLINT_MODE_FLAG="--write"
      # Delegate to custom shlint.sh wrapper for deep multi-format linting (.sh, .bash, .inc) and formatting
      run_audit_tool "Bash Linter & Formatter (shlint)" bash "$SHLINT_SCRIPT" "$SHLINT_MODE_FLAG" "$CONF_BASH_TARGET"
    else
      # Fallback: Pruned ShellCheck and shfmt discovery if shlint.sh wrapper is absent.
      local bash_files=()
      local bf
      while IFS= read -r -d '' bf; do
        bash_files+=("$bf")
      done < <(find "$CONF_BASH_TARGET" -maxdepth "$CONF_SEARCH_DEPTH" \
        -type d \( -name ".git" -o -name "node_modules" -o -name ".venv" -o -name "venv" -o -name "vendor" -o -name ".cache" \) -prune \
        -o -type f \( -name "*.sh" -o -name "*.bash" -o -name "*.inc" \) -print0 2> /dev/null)

      if [ "${#bash_files[@]}" -gt 0 ]; then
        run_audit_tool "ShellCheck (Lint)" shellcheck "${CONF_SHELLCHECK_FLAGS[@]}" "${bash_files[@]}"
        if [ "$PROCESS_FIX" = true ]; then
          run_audit_tool "shfmt (Fix Mode)" shfmt "${CONF_SHFMT_FLAGS[@]}" -w "${bash_files[@]}"
        else
          run_audit_tool "shfmt (Check Only)" shfmt "${CONF_SHFMT_FLAGS[@]}" -d "${bash_files[@]}"
        fi
      else
        echo "[INFO] No Bash scripts found under $CONF_BASH_TARGET."
      fi
    fi
  fi

  if [ "$PROCESS_POWERSHELL" = true ]; then
    echo "[PowerShell]"
    local PS_FIX_FLAG=""
    [ "$PROCESS_FIX" = true ] && PS_FIX_FLAG="-Fix"
    local PS_STRICT_FLAG=""
    [ "$PROCESS_EXTENDED" = true ] && PS_STRICT_FLAG="-Strict"

    # pslint.ps1: Custom PowerShell linter wrapper utilizing PSScriptAnalyzer.
    run_audit_tool "PowerShell Linter (pslint)" pwsh -ExecutionPolicy Bypass -File "$CONF_SCRIPT_ROOT/pslint.ps1" -Path "$CONF_POWERSHELL_TARGET" -Recursive "$PS_FIX_FLAG" "$PS_STRICT_FLAG" "${CONF_PSLINT_FLAGS[@]}"
  fi
}

# --- AUDIT PHASE 2: ADVANCED LOGIC AND SAFETY ---
# PURPOSE: Executes Phase 2 layers focusing on logical complexity and safety.
# USAGE:   Triggered for Python, Golang, and general language-agnostic tools.
# INPUTS:  Uses PROCESS_* and PROCESS_EXTENDED flags.
# SIDE EFFECTS: Cumulative updates to GLOBAL_EXIT_STATUS.
run_phase_2_logic() {
  if [ "$PROCESS_GENERAL" = false ] && [ "$PROCESS_PYTHON" = false ] && [ "$PROCESS_GOLANG" = false ] && [ "$PROCESS_NODEJS" = false ] && [ "$PROCESS_BASH" = false ]; then
    if [ "$SELECTIVE_PHASES" = true ]; then
      echo "INFO: Phase 2 (Logic/Safety) is not applicable for the current ecosystem selection."
    fi
    return
  fi

  # PHASE 2: Advanced Logic Analysis (Complexity and Security Patterns)
  # -------------------------------------------------------------------------
  log_phase_banner "2" "LOGIC, SAFETY AND COMPLEXITY"
  if [ "$PROCESS_GENERAL" = true ]; then
    # Semgrep: Polyglot static analysis (autofix gated behind explicit --semgrep-fix to avoid corrupt AST rewrites).
    local SEMGREP_FIX_FLAG=""
    if [ "$PROCESS_SEMGREP_FIX" = true ]; then SEMGREP_FIX_FLAG="--autofix"; fi

    local SEMGREP_EXEC=()
    if ! resolve_bin "semgrep" > /dev/null 2>&1 && [ "$PYBIN_EXPLICIT" = true ]; then
      SEMGREP_EXEC=("${PY_EXEC[@]}")
    fi

    run_audit_tool "Semgrep Scan" "${SEMGREP_EXEC[@]}" semgrep scan "$SEMGREP_FIX_FLAG" "${CONF_SEMGREP_FLAGS[@]}" --config "$CONF_SEMGREP_CONFIG" --error "$CONF_GENERAL_TARGET"
  fi

  # ast-grep: Structural search utilizing tree-sitter for rule-based matching.
  if [ "$PROCESS_GENERAL" = true ] || [ "$HAS_ISOLATION" = true ]; then
    local ran_lang_rules=false
    if [ "$HAS_ISOLATION" = true ]; then
      local -a ast_specs=(
        "$PROCESS_PYTHON:Python:python-audit.yml:$CONF_PYTHON_TARGET"
        "$PROCESS_GOLANG:Golang:go-audit.yml:$CONF_GOLANG_TARGET"
        "$PROCESS_NODEJS:Node.js:node-audit.yml:$CONF_NODEJS_TARGET"
        "$PROCESS_BASH:Bash:bash-audit.yml:$CONF_BASH_TARGET"
      )
      local spec
      for spec in "${ast_specs[@]}"; do
        local s_enabled s_label s_rule s_target
        IFS=':' read -r s_enabled s_label s_rule s_target <<< "$spec"
        if [ "$s_enabled" = true ] && [ -f "$CONF_RULES_DIR/$s_rule" ]; then
          run_audit_tool "ast-grep security scan ($s_label, $s_rule)" ast-grep scan --config "$CONF_RULES_DIR/$s_rule" "$s_target"
          ran_lang_rules=true
        fi
      done
    fi

    # Global or --general-only scan: iterate over valid .yml rulesets in CONF_RULES_DIR.
    if [ "$ran_lang_rules" = false ] && [ "$PROCESS_GENERAL" = true ] && [ -d "$CONF_RULES_DIR" ]; then
      local rule_file
      for rule_file in "$CONF_RULES_DIR"/*.yml; do
        [ -f "$rule_file" ] || continue
        local rule_name
        rule_name=$(basename "$rule_file")
        run_audit_tool "ast-grep security scan ($rule_name)" ast-grep scan --config "$rule_file" "$CONF_GENERAL_TARGET"
      done
    fi
  fi
  if [ "$PROCESS_PYTHON" = true ]; then
    # Bandit: Security-focused static analysis for Python.
    run_audit_tool "Bandit Security Scan" "${PY_EXEC[@]}" bandit "${CONF_BANDIT_FLAGS[@]}" "$CONF_PYTHON_TARGET"
    # Radon: Measures cyclomatic complexity to flag poorly structured code (technical debt).
    run_audit_tool "Radon Complexity Analysis" "${PY_EXEC[@]}" radon cc "$CONF_PYTHON_TARGET" "${CONF_RADON_FLAGS[@]}"
  fi

  if [ "$PROCESS_GOLANG" = true ]; then
    # gosec: Specialized security scanner catching Go-specific vulnerabilities and unsafe patterns.
    run_audit_tool "Gosec Security Scan" gosec "${CONF_GOSEC_FLAGS[@]}" "$CONF_GOLANG_TARGET_CDR"

    if [ "$PROCESS_INSPECTION" = true ]; then
      # NilAway: Deep static analysis for detecting potential nil-pointer dereferences (panics).
      run_audit_tool "NilAway Panic Detection" nilaway "$CONF_GOLANG_TARGET_CDR"
    fi

    if [ "$PROCESS_EXTENDED" = true ]; then
      # Nilness: Precise analysis for detecting potential nil comparisons and pointer misuse.
      run_audit_tool "Nilness Logic Scan" nilness "$CONF_GOLANG_TARGET_CDR"
    fi
  fi
}

# --- AUDIT PHASE 3: REPOSITORY HYGIENE ---
# PURPOSE: Executes Phase 3 layers for technical debt and dead code reduction.
# USAGE:   Currently optimized for Python-centric project hygiene.
# INPUTS:  Uses PROCESS_PYTHON flag.
# SIDE EFFECTS: Cumulative updates to GLOBAL_EXIT_STATUS.
run_phase_3_cleanup() {
  if [ "$PROCESS_PYTHON" = false ]; then
    if [ "$SELECTIVE_PHASES" = true ]; then
      echo "INFO: Phase 3 (Cleanup) is currently only applicable for Python projects."
    fi
    return
  fi
  # PHASE 3: Repository Hygiene
  # -------------------------------------------------------------------------
  log_phase_banner "3" "CODE CLEANUP (HYGIENE)"

  # Vulture: Scans for dead code (unused variables/functions) with high confidence.
  run_audit_tool "Vulture Dead Code Scan" "${PY_EXEC[@]}" vulture "$CONF_PYTHON_TARGET" --min-confidence "$CONF_VULTURE_CONFIDENCE" --exclude ".git,.venv,venv,node_modules,dist,build"
}

# --- AUDIT PHASE 4: SECRETS MANAGEMENT ---
# PURPOSE: Executes Phase 4 layers for secret detection and identity management.
# USAGE:   Global security check for hard-coded credentials/tokens.
# INPUTS:  Uses PROCESS_GENERAL flag.
# SIDE EFFECTS: Critical alerts if sensitive data is found in plain text.
run_phase_4_secrets() {
  if [ "$PROCESS_GENERAL" = false ]; then
    if [ "$SELECTIVE_PHASES" = true ]; then
      echo "INFO: Phase 4 (Secrets) is not applicable when general security tools are disabled."
    fi
    return
  fi
  # PHASE 4: Identity & Secrets Management
  # -------------------------------------------------------------------------
  log_phase_banner "4" "SECRETS DETECTION"
  # TruffleHog: Scans the filesystem for hard-coded passwords, keys, and tokens.
  run_audit_tool "TruffleHog Secrets Scan" trufflehog filesystem "${CONF_TRUFFLEHOG_FLAGS[@]}" "$CONF_GENERAL_TARGET"
}

# --- AUDIT PHASE 5: SUPPLY CHAIN & SBOM ---
# PURPOSE: Executes Phase 5 layers for SBOM generation and supply chain audit.
# USAGE:   Deep dependency scanning and holistic configuration audits.
# INPUTS:  Uses PROCESS_EXTRA_SCAN and standard ecosystem flags.
# SIDE EFFECTS: Outputs dependency vulnerability reports and Syft SBOM summaries.
run_phase_5_supply_chain() {
  local NEED_PHASE=false
  [ "$PROCESS_GENERAL" = true ] || [ "$PROCESS_PYTHON" = true ] || [ "$PROCESS_GOLANG" = true ] || [ "$PROCESS_NODEJS" = true ] || [ "$PROCESS_EXTRA_SCAN" = true ] && NEED_PHASE=true
  if [ "$NEED_PHASE" = false ]; then
    if [ "$SELECTIVE_PHASES" = true ]; then
      echo "INFO: Phase 5 (Supply Chain) is not applicable for the current ecosystem selection."
    fi
    return
  fi

  # PHASE 5: Supply Chain Management (Dependency Audit & SBOM)
  # -------------------------------------------------------------------------
  log_phase_banner "5" "SUPPLY CHAIN AND VULNERABILITIES"

  if [ "$PROCESS_GENERAL" = true ]; then
    # Grype: General vulnerability scanner for OS packages and lock files.
    run_audit_tool "Grype Vulnerability Scan" grype "${CONF_GRYPE_FLAGS[@]}" "$CONF_GENERAL_TARGET"
  fi

  if [ "$PROCESS_PYTHON" = true ]; then
    # pip-audit: Purpose-built scanner utilizing the Python Packaging Advisory (PyPA) database.
    local PIP_AUDIT_MANIFEST_FOUND=false
    local PIP_FIX_FLAG=""
    [ "$PROCESS_FIX" = true ] && PIP_FIX_FLAG="--fix"
    local target_tool="pip-audit"
    if [ "$PYBIN_EXPLICIT" = true ]; then target_tool="pip_audit"; fi

    local -a req_candidates=("requirements.txt" "requirements-dev.txt")
    if [ -d "requirements" ]; then
      local extra_req
      for extra_req in requirements/*.txt; do
        [ -f "$extra_req" ] && req_candidates+=("$extra_req")
      done
    fi

    local req_file
    for req_file in "${req_candidates[@]}"; do
      if [ -f "$req_file" ]; then
        run_audit_tool "pip-audit ($req_file)" "${PY_EXEC[@]}" "$target_tool" "${CONF_PIPAUDIT_FLAGS[@]}" -r "$req_file" "$PIP_FIX_FLAG"
        PIP_AUDIT_MANIFEST_FOUND=true
      fi
    done

    if [ -f "pyproject.toml" ]; then
      run_audit_tool "pip-audit (pyproject.toml)" "${PY_EXEC[@]}" "$target_tool" "${CONF_PIPAUDIT_FLAGS[@]}" "$PIP_FIX_FLAG"
      PIP_AUDIT_MANIFEST_FOUND=true
    fi

    if [ "$PIP_AUDIT_MANIFEST_FOUND" = false ]; then
      echo "[WARNING] pip-audit skipped: No dependency manifest (requirements.txt or pyproject.toml) detected in project root."
    fi
  fi

  if [ "$PROCESS_NODEJS" = true ]; then
    _audit_nodejs_lockfile_dir() {
      local dir="$1"
      local label_suffix=""
      [ "$dir" != "$CONF_NODEJS_TARGET" ] && [ "$dir" != "." ] && label_suffix=" ($(basename "$dir"))"

      local prev_pwd
      prev_pwd=$(pwd)
      if ! cd "$dir"; then
        echo "Error: Cannot enter lockfile directory '$dir'" >&2
        return 1
      fi

      if [ -f "package-lock.json" ] || [ -f "npm-shrinkwrap.json" ]; then
        run_audit_tool "NPM Audit${label_suffix}" npm audit "${CONF_NPM_AUDIT_FLAGS[@]}"
      elif [ -f "pnpm-lock.yaml" ]; then
        local pnpm_mjs=""
        if [ "$IS_CYGWIN" = true ] || [ "$IS_MSYS" = true ]; then
          local pnpm_real=""
          pnpm_real=$(command -v "pnpm" 2> /dev/null || true)
          if [ -n "$pnpm_real" ] && command -v readlink > /dev/null 2>&1; then
            pnpm_real=$(readlink -f "$pnpm_real" 2> /dev/null || printf '%s' "$pnpm_real")
          fi
          if [ -n "$pnpm_real" ] && [ -f "$pnpm_real" ]; then
            local pnpm_dir
            pnpm_dir=$(dirname "$pnpm_real")
            # When pnpm runs its JS fallback shell wrapper (no native binary installed), Cygwin does
            # not translate /cygdrive/... paths before passing bin/pnpm.mjs to Windows node.exe.
            if [ -f "$pnpm_dir/node_modules/pnpm/bin/pnpm.mjs" ] && grep -q 'exec node ' "$pnpm_dir/node_modules/pnpm/pnpm" 2> /dev/null; then
              pnpm_mjs=$(format_path "$pnpm_dir/node_modules/pnpm/bin/pnpm.mjs")
            fi
          fi
        fi
        if [ -n "$pnpm_mjs" ] && resolve_bin "node" > /dev/null 2>&1; then
          run_audit_tool "PNPM Audit${label_suffix}" node "$pnpm_mjs" audit --audit-level=high
        else
          run_audit_tool "PNPM Audit${label_suffix}" pnpm audit --audit-level=high
        fi
      elif [ -f "yarn.lock" ]; then
        local yarn_ver=""
        yarn_ver=$(yarn --version 2> /dev/null || true)
        if [[ "$yarn_ver" == 1.* ]] || [ -z "$yarn_ver" ]; then
          run_audit_tool "Yarn Audit${label_suffix}" yarn audit --level high
        else
          run_audit_tool "Yarn Audit${label_suffix}" yarn npm audit --severity high
        fi
      fi

      cd "$prev_pwd" || return 1
    }

    # Audit via the package manager matching lockfiles at root (or pruned sub-projects in polyglot repos).
    if [ -f "package-lock.json" ] || [ -f "npm-shrinkwrap.json" ] || [ -f "pnpm-lock.yaml" ] || [ -f "yarn.lock" ]; then
      _audit_nodejs_lockfile_dir "."
    else
      local -a lock_dirs=()
      local lf
      while IFS= read -r -d '' lf; do
        local ld
        ld=$(dirname "$lf")
        local seen=false
        local existing
        for existing in "${lock_dirs[@]}"; do
          [ "$existing" = "$ld" ] && seen=true && break
        done
        [ "$seen" = false ] && lock_dirs+=("$ld")
      done < <(find "$CONF_NODEJS_TARGET" -maxdepth 3 \
        -type d \( -name ".git" -o -name "node_modules" -o -name ".venv" -o -name "venv" -o -name "vendor" -o -name "dist" -o -name "build" -o -name ".next" -o -name ".nuxt" -o -name ".output" -o -name ".svelte-kit" -o -name "coverage" \) -prune \
        -o -type f \( -name "package-lock.json" -o -name "npm-shrinkwrap.json" -o -name "pnpm-lock.yaml" -o -name "yarn.lock" \) -print0 2> /dev/null)

      if [ "${#lock_dirs[@]}" -eq 0 ]; then
        echo "[INFO] Node.js Audit skipped: No lockfile (package-lock.json, pnpm-lock.yaml, yarn.lock) detected."
      else
        local lock_dir
        for lock_dir in "${lock_dirs[@]}"; do
          _audit_nodejs_lockfile_dir "$lock_dir"
        done
      fi
    fi
  fi

  if [ "$PROCESS_GOLANG" = true ]; then
    # govulncheck: Official Google tool for scanning the Go vulnerability database.
    run_audit_tool "GoVulnCheck" govulncheck "$CONF_GOLANG_TARGET_CDR"
  fi

  if [ "$PROCESS_EXTRA_SCAN" = true ]; then
    echo "[General Purpose Extra Scans]"
    # Syft: Generates an SBOM listing all software components.
    run_audit_tool "Syft SBOM Generation" syft "$CONF_GENERAL_TARGET"
    # Trivy: Comprehensive second-opinion scanner for vulns and misconfigurations.
    run_audit_tool "Trivy Holistic Scan" trivy filesystem "${CONF_TRIVY_FLAGS[@]}" "$CONF_GENERAL_TARGET"
  fi
}

# ===== MODULES: REPORTING AND ORCHESTRATION =====

# --- MODULE: AUTOMATED INSTALLATION ENGINE ---
# PURPOSE: Detects and installs missing tools into user-context without sudo.
# USAGE:   Called before audit phases when --install flags are active.
# INPUTS:  Ecosystem-specific requests.
# SIDE EFFECTS: Modifies ~/.local/bin, ~/.npm-global, and GOPATH/bin.

# Helper: Checks if a binary is installed in a local user-context path.
is_local_tool() {
  local bin="$1"
  local resolved_bin
  resolved_bin=$(resolve_bin "$bin" 2> /dev/null) || return 1
  local bin_path
  bin_path=$(command -v "$resolved_bin" 2> /dev/null || true)
  [ -z "$bin_path" ] && return 1

  local user_bin_norm
  user_bin_norm=$(to_posix_path "$CONF_USER_BIN")
  local npm_prefix_norm
  npm_prefix_norm=$(to_posix_path "$CONF_NPM_PREFIX")
  local gopath_bin
  gopath_bin=$(get_gopath_bin)

  # Residency Check: Compare resolved path against known local prefixes.
  if [[ "$bin_path" == "${user_bin_norm}"* ]] ||
    [[ "$bin_path" == "${npm_prefix_norm}"* ]] ||
    [[ -n "$gopath_bin" && "$bin_path" == "${gopath_bin}"* ]]; then
    return 0
  fi
  return 1
}

download_and_run_script() {
  local label="$1"
  local url="$2"
  shift 2
  local tmp_script
  tmp_script=$(mktemp)
  ACTIVE_TMP_FILE="$tmp_script"
  if ! curl "${CURL_OPTS[@]}" -o "$tmp_script" "$url"; then
    rm -f "$tmp_script"
    ACTIVE_TMP_FILE=""
    echo "Error: Failed to download installer script for $label from $url" >&2
    return 1
  fi
  local first_line=""
  if [ -s "$tmp_script" ]; then
    IFS= read -r first_line < "$tmp_script" || true
  fi
  if [ ! -s "$tmp_script" ] || [[ "$first_line" != "#!"* ]]; then
    rm -f "$tmp_script"
    ACTIVE_TMP_FILE=""
    echo "Error: Downloaded installer for $label is empty or not a valid script." >&2
    return 1
  fi
  local rc=0
  sh "$tmp_script" "$@" || rc=$?
  rm -f "$tmp_script"
  ACTIVE_TMP_FILE=""
  return "$rc"
}

bootstrap_uv() {
  if ! resolve_bin "uv" > /dev/null 2>&1; then
    echo "--> [Bootstrap] Installing 'uv' into user context..."
    download_and_run_script "uv" "https://astral.sh/uv/install.sh"
    export PATH="${HOME}/.local/bin:${PATH}"
  fi
}

prep_npm_prefix() {
  if [ ! -d "$CONF_NPM_PREFIX" ]; then
    echo "--> [Prep] Configuring local NPM prefix: $CONF_NPM_PREFIX"
    mkdir -p "$CONF_NPM_PREFIX"
  fi
  # Scope prefix to current process via NPM_CONFIG_PREFIX instead of mutating ~/.npmrc.
  # On Cygwin convert POSIX paths for native Windows npm; Windows also installs global bins into prefix root.
  if [ "$IS_CYGWIN" = true ]; then
    NPM_CONFIG_PREFIX=$(format_path "$CONF_NPM_PREFIX")
    export NPM_CONFIG_PREFIX
  else
    export NPM_CONFIG_PREFIX="$CONF_NPM_PREFIX"
  fi
  export PATH="${CONF_NPM_PREFIX}/bin:${CONF_NPM_PREFIX}:${PATH}"
}

install_python_tool() {
  local pkg="$1"
  echo "--> [Install/Update] Python tool: $pkg"
  bootstrap_uv
  if resolve_bin "uv" > /dev/null 2>&1; then
    if [ "$pkg" = "semgrep" ]; then
      uv tool install "$pkg" --with setuptools --upgrade --force
    else
      uv tool install "$pkg" --upgrade --force
    fi
  else
    "$CONF_PYTHON_BIN" -m pip install --user "$pkg" --upgrade
  fi
}

install_golang_tool() {
  local url="$1"
  echo "--> [Install] Golang tool: $url"
  go install "${GO_OPTS[@]}" "${url}@latest"
}

install_nodejs_tool() {
  local pkg="$1"
  echo "--> [Install/Update] Node.js tool: $pkg"
  prep_npm_prefix
  # Appending @latest ensures version refresh for both unscoped ("pkg") and scoped ("@scope/pkg") packages.
  if [[ "$pkg" != @*/* && "$pkg" != *"@"* ]] || [[ "$pkg" == @*/* && "${pkg#@}" != *"@"* ]]; then
    pkg="${pkg}@latest"
  fi
  npm install -g "$pkg"
}

install_script_tool() {
  local label="$1"
  local url="$2"
  echo "--> [Install/Update] $label via official script..."
  mkdir -p "$CONF_USER_BIN"
  download_and_run_script "$label" "$url" -b "$CONF_USER_BIN"
}

# Helper: Validates that an installation or update request has a valid scope.
validate_install_scope() {
  if [ "$PROCESS_INSTALL" = true ] || [ "$PROCESS_INSTALL_ONLY" = true ] ||
    [ "$PROCESS_UPDATE" = true ] || [ "$PROCESS_UPDATE_ONLY" = true ]; then
    if [ "$HAS_ISOLATION" = false ] && [ "$SELECTIVE_PHASES" = false ] && [ "$PROCESS_AUTO" = false ]; then
      echo "WARNING: --install/--update flags require a specified scope (--python, --golang, --run-*, etc.)."
      echo "To prevent accidental global bloat, please specify which tools you need."
      exit 1
    fi
  fi
}

# Lifecycle: Executes installation or update for requested ecosystems.
execute_install_logic() {
  if [ "$PROCESS_INSTALL" = false ] && [ "$PROCESS_INSTALL_ONLY" = false ] &&
    [ "$PROCESS_UPDATE" = false ] && [ "$PROCESS_UPDATE_ONLY" = false ]; then return; fi

  echo "========================================================="
  echo " INSTALLATION & UPDATE ENGINE (USER-CONTEXT)"
  echo "========================================================="

  local do_install=false
  local do_update=false
  if [ "$PROCESS_INSTALL" = true ] || [ "$PROCESS_INSTALL_ONLY" = true ]; then do_install=true; fi
  if [ "$PROCESS_UPDATE" = true ] || [ "$PROCESS_UPDATE_ONLY" = true ]; then do_update=true; fi

  # Helper: Trigger condition separating --install (missing tools) from --update (existing local tools).
  should_process() {
    local bin="$1"
    if ! resolve_bin "$bin" > /dev/null 2>&1; then
      [ "$do_install" = true ] && return 0 || return 1
    fi

    if [ "$do_update" = true ] && is_local_tool "$bin"; then
      return 0
    fi

    return 1
  }

  if [ "$PROCESS_PYTHON" = true ]; then
    local tool
    for tool in "${AUDIT_PYTHON_TOOLS[@]}"; do
      if should_process "$tool"; then
        install_python_tool "$tool"
      fi
    done
  fi

  if [ "$PROCESS_GOLANG" = true ]; then
    local tool
    for tool in "${AUDIT_GOLANG_TOOLS[@]}"; do
      [ "$tool" = "go" ] && continue
      if should_process "$tool"; then
        case $tool in
          "gofumpt") install_golang_tool "mvdan.cc/gofumpt" ;;
          "golangci-lint") install_golang_tool "github.com/golangci/golangci-lint/cmd/golangci-lint" ;;
          "nilaway") install_golang_tool "github.com/uber-go/nilaway/cmd/nilaway" ;;
          "nilness") install_golang_tool "golang.org/x/tools/go/analysis/passes/nilness/cmd/nilness" ;;
          "gosec") install_golang_tool "github.com/securego/gosec/v2/cmd/gosec" ;;
          "govulncheck") install_golang_tool "golang.org/x/vuln/cmd/govulncheck" ;;
        esac
      fi
    done
  fi

  if [ "$PROCESS_NODEJS" = true ]; then
    if should_process "oxlint"; then install_nodejs_tool "oxlint"; fi
    if should_process "oxfmt"; then install_nodejs_tool "oxfmt"; fi
    if should_process "biome"; then install_nodejs_tool "@biomejs/biome"; fi
  fi

  if [ "$PROCESS_BASH" = true ]; then
    if should_process "shfmt"; then
      install_golang_tool "mvdan.cc/sh/v3/cmd/shfmt"
    fi
    if should_process "shellcheck"; then
      # We use the Node.js wrapper for a reliable no-sudo binary installation.
      install_nodejs_tool "shellcheck"
    fi
  fi

  if [ "$PROCESS_GENERAL" = true ]; then
    if [ "$SELECTIVE_PHASES" = false ] || [ "$RUN_PHASE_2" = true ]; then
      if should_process "semgrep"; then install_python_tool "semgrep"; fi
      if should_process "ast-grep"; then install_nodejs_tool "@ast-grep/cli"; fi
    fi

    if [ "$SELECTIVE_PHASES" = false ] || [ "$RUN_PHASE_4" = true ]; then
      if should_process "trufflehog"; then
        install_script_tool "TruffleHog" "https://raw.githubusercontent.com/trufflesecurity/trufflehog/main/scripts/install.sh"
      fi
    fi

    if [ "$SELECTIVE_PHASES" = false ] || [ "$RUN_PHASE_5" = true ]; then
      if should_process "trivy"; then
        install_script_tool "Trivy" "https://raw.githubusercontent.com/aquasecurity/trivy/main/contrib/install.sh"
      fi
      if should_process "grype"; then
        install_script_tool "Grype" "https://raw.githubusercontent.com/anchore/grype/main/install.sh"
      fi
      if should_process "syft"; then
        install_script_tool "Syft" "https://raw.githubusercontent.com/anchore/syft/main/install.sh"
      fi
    fi
  fi

  if [ "$PROCESS_POWERSHELL" = true ]; then
    if resolve_bin "pwsh" > /dev/null 2>&1; then
      echo "--> [Install/Update] Bootstrapping PowerShell dependencies (PSScriptAnalyzer)..."
      pwsh -ExecutionPolicy Bypass -File "$CONF_SCRIPT_ROOT/pslint.ps1" -CheckLinter
    else
      echo "[WARNING] pwsh not found. Cannot bootstrap PowerShell dependencies."
    fi
  fi

  echo "--- INSTALLATION/UPDATE COMPLETE ---"
  if [ "$PROCESS_INSTALL_ONLY" = true ] || [ "$PROCESS_UPDATE_ONLY" = true ]; then
    echo "Pre-staging/Update complete. Audit execution skipped as requested."
    exit 0
  fi
}

# --- MODULE: AUDIT TERMINATION AND REPORTING ---
# PURPOSE: Concludes the audit session and returns the final unified status.
# USAGE:   Final operation in the main() orchestrator.
# INPUTS:  Uses GLOBAL_EXIT_STATUS.
# SIDE EFFECTS: Terminates the script with exit status 0 or 1.
finalize_report() {
  local end_time
  end_time=$(date +%s)
  local duration
  duration=$((end_time - AUDIT_START_TIME))
  local timestamp
  timestamp=$(date +"%Y-%m-%d %H:%M:%S")

  echo -e "\n#########################################################"
  echo "#              AUDIT SUMMARY AND EXECUTION              #"
  echo "#########################################################"
  echo "# END TIME   : ${timestamp}"
  echo "# DURATION   : ${duration} seconds"
  echo "# FAILED     : ${FAILED_TOOLS_COUNT} tool(s)"
  echo "# SKIPPED    : ${SKIPPED_TOOLS_COUNT} tool(s) not installed"
  if [ "$GLOBAL_EXIT_STATUS" -eq 0 ]; then
    if [ "$SKIPPED_TOOLS_COUNT" -gt 0 ]; then
      echo "# STATUS     : [PASSED WITH SKIPS] EXECUTED CONTROLS COMPLIANT"
    else
      echo "# STATUS     : [PASSED] ALL CONTROLS COMPLIANT"
    fi
  else
    echo "# STATUS     : [FAILED] ISSUES DETECTED FOR REMEDIATION"
  fi
  exit $GLOBAL_EXIT_STATUS
}

# shellcheck disable=SC2329
cleanup_on_exit() {
  if [ -n "${ACTIVE_TMP_FILE:-}" ] && [ -f "$ACTIVE_TMP_FILE" ]; then
    rm -f "$ACTIVE_TMP_FILE"
  fi
  if [ -n "${DIAG_TMP_DIR:-}" ] && [ -d "$DIAG_TMP_DIR" ]; then
    rm -rf "$DIAG_TMP_DIR"
  fi
  if [ "${LOG_FDS_SAVED:-false}" = true ]; then
    exec 1>&3 2>&4 3>&- 4>&-
    LOG_FDS_SAVED=false
  fi
}

# --- MODULE: ORCHESTRATOR, MAIN EXECUTION ENTRY POINT ---
# PURPOSE: Top-level entry point and execution coordinator for the audit script.
# USAGE:   main "$@"
# INPUTS:  $@: Command-line arguments.
# SIDE EFFECTS: Orchestrates the full lifecycle from init to reporting.
main() {
  setup_environment

  trap cleanup_on_exit EXIT
  trap 'echo "INTERRUPTED: Cleaning up..." >&2; [ -n "$(jobs -pr)" ] && kill $(jobs -pr) 2>/dev/null || true; exit 1' SIGINT SIGTERM

  parse_arguments "$@"
  validate_install_scope

  # Operational Phase: Context & Readiness
  resolve_context
  init_reporting
  announce_resolved_scope
  run_diagnosis

  # Operational Phase: Toolset Synchronization
  execute_install_logic

  # Enable Audit Mode (Cumulative Reporting)
  set +e

  [ "$RUN_PHASE_1" = true ] && run_phase_1_quality
  [ "$RUN_PHASE_2" = true ] && run_phase_2_logic
  [ "$RUN_PHASE_3" = true ] && run_phase_3_cleanup
  [ "$RUN_PHASE_4" = true ] && run_phase_4_secrets
  [ "$RUN_PHASE_5" = true ] && run_phase_5_supply_chain

  finalize_report
}

# Invoke Entry Point
main "$@"
