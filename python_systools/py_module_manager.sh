#!/usr/bin/env bash
# -----------------------------------------------------------------------------
#  py_module_manager.sh
#  v1.4.0  2026/12/28  XdG
# -----------------------------------------------------------------------------
# OBJECTIVE:
#   A modular, Bash-only utility (Linux, Cygwin, MSYS2) to manage the lifecycle
#   of Python packages with atomic registry-based backups/restores, offline
#   wheelhouse support, dependency checking, snapshot diffing, RPM-ownership
#   safety, optional ELF isolation verification, and PEP 503 reconciliation.
# -----------------------------------------------------------------------------

set -euo pipefail

# Track all active temp files so EXIT/INT/TERM never leaves orphans.
declare -a TMP_FILES=()
register_tmp() {
    TMP_FILES+=("$1")
}
cleanup_tmp() {
    local f
    for f in "${TMP_FILES[@]+"${TMP_FILES[@]}"}"; do
        [[ -n "$f" && -e "$f" ]] && rm -f "$f"
    done
    TMP_FILES=()
}
trap cleanup_tmp EXIT
trap 'cleanup_tmp; exit 130' INT
trap 'cleanup_tmp; exit 143' TERM

# ----- 1. Global Configuration Registry -----
declare -A CONF
CONF[PYTHON_BIN]="${PYTHON:-}"
CONF[JQ_BIN]="${JQ:-jq}"
CONF[REGISTRY_FILE]="${PYTHON_PKG_REGISTRY:-}"
CONF[ACTION]=""
CONF[ACTION_ARG]=""
CONF[FORMAT]="text"
CONF[FORCE]=0
CONF[STRICT]=0
CONF[DRY_RUN]=0
CONF[BACKUP_ALL]=1
CONF[EXCLUDE]=""
CONF[KEEP_BACKUP]=0
CONF[FIND_LINKS]=""
CONF[NO_INDEX]=0
CONF[REQUIRE_HASHES]=0
CONF[CHECK_ELF]=0
CONF[TPL_SRC]="${XG_TPL_SRC:-/usr/src/packages/TEMPLATE/SOURCES}"
CONF[SRCBASE]="${XG_SRCBASE:-/opt/lib}"
CONF[PY_PLATFORM]=""

# Single shared Python helper block (source of truth for PEP 503 normalization,
# comment/marker/compound-specifier parsing, and live metadata inspection).
read -r -d '' REG_LIB_PY << 'PYLIBEOF' || true
import importlib.metadata as _im
import json as _json
import re as _re

try:
    from packaging.markers import Marker as _Marker
    from packaging.specifiers import SpecifierSet as _SpecifierSet
    from packaging.version import InvalidVersion as _InvalidVersion, Version as _Version
    HAS_PACKAGING = True
except ImportError:
    _Marker = None
    _SpecifierSet = None
    _Version = None
    _InvalidVersion = Exception
    HAS_PACKAGING = False

_SPEC_RE = _re.compile(r"^([^<>=!~;\[\s]+)(?:\[[^\]]*\])?\s*((?:@|===|==|>=|<=|~=|!=|>|<).+)$")

def norm(s):
    return _re.sub(r"[-_.]+", "-", s.split("[", 1)[0].strip()).lower()

def strip_comment(line):
    line = line.rstrip("\r\n")
    if line.lstrip().startswith("#"):
        return ""
    return _re.sub(r"\s+#.*$", "", line).strip()

def split_spec(raw, eval_markers=True):
    line = strip_comment(raw)
    if not line or line.startswith("-"):
        return None
    marker = ""
    if ";" in line:
        spec, marker = line.split(";", 1)
        spec, marker = spec.strip(), marker.strip()
    else:
        spec = line
    if not spec:
        return None
    if eval_markers and marker and HAS_PACKAGING and _Marker is not None:
        try:
            if not _Marker(marker).evaluate():
                return None
        except Exception:
            pass
    m = _SPEC_RE.match(spec)
    if not m:
        name = spec.split("[", 1)[0].strip()
        return (norm(name), "bare", "", name)
    name, rest = m.group(1).strip(), m.group(2).strip()
    if rest.startswith("@"):
        return (norm(name), "url", rest[1:].strip(), name)
    if rest.startswith("==") and not rest.startswith("===") and "," not in rest and "*" not in rest:
        return (norm(name), "pin", rest[2:].strip(), name)
    return (norm(name), "spec", rest, name)

def format_spec_val(kind, val):
    if kind == "bare":
        return ""
    return val

def parse_reg(path, eval_markers=True):
    reg = {}
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            item = split_spec(raw, eval_markers=eval_markers)
            if item is not None:
                key, kind, val, name = item
                reg[key] = (kind, val, name)
    return reg

def load_live_dists():
    live = {}
    warnings = []
    for d in _im.distributions():
        md = d.metadata
        if not md:
            continue
        name = md.get("Name")
        if not name:
            continue
        key = norm(name)
        url = ""
        raw_direct = d.read_text("direct_url.json")
        if raw_direct:
            try:
                parsed = _json.loads(raw_direct)
                if isinstance(parsed, dict):
                    url = str(parsed.get("url") or "")
            except ValueError:
                url = ""
        if key in live:
            warnings.append(
                f"Duplicate distribution detected for '{key}' (active={live[key][0]}, shadowed={d.version})"
            )
            continue
        live[key] = (d.version, url, d)
    return live, warnings
PYLIBEOF

# ----- 2. Log, Error, and Runtime Helpers -----
log() { printf '[%s] %s\n' "$(date +'%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
error() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

is_win_shell() {
    [[ "${OSTYPE:-}" == cygwin* || "${OSTYPE:-}" == msys* ]] && command -v cygpath &>/dev/null
}

normalize_path() {
    local p="$1"
    [[ -z "$p" ]] && return 0
    if is_win_shell; then
        cygpath -u "$p"
    else
        printf '%s\n' "$p"
    fi
}

to_py_path() {
    local p="$1"
    [[ -z "$p" ]] && return 0
    if [[ "${CONF[PY_PLATFORM]}" == "win32" ]] && is_win_shell; then
        cygpath -m "$p"
    else
        printf '%s\n' "$p"
    fi
}

# Read-only check that a directory (or its nearest existing ancestor) is writable.
check_dir_creatable_writable() {
    local d="$1" label="$2"
    local probe="$d"
    while [[ ! -e "$probe" ]]; do
        local parent
        parent="$(dirname "$probe")"
        [[ "$parent" == "$probe" ]] && break
        probe="$parent"
    done
    [[ ! -d "$probe" ]] && error "${label} parent is not a directory: $probe"
    [[ ! -w "$probe" ]] && error "${label} directory is not writable: $probe"
    return 0
}

ensure_dir() {
    local d="$1" label="$2"
    if [[ ! -d "$d" ]]; then
        log "Creating ${label} directory: $d"
        mkdir -p "$d"
    fi
    [[ ! -w "$d" ]] && error "${label} directory is not writable: $d"
    return 0
}

# Run target Python without caller PYTHONPATH or user site-packages pollution,
# while preserving PYTHONHOME / pyvenv.cfg for relocated or virtual environments.
py_exec() {
    env -u PYTHONPATH -u PYTHONUSERBASE "${CONF[PYTHON_BIN]}" -s "$@"
}

build_pip_args() {
    local -n _pip_args=$1
    _pip_args=()
    [[ "${CONF[NO_INDEX]}" -eq 1 ]] && _pip_args+=("--no-index")
    if [[ -n "${CONF[FIND_LINKS]}" ]]; then
        _pip_args+=("--find-links" "$(to_py_path "${CONF[FIND_LINKS]}")")
    fi
    [[ "${CONF[REQUIRE_HASHES]}" -eq 1 ]] && _pip_args+=("--require-hashes")
    return 0
}

clean_registry_lines() {
    local data_file="$1"
    awk '
        {
            sub(/\r$/, "")
            if ($0 ~ /^[[:space:]]*#/) next
            sub(/[[:space:]]+#.*/, "")
            sub(/^[[:space:]]+/, "")
            sub(/[[:space:]]+$/, "")
            if (length($0) > 0) print $0
        }
    ' "$data_file"
}

parse_pkg_array() {
    local -n _out=$1
    local raw_csv="$2"
    _out=()
    local IFS=','
    local -a raw_tokens=()
    read -r -a raw_tokens <<< "$raw_csv"
    local tok
    for tok in "${raw_tokens[@]+"${raw_tokens[@]}"}"; do
        tok="$(trim "$tok")"
        [[ -z "$tok" ]] && continue
        if [[ "$tok" == -* || "$tok" == :* ]]; then
            error "Invalid package specification '$tok' (leading '-' or ':' is not allowed)."
        fi
        _out+=("$tok")
    done
    [[ "${#_out[@]}" -eq 0 ]] && error "Action '${CONF[ACTION]}' requires at least one package name."
    return 0
}

# Check RPM ownership using shared REG_LIB_PY. In --dry-run mode, warn instead of aborting.
check_rpm_owned_pkgs() {
    local mode="$1"
    shift
    [[ "${CONF[FORCE]}" -eq 1 ]] && return 0
    command -v rpm &>/dev/null || return 0
    [[ "$#" -eq 0 ]] && return 0

    local pkg_paths
    pkg_paths="$(py_exec - "$mode" "$@" << PYEOF
${REG_LIB_PY}
import os, sys

mode = sys.argv[1]
pinned = {}
targets = set()
for raw in sys.argv[2:]:
    item = split_spec(raw, eval_markers=True)
    if item is None:
        continue
    key, kind, val, _name = item
    targets.add(key)
    if kind == "pin":
        pinned[key] = val

live, _ = load_live_dists()
for key in sorted(targets):
    if key not in live:
        continue
    ver, _url, dist = live[key]
    if mode == "restore" and key in pinned and ver == pinned[key]:
        continue
    dp = getattr(dist, "_path", None)
    if dp is not None and os.path.exists(str(dp)):
        print(f"{key}\t{os.path.abspath(str(dp))}")
PYEOF
)"
    [[ -z "$pkg_paths" ]] && return 0

    local -a owned=()
    local name dpath owner
    while IFS=$'\t' read -r name dpath; do
        [[ -z "$name" || -z "$dpath" ]] && continue
        if owner="$(rpm -qf --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$dpath" 2>/dev/null)" && [[ -n "$owner" ]]; then
            owned+=("  - ${name} (owned by ${owner})")
        fi
    done <<< "$pkg_paths"

    if [[ "${#owned[@]}" -gt 0 ]]; then
        if [[ "${CONF[DRY_RUN]}" -eq 1 ]]; then
            warn "[DRY-RUN] Would refuse to modify RPM-managed package(s) without --force:"
            printf '%s\n' "${owned[@]}" >&2
            return 0
        fi
        printf '[ERROR] Refusing to modify RPM-managed package(s) (pass --force to override):\n' >&2
        printf '%s\n' "${owned[@]}" >&2
        exit 2
    fi
}

run_post_pip_check() {
    log "Running post-operation dependency check (pip check)..."
    local out
    if ! out="$(py_exec -m pip check 2>&1)"; then
        warn "pip check reported dependency issue(s):"
        printf '%s\n' "$out" >&2
    fi
}

run_elf_audit() {
    if is_win_shell; then
        warn "--check-elf is Linux-only; skipping on Cygwin/MSYS2."
        return 0
    fi
    local checkiso="${CONF[TPL_SRC]%/}/pkg-checkiso.sh"
    [[ -f "$checkiso" ]] || error "Template verifier not found at $checkiso (override with --tpl-src=<dir>)."

    local elf_info platlib prefix platlibdir
    if ! elf_info="$(py_exec -c "import sys, sysconfig; print(f\"{sysconfig.get_path('platlib')}\t{sys.prefix}\t{sysconfig.get_config_var('PLATLIBDIR') or 'lib64'}\")" | tr -d '\r')"; then
        error "Failed to query platlib/prefix from ${CONF[PYTHON_BIN]} for ELF audit."
    fi
    IFS=$'\t' read -r platlib prefix platlibdir <<< "$elf_info"
    [[ -d "$platlib" ]] || error "platlib directory not found for ELF audit: ${platlib}"

    local srcbase="${CONF[SRCBASE]%/}"
    local -a cmd=(bash "$checkiso" --buildroot "$platlib" --srcbase "$srcbase")
    if [[ "$prefix" == "${srcbase}"/* && -d "${prefix}/${platlibdir}" ]]; then
        cmd+=(--libdir "${prefix}/${platlibdir}")
    fi
    log "Running ELF isolation audit (${checkiso}) on ${platlib}..."
    if ! "${cmd[@]}"; then
        error "ELF isolation audit failed (pkg-checkiso.sh reported violation(s))."
    fi
    log "ELF isolation audit passed."
}

# ----- 3. Argument Parsing & CLI Logic -----
usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Required:
  --action=<action>     Action to perform:
                          backup                     Freeze live env atomically to --registry
                          restore                    Install all packages from --registry
                          list                       Display --registry (text or json)
                          install:<pkgs>             Install comma-separated packages + sync
                          remove:<pkgs>              Uninstall comma-separated packages + sync
                          status:<pkgs>|all          Reconcile live env against --registry
                          diff:<other_registry>      Compare --registry vs <other_registry> (offline)
                          download:<wheel_dir>       Download wheels for --registry into <wheel_dir>
                          check                      Run 'pip check' (exit 1 on conflicts)

Options:
  --python=<path>       Path to Python binary (Default: \$PYTHON)
  --registry=<path>     Registry file path (Default: \$PYTHON_PKG_REGISTRY)
  --jq=<path>           Path to jq binary (Default: \$JQ or 'jq' in PATH)
  --format=<fmt>        Output format for list/status/diff: text (default), json
  --dry-run, --simulate Preview restore/install/remove without modifying env or registry
  --no-all              Omit --all from 'pip freeze' during backup
  --exclude=<pkgs>      Comma-separated packages to omit during backup
  --keep-backup         Save <registry>.bak before overwriting existing registry
  --find-links=<dir>    Local wheelhouse directory passed to pip --find-links
  --no-index            Disable PyPI index lookups (offline wheelhouse mode)
  --require-hashes      Pass --require-hashes to pip install/download
  --check-elf           (Linux) Audit platlib .so files via pkg-checkiso.sh after install/restore
  --tpl-src=<dir>       TEMPLATE/SOURCES directory (Default: \$XG_TPL_SRC)
  --srcbase=<dir>       Isolated library root for --check-elf (Default: \$XG_SRCBASE or /opt/lib)
  --force               Allow modifying RPM-managed packages (not recommended)
  --strict              Exit non-zero (1) when status/diff detects drift/differences
  --help                Display this help message
EOF
}

parse_args() {
    CONF[PYTHON_BIN]="$(normalize_path "${CONF[PYTHON_BIN]}")"
    CONF[JQ_BIN]="$(normalize_path "${CONF[JQ_BIN]}")"
    CONF[REGISTRY_FILE]="$(normalize_path "${CONF[REGISTRY_FILE]}")"
    CONF[TPL_SRC]="$(normalize_path "${CONF[TPL_SRC]}")"
    CONF[SRCBASE]="$(normalize_path "${CONF[SRCBASE]}")"

    if [[ $# -eq 0 ]]; then
        usage
        exit 0
    fi

    local arg
    for arg in "$@"; do
        case "$arg" in
            --help)               usage; exit 0 ;;
            --python=*)           CONF[PYTHON_BIN]="$(normalize_path "${arg#--python=}")" ;;
            --jq=*)               CONF[JQ_BIN]="$(normalize_path "${arg#--jq=}")" ;;
            --registry=*)         CONF[REGISTRY_FILE]="$(normalize_path "${arg#--registry=}")" ;;
            --format=*)           CONF[FORMAT]="${arg#--format=}" ;;
            --exclude=*)          CONF[EXCLUDE]="${arg#--exclude=}" ;;
            --find-links=*)       CONF[FIND_LINKS]="$(normalize_path "${arg#--find-links=}")" ;;
            --tpl-src=*)          CONF[TPL_SRC]="$(normalize_path "${arg#--tpl-src=}")" ;;
            --srcbase=*)          CONF[SRCBASE]="$(normalize_path "${arg#--srcbase=}")" ;;
            --dry-run|--simulate) CONF[DRY_RUN]=1 ;;
            --no-all)             CONF[BACKUP_ALL]=0 ;;
            --keep-backup)        CONF[KEEP_BACKUP]=1 ;;
            --no-index)           CONF[NO_INDEX]=1 ;;
            --require-hashes)     CONF[REQUIRE_HASHES]=1 ;;
            --check-elf)          CONF[CHECK_ELF]=1 ;;
            --force)              CONF[FORCE]=1 ;;
            --strict)             CONF[STRICT]=1 ;;
            --action=install:*)   CONF[ACTION]="install";  CONF[ACTION_ARG]="${arg#--action=install:}" ;;
            --action=remove:*)    CONF[ACTION]="remove";   CONF[ACTION_ARG]="${arg#--action=remove:}" ;;
            --action=status:*)    CONF[ACTION]="status";   CONF[ACTION_ARG]="${arg#--action=status:}" ;;
            --action=diff:*)      CONF[ACTION]="diff";     CONF[ACTION_ARG]="$(normalize_path "${arg#--action=diff:}")" ;;
            --action=download:*)  CONF[ACTION]="download"; CONF[ACTION_ARG]="$(normalize_path "${arg#--action=download:}")" ;;
            --action=*)           CONF[ACTION]="${arg#--action=}"; CONF[ACTION_ARG]="" ;;
            *)                    error "Unknown argument: $arg" ;;
        esac
    done

    [[ -z "${CONF[ACTION]}" ]] && error "--action is required (backup, restore, list, install, remove, status, diff, download, check)."

    case "${CONF[FORMAT]}" in
        text|json) ;;
        *) error "Unsupported format requested: ${CONF[FORMAT]} (expected: text or json)" ;;
    esac

    case "${CONF[ACTION]}" in
        backup|restore|list|install|remove|status|diff|download)
            [[ -z "${CONF[REGISTRY_FILE]}" ]] && error "Registry file not specified and \$PYTHON_PKG_REGISTRY is empty."
            ;;
        check) ;;
        *) error "Unrecognized action: ${CONF[ACTION]}" ;;
    esac

    case "${CONF[ACTION]}" in
        backup|restore|install|remove|status|download|check)
            [[ -z "${CONF[PYTHON_BIN]}" ]] && error "Python binary not specified and \$PYTHON is empty."
            ;;
        list|diff) ;;
    esac

    # Warn on misplaced flags.
    local act="${CONF[ACTION]}"
    [[ "${CONF[STRICT]}" -eq 1 && "$act" != "status" && "$act" != "diff" ]] && warn "--strict only applies to status/diff (ignored for '${act}')."
    [[ "${CONF[FORCE]}" -eq 1 && "$act" != "restore" && "$act" != "install" && "$act" != "remove" ]] && warn "--force only applies to restore/install/remove (ignored for '${act}')."
    [[ "${CONF[DRY_RUN]}" -eq 1 && "$act" != "restore" && "$act" != "install" && "$act" != "remove" ]] && warn "--dry-run only applies to restore/install/remove (ignored for '${act}')."
    [[ "${CONF[CHECK_ELF]}" -eq 1 && "$act" != "restore" && "$act" != "install" ]] && warn "--check-elf only applies to restore/install (ignored for '${act}')."
    [[ ( "${CONF[BACKUP_ALL]}" -eq 0 || -n "${CONF[EXCLUDE]}" || "${CONF[KEEP_BACKUP]}" -eq 1 ) && "$act" != "backup" && "$act" != "install" && "$act" != "remove" ]] && warn "--no-all/--exclude/--keep-backup only apply to backup/install/remove (ignored for '${act}')."
    [[ ( -n "${CONF[FIND_LINKS]}" || "${CONF[NO_INDEX]}" -eq 1 || "${CONF[REQUIRE_HASHES]}" -eq 1 ) && "$act" != "restore" && "$act" != "install" && "$act" != "download" ]] && warn "--find-links/--no-index/--require-hashes only apply to restore/install/download (ignored for '${act}')."

    if [[ "$act" == "install" || "$act" == "remove" || "$act" == "status" ]]; then
        [[ -z "${CONF[ACTION_ARG]}" ]] && error "Action '${act}' requires a package list (--action=${act}:pkg1,pkg2)."
        local trimmed_arg
        trimmed_arg="$(trim "${CONF[ACTION_ARG]}")"
        if [[ "$act" == "status" && "${trimmed_arg,,}" == "all" ]]; then
            CONF[ACTION_ARG]="all"
        else
            local -a _checked_pkgs=()
            parse_pkg_array _checked_pkgs "${CONF[ACTION_ARG]}"
        fi
    fi

    [[ "$act" == "diff" && -z "${CONF[ACTION_ARG]}" ]] && error "Action 'diff' requires a second registry file (--action=diff:<other_registry>)."
    [[ "$act" == "download" && -z "${CONF[ACTION_ARG]}" ]] && error "Action 'download' requires a target directory (--action=download:<wheel_dir>)."
    return 0
}

# ----- 4. Validation Layer (Read-Only) -----
validate_env() {
    case "${CONF[ACTION]}" in
        list|diff) ;;
        *)
            if [[ ! -x "${CONF[PYTHON_BIN]}" || -d "${CONF[PYTHON_BIN]}" ]]; then
                error "Python binary not found or not executable: ${CONF[PYTHON_BIN]}"
            fi
            if ! py_exec -m pip --version &>/dev/null; then
                error "The 'pip' module is not available for ${CONF[PYTHON_BIN]}"
            fi
            CONF[PY_PLATFORM]="$(py_exec -c "import sys; print(sys.platform)" | tr -d '\r')"
            ;;
    esac

    [[ -n "${CONF[FIND_LINKS]}" && ! -d "${CONF[FIND_LINKS]}" ]] && error "--find-links directory not found: ${CONF[FIND_LINKS]}"

    if [[ "${CONF[DRY_RUN]}" -eq 0 && ( "${CONF[ACTION]}" == "restore" || "${CONF[ACTION]}" == "install" || "${CONF[ACTION]}" == "remove" ) ]]; then
        log "Checking writability of Python library paths..."
        local lib_paths path
        lib_paths="$(py_exec -c "import sysconfig; s={sysconfig.get_path('purelib'), sysconfig.get_path('platlib')}; print('\n'.join(sorted(p for p in s if p)))" | tr -d '\r')"

        while IFS= read -r path; do
            [[ -z "$path" ]] && continue
            path="$(normalize_path "$path")"
            [[ ! -d "$path" ]] && error "Python library path does not exist: $path"
            [[ ! -w "$path" ]] && error "Python library path is not writable: $path. Check permissions before managing global packages."
            if [[ "$path" == /usr/* && "$path" != /usr/local/* && "${CONF[FORCE]}" -eq 0 ]]; then
                warn "Target library path '$path' is under /usr (OS-managed area); verify RPM safety."
            fi
        done <<< "$lib_paths"
    fi

    case "${CONF[ACTION]}" in
        backup|install|remove)
            if [[ "${CONF[DRY_RUN]}" -eq 0 || "${CONF[ACTION]}" == "backup" ]]; then
                check_dir_creatable_writable "$(dirname "${CONF[REGISTRY_FILE]}")" "Registry"
                [[ -e "${CONF[REGISTRY_FILE]}" && ! -w "${CONF[REGISTRY_FILE]}" ]] && error "Registry file is not writable: ${CONF[REGISTRY_FILE]}"
            fi
            ;;
        restore|list|status|diff|download)
            [[ ! -f "${CONF[REGISTRY_FILE]}" ]] && error "Registry file not found: ${CONF[REGISTRY_FILE]}"
            [[ ! -r "${CONF[REGISTRY_FILE]}" ]] && error "Registry file is not readable: ${CONF[REGISTRY_FILE]}"
            ;;
    esac

    if [[ "${CONF[ACTION]}" == "diff" ]]; then
        [[ ! -f "${CONF[ACTION_ARG]}" ]] && error "Comparison registry file not found: ${CONF[ACTION_ARG]}"
        [[ ! -r "${CONF[ACTION_ARG]}" ]] && error "Comparison registry file is not readable: ${CONF[ACTION_ARG]}"
    fi

    if [[ "${CONF[ACTION]}" == "download" ]]; then
        check_dir_creatable_writable "${CONF[ACTION_ARG]}" "Wheelhouse"
    fi

    if [[ "${CONF[ACTION]}" == "list" && "${CONF[FORMAT]}" == "json" ]]; then
        if ! command -v "${CONF[JQ_BIN]}" &>/dev/null && ! [[ -f "${CONF[JQ_BIN]}" && -x "${CONF[JQ_BIN]}" ]]; then
            error "JSON output format requires 'jq'. Please install it or use --format=text / --jq=<path>."
        fi
    fi
    return 0
}

# ----- 5. Action Handlers -----

backup_packages() {
    local reg_file="${CONF[REGISTRY_FILE]}"
    local reg_dir tmp_raw tmp_flt count
    reg_dir="$(dirname "$reg_file")"
    ensure_dir "$reg_dir" "Registry"
    log "Initiating backup for Python: ${CONF[PYTHON_BIN]}"
    log "Target Registry: $reg_file"

    local -a freeze_args=()
    [[ "${CONF[BACKUP_ALL]}" -eq 1 ]] && freeze_args+=("--all")

    tmp_raw="$(mktemp "${reg_dir}/.registry.XXXXXX")"
    register_tmp "$tmp_raw"
    if ! py_exec -m pip freeze "${freeze_args[@]}" | tr -d '\r' > "$tmp_raw"; then
        cleanup_tmp
        error "Failed to capture package state using pip freeze."
    fi

    if [[ -n "${CONF[EXCLUDE]}" ]]; then
        tmp_flt="$(mktemp "${reg_dir}/.registry.flt.XXXXXX")"
        register_tmp "$tmp_flt"
        local raw_for_py
        raw_for_py="$(to_py_path "$tmp_raw")"
        if ! py_exec - "$raw_for_py" "${CONF[EXCLUDE]}" > "$tmp_flt" << PYEOF
${REG_LIB_PY}
import sys

excluded = {norm(x) for x in sys.argv[2].split(",") if x.strip()}
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
    for raw in fh:
        item = split_spec(raw, eval_markers=False)
        if item is None:
            continue
        if item[0] in excluded:
            continue
        print(raw.rstrip("\r\n"))
PYEOF
        then
            cleanup_tmp
            error "Failed to filter excluded packages from freeze output."
        fi
        mv -f "$tmp_flt" "$tmp_raw"
    fi

    if [[ -f "$reg_file" ]]; then
        if [[ "${CONF[KEEP_BACKUP]}" -eq 1 ]]; then
            cp -p "$reg_file" "${reg_file}.bak"
            log "Saved previous registry backup -> ${reg_file}.bak"
        fi
        chmod --reference="$reg_file" "$tmp_raw" 2>/dev/null || chmod 0644 "$tmp_raw"
    else
        chmod 0644 "$tmp_raw"
    fi

    mv -f "$tmp_raw" "$reg_file"
    cleanup_tmp
    count="$(wc -l < "$reg_file" | tr -d '[:space:]')"
    log "Backup successful. Captured ${count} packages."
}

restore_packages() {
    log "Initiating restore for Python: ${CONF[PYTHON_BIN]}"
    log "Source Registry: ${CONF[REGISTRY_FILE]}"

    local cleaned
    cleaned="$(clean_registry_lines "${CONF[REGISTRY_FILE]}")"
    local -a req_names=()
    if [[ -n "$cleaned" ]]; then
        mapfile -t req_names <<< "$cleaned"
        check_rpm_owned_pkgs restore "${req_names[@]}"
    fi

    local -a pip_args=()
    build_pip_args pip_args
    [[ "${CONF[DRY_RUN]}" -eq 1 ]] && pip_args+=("--dry-run")

    local reg_for_py
    reg_for_py="$(to_py_path "${CONF[REGISTRY_FILE]}")"
    if py_exec -m pip install "${pip_args[@]}" -r "$reg_for_py"; then
        if [[ "${CONF[DRY_RUN]}" -eq 1 ]]; then
            log "Dry-run completed (no changes made)."
            return 0
        fi
        log "Restore process completed successfully."
        run_post_pip_check
        [[ "${CONF[CHECK_ELF]}" -eq 1 ]] && run_elf_audit
    else
        error "Pip installation failed during restore process."
    fi
}

download_wheelhouse() {
    local wheel_dir="${CONF[ACTION_ARG]}"
    ensure_dir "$wheel_dir" "Wheelhouse"
    local -a pip_args=()
    build_pip_args pip_args
    local reg_for_py dl_for_py
    reg_for_py="$(to_py_path "${CONF[REGISTRY_FILE]}")"
    dl_for_py="$(to_py_path "$wheel_dir")"
    log "Downloading wheels for ${CONF[REGISTRY_FILE]} -> ${wheel_dir}"
    if py_exec -m pip download "${pip_args[@]}" -r "$reg_for_py" -d "$dl_for_py"; then
        log "Wheelhouse download completed."
    else
        error "pip download failed."
    fi
}

check_packages() {
    log "Running dependency integrity check (pip check)..."
    if py_exec -m pip check; then
        log "All installed dependencies are consistent."
    else
        error "Dependency integrity check failed."
    fi
}

list_packages() {
    local data_file="${CONF[REGISTRY_FILE]}"

    if [[ "${CONF[FORMAT]}" == "text" ]]; then
        log "Listing packages from registry (Sorted):"
        clean_registry_lines "$data_file" | LC_ALL=C sort
    else
        # Check compound/range specifiers (including , and *) before plain single ==.
        # shellcheck disable=SC2016
        clean_registry_lines "$data_file" | LC_ALL=C sort | "${CONF[JQ_BIN]}" -R -n '
            [ inputs |
              (split(";")[0] | gsub("^[[:space:]]+|[[:space:]]+$"; "")) as $spec |
              if ($spec | test("^[^<>=!~\\s\\[]+(\\[[^\\]]*\\])?[[:space:]]*@")) then
                ($spec | split("@")) |
                {name: (.[0] | gsub("\\[.*$"; "") | gsub("[[:space:]]+$"; "")), version: "direct_url", source: (.[1:] | join("@") | gsub("^[[:space:]]+"; ""))}
              elif ($spec | test("^[^<>=!~\\s\\[]+(\\[[^\\]]*\\])?[[:space:]]*(===|>=|<=|~=|!=|>|<|==)")) then
                ($spec | capture("^(?<name>[^<>=!~\\s\\[]+)(?:\\[[^\\]]*\\])?[[:space:]]*(?<ver>(?:===|>=|<=|~=|!=|>|<|==).+)$")) as $m |
                ($m.ver | gsub("^[[:space:]]+"; "")) as $v |
                if ($v | startswith("===")) then
                  {name: $m.name, version: $v, source: "arbitrary_equality"}
                elif (($v | startswith("==")) and (($v | contains(",")) | not) and (($v | contains("*")) | not)) then
                  {name: $m.name, version: ($v[2:] | gsub("^[[:space:]]+"; "")), source: "pypi"}
                else
                  {name: $m.name, version: $v, source: "constraint"}
                end
              else
                {name: $spec, version: "unknown", source: "unknown"}
              end
            ]
        '
    fi
}

install_pkg_list() {
    local -a pkg_arr=()
    parse_pkg_array pkg_arr "${CONF[ACTION_ARG]}"
    check_rpm_owned_pkgs install "${pkg_arr[@]}"

    local -a pip_args=()
    build_pip_args pip_args
    [[ "${CONF[DRY_RUN]}" -eq 1 ]] && pip_args+=("--dry-run")

    log "Installing packages: ${pkg_arr[*]}"
    if py_exec -m pip install "${pip_args[@]}" -- "${pkg_arr[@]}"; then
        if [[ "${CONF[DRY_RUN]}" -eq 1 ]]; then
            log "Dry-run completed (no changes made; registry untouched)."
            return 0
        fi
        log "Installation successful. Refreshing registry..."
        backup_packages
        run_post_pip_check
        [[ "${CONF[CHECK_ELF]}" -eq 1 ]] && run_elf_audit
    else
        error "Failed to install packages: ${pkg_arr[*]}"
    fi
}

remove_pkg_list() {
    local -a pkg_arr=()
    parse_pkg_array pkg_arr "${CONF[ACTION_ARG]}"
    check_rpm_owned_pkgs remove "${pkg_arr[@]}"

    if [[ "${CONF[DRY_RUN]}" -eq 1 ]]; then
        log "[DRY-RUN] Would run: ${CONF[PYTHON_BIN]} -m pip uninstall -y -- ${pkg_arr[*]}"
        py_exec - "${pkg_arr[@]}" << PYEOF
${REG_LIB_PY}
import sys
live, _ = load_live_dists()
for raw in sys.argv[1:]:
    k = norm(raw)
    print(f"  - {raw}: {'would remove ' + live[k][0] if k in live else 'not installed'}")
PYEOF
        log "Dry-run completed (no changes made; registry untouched)."
        return 0
    fi

    log "Removing packages: ${pkg_arr[*]}"
    if py_exec -m pip uninstall -y -- "${pkg_arr[@]}"; then
        log "Removal successful. Refreshing registry..."
        backup_packages
        run_post_pip_check
    else
        error "Failed to remove packages: ${pkg_arr[*]}"
    fi
}

diff_registries() {
    local reg_a="${CONF[REGISTRY_FILE]}"
    local reg_b="${CONF[ACTION_ARG]}"
    local py_cmd=""
    if [[ -n "${CONF[PYTHON_BIN]}" && -x "${CONF[PYTHON_BIN]}" && ! -d "${CONF[PYTHON_BIN]}" ]]; then
        py_cmd="${CONF[PYTHON_BIN]}"
    elif command -v python3 &>/dev/null; then
        py_cmd="$(command -v python3)"
    elif command -v python &>/dev/null; then
        py_cmd="$(command -v python)"
    else
        error "Python interpreter required for diff (set --python or install python3)."
    fi

    local prev_platform="${CONF[PY_PLATFORM]}"
    CONF[PY_PLATFORM]="$(env -u PYTHONPATH -u PYTHONUSERBASE "$py_cmd" -s -c "import sys; print(sys.platform)" | tr -d '\r')"
    local a_for_py b_for_py
    a_for_py="$(to_py_path "$reg_a")"
    b_for_py="$(to_py_path "$reg_b")"
    CONF[PY_PLATFORM]="$prev_platform"

    [[ "${CONF[FORMAT]}" == "text" ]] && log "Comparing registries: ${reg_a} -> ${reg_b}"

    local rc=0
    env -u PYTHONPATH -u PYTHONUSERBASE "$py_cmd" -s - "$a_for_py" "$b_for_py" "$reg_a" "$reg_b" "${CONF[FORMAT]}" "${CONF[STRICT]}" << PYEOF || rc=$?
${REG_LIB_PY}
import json, sys

path_a, path_b, disp_a, disp_b, fmt, strict = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6] == "1"
a = parse_reg(path_a, eval_markers=False)
b = parse_reg(path_b, eval_markers=False)
diffs = []
summary = {"added": 0, "removed": 0, "changed": 0}
for pkg in sorted(set(a) | set(b)):
    va = format_spec_val(a[pkg][0], a[pkg][1]) if pkg in a else "N/A"
    vb = format_spec_val(b[pkg][0], b[pkg][1]) if pkg in b else "N/A"
    if va == vb:
        continue
    if pkg not in a:
        kind = "ADDED"
        summary["added"] += 1
    elif pkg not in b:
        kind = "REMOVED"
        summary["removed"] += 1
    else:
        kind = "CHANGED"
        summary["changed"] += 1
    diffs.append({"package": pkg, "from": va, "to": vb, "status": kind})

summary["total_diffs"] = len(diffs)
if fmt == "json":
    print(json.dumps({"from": disp_a, "to": disp_b, "summary": summary, "diffs": diffs}, indent=2))
else:
    if not diffs:
        print("Registries are identical (0 differences).")
    else:
        print(f"{'Package':<30} | {'From':<18} | {'To':<18} | {'Status':<10}")
        print(f"{'-'*30}-+-{'-'*18}-+-{'-'*18}-+-{'-'*10}")
        for d in diffs:
            print(f"{d['package']:<30} | {d['from']:<18} | {d['to']:<18} | {d['status']:<10}")

if strict and diffs:
    print(f"[ERROR] Diff failed in --strict mode ({len(diffs)} difference(s)).", file=sys.stderr)
    sys.exit(2)
PYEOF

    if [[ "$rc" -eq 2 ]]; then
        exit 1
    elif [[ "$rc" -ne 0 ]]; then
        error "Failed to compare registries."
    fi
}

status_pkg_list() {
    local data_file="${CONF[REGISTRY_FILE]}"
    local reg_for_py
    reg_for_py="$(to_py_path "$data_file")"
    [[ "${CONF[FORMAT]}" == "text" ]] && log "Reconciling Live environment with Registry: $data_file"

    local rc=0
    py_exec - "$reg_for_py" "$data_file" "${CONF[ACTION_ARG]}" "${CONF[STRICT]}" "${CONF[FORMAT]}" << PYEOF || rc=$?
${REG_LIB_PY}
import json, sys

reg_path, disp_path, pkg_list, strict_flag, fmt = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1", sys.argv[5]
live, warnings = load_live_dists()
reg = parse_reg(reg_path, eval_markers=True)

if fmt != "json":
    for w in warnings:
        print(w, file=sys.stderr)

if pkg_list.strip().lower() == "all":
    targets = sorted(set(live) | set(reg))
else:
    targets = [norm(t) for t in pkg_list.split(",") if t.strip()]

summary = {"total": len(targets), "match": 0, "mismatch": 0, "missing_live": 0, "untracked": 0, "constraint": 0, "drift": 0}
rows = []
for pkg in targets:
    live_entry = live.get(pkg)
    live_ver = live_entry[0] if live_entry else "N/A"
    live_url = live_entry[1] if live_entry else ""
    reg_entry = reg.get(pkg)
    reg_kind, reg_val = (reg_entry[0], reg_entry[1]) if reg_entry else ("none", "N/A")
    reg_disp = format_spec_val(reg_kind, reg_val) if reg_entry else "N/A"

    status = "MATCH"
    if live_entry is None and reg_entry is not None:
        status = "MISSING_LIVE"
        summary["missing_live"] += 1
        summary["drift"] += 1
    elif live_entry is not None and reg_entry is None:
        status = "UNTRACKED"
        summary["untracked"] += 1
        summary["drift"] += 1
    elif reg_kind == "bare":
        summary["match"] += 1
    elif reg_kind == "pin":
        if live_ver == reg_val:
            summary["match"] += 1
        else:
            status = "MISMATCH"
            summary["mismatch"] += 1
            summary["drift"] += 1
    elif reg_kind == "url":
        if live_url and live_url == reg_val:
            summary["match"] += 1
        else:
            status = "MISMATCH"
            summary["mismatch"] += 1
            summary["drift"] += 1
    elif reg_kind == "spec":
        if HAS_PACKAGING and _SpecifierSet is not None and _Version is not None:
            try:
                if _Version(live_ver) in _SpecifierSet(reg_val):
                    summary["match"] += 1
                else:
                    status = "MISMATCH"
                    summary["mismatch"] += 1
                    summary["drift"] += 1
            except (_InvalidVersion, ValueError):
                status = "CONSTRAINT"
                summary["constraint"] += 1
        else:
            status = "CONSTRAINT"
            summary["constraint"] += 1
    else:
        summary["match"] += 1

    rows.append({"package": pkg, "live_version": live_ver, "registry_version": reg_disp, "status": status})

if fmt == "json":
    print(json.dumps({"registry": disp_path, "summary": summary, "warnings": warnings, "packages": rows}, indent=2))
else:
    print(f"{'Package':<30} | {'Live Version':<18} | {'Registry Ver':<18} | {'Status':<12}")
    print(f"{'-'*30}-+-{'-'*18}-+-{'-'*18}-+-{'-'*12}")
    for r in rows:
        print(f"{r['package']:<30} | {r['live_version']:<18} | {r['registry_version']:<18} | {r['status']:<12}")

if strict_flag and summary["drift"] > 0:
    print(f"[ERROR] Reconciliation failed in --strict mode ({summary['drift']} drift item(s) detected).", file=sys.stderr)
    sys.exit(2)
PYEOF

    if [[ "$rc" -eq 2 ]]; then
        exit 1
    elif [[ "$rc" -ne 0 ]]; then
        error "Failed to query live package metadata from ${CONF[PYTHON_BIN]}"
    fi
}

# ----- 6. Orchestration & Main -----
main() {
    parse_args "$@"
    validate_env

    case "${CONF[ACTION]}" in
        backup)   backup_packages ;;
        restore)  restore_packages ;;
        list)     list_packages ;;
        install)  install_pkg_list ;;
        remove)   remove_pkg_list ;;
        status)   status_pkg_list ;;
        diff)     diff_registries ;;
        download) download_wheelhouse ;;
        check)    check_packages ;;
        *)        error "Unrecognized action: ${CONF[ACTION]}" ;;
    esac
}

main "$@"
