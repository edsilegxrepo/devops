#!/usr/bin/env bash
# ==============================================================================
# rebuild-stack.sh - Dependency-ordered rebuild & install script for *xg.spec
#
# Usage:
#   ./rebuild-stack.sh --dry-run                 # Show full plan without building
#   ./rebuild-stack.sh                           # Build & install all tiers
#   ./rebuild-stack.sh --scope libs              # C/C++ isolated libs + py-core + apps (self-contained)
#   ./rebuild-stack.sh --scope php               # Only PHP core + extensions (both OS php and isolated php-cs)
#   ./rebuild-stack.sh --scope perl              # Only perl-cs + Perl modules (both OS perl and isolated perl-cs) + mod_perl
#   ./rebuild-stack.sh --scope python            # Full Python ecosystem in order (py-core + all bindings + daemons + mod_wsgi)
#   ./rebuild-stack.sh --py-targets "3.13:0"     # Override Python VER:ISO target list (default: "3.13:0 3.15:1")
#   ./rebuild-stack.sh --all-python              # Expand Python targets to all 6 (3.13/3.14/3.15 × OS/isolated)
#   ./rebuild-stack.sh --scope modified          # Only specs updated for brotli/snappy/zstd/curl/IM
#   ./rebuild-stack.sh --from curl-xg.spec       # Resume from a specific spec
#   ./rebuild-stack.sh --only jpegxl-xg.spec     # Build & install a single spec
#   ./rebuild-stack.sh --no-install              # Build only (skip sudo rpm -Uvh)
#   ./rebuild-stack.sh --no-check                # Skip post-install integrity check (default: ON)
#   ./rebuild-stack.sh --check-fail-on medium    # Override integrity check severity threshold (default: high)
#   ./rebuild-stack.sh --list                    # Print ordered steps and exit
#
# Notes:
#   - Logs per-spec output to ${LOG_DIR:-/tmp/xg-rebuild-logs}.
#   - Uses timestamp markers to install ONLY the RPMs produced by each step.
#   - C/C++ shared library specs are mandatory isolated (no %bcond_with isolated)
#     and build natively via rpmbuild -ba (<name>-cs-*.src.rpm + RPMs).
#   - Dual-mode language ecosystems (PHP specs with %bcond_with isolated)
#     build OS (--without isolated, -ba -> single non-cs .src.rpm) and isolated
#     (--with isolated, -bb -> -cs binary RPMs only). Perl modules are mandatory
#     isolated and build natively via -ba.
#   - Handles the mongo-c-driver <-> libmongocrypt circular dependency in 3 steps.
#   - Handles the openldap-cs <-> cyrus-sasl-cs-ldap circular dependency in 3 steps.
#   - Handles the ImageMagick-cs DT_RPATH check-time shadowing false positive when
#     an older ImageMagick-cs-libs is already installed, then verifies Magick.so
#     via ldd immediately after installation.
#   - Runs build_integrity_checks.py --module <srpm> after each install by default
#     (disable with --no-check; skips *-boot and OS --without isolated PHP passes).
#   - Foundation /opt/lib specs without *xg.spec in SPECS/ (libxml2-cs) are
#     assumed to be already installed.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SPEC_DIR="${SPEC_DIR:-/usr/src/redhat/SPECS}"
RPM_TOPDIR="${RPM_TOPDIR:-$(rpm --eval '%{_rpmdir}')}"
LOG_DIR="${LOG_DIR:-/tmp/xg-rebuild-logs}"
CHECK_TOOL="${CHECK_TOOL:-${SCRIPT_DIR}/../control/build_integrity_checks.py}"
CHECK_FAIL_ON="${CHECK_FAIL_ON:-high}"

DRY_RUN=0
DO_INSTALL=1
DO_CHECK=1
LIST_ONLY=0
ALL_PYTHON=0
PY_TARGETS="${PY_TARGETS:-3.13:0 3.15:1}"
SCOPE="all"
START_FROM=""
ONLY_SPEC=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)       DRY_RUN=1; shift ;;
    --no-install)    DO_INSTALL=0; shift ;;
    --check)         DO_CHECK=1; shift ;;
    --no-check)      DO_CHECK=0; shift ;;
    --check-fail-on) CHECK_FAIL_ON="${2:?Missing value for --check-fail-on}"; shift 2 ;;
    --list)          LIST_ONLY=1; shift ;;
    --all-python)    ALL_PYTHON=1; shift ;;
    --py-targets)    PY_TARGETS="${2:?Missing value for --py-targets}"; shift 2 ;;
    --scope)         SCOPE="${2:?Missing value for --scope}"; shift 2 ;;
    --from)          START_FROM="${2:?Missing value for --from}"; shift 2 ;;
    --only)          ONLY_SPEC="${2:?Missing value for --only}"; shift 2 ;;
    -h|--help)
      sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

case "$CHECK_FAIL_ON" in
  critical|high|medium|low|none) ;;
  *)
    echo "ERROR: Invalid --check-fail-on '$CHECK_FAIL_ON' (expected: critical|high|medium|low|none)" >&2
    exit 2
    ;;
esac

case "$SCOPE" in
  all|libs|php|perl|python|modified) ;;
  *)
    echo "ERROR: Invalid --scope '$SCOPE' (expected: all|libs|php|perl|python|modified)" >&2
    exit 2
    ;;
esac

if [[ "$ALL_PYTHON" -eq 1 ]]; then
  PY_TARGETS="3.13:0 3.13:1 3.14:0 3.14:1 3.15:0 3.15:1"
fi

py_full_version() {
  case "$1" in
    3.13) echo "3.13.18" ;;
    3.14) echo "3.14.11" ;;
    3.15) echo "3.15.3" ;;
    *)
      echo "ERROR: Unsupported Python version '$1' in --py-targets (expected: 3.13|3.14|3.15)" >&2
      exit 2
      ;;
  esac
}

read -r -a PY_TARGET_LIST <<< "$PY_TARGETS"
if [[ "${#PY_TARGET_LIST[@]}" -eq 0 ]]; then
  echo "ERROR: --py-targets must not be empty" >&2
  exit 2
fi
for _pt in "${PY_TARGET_LIST[@]}"; do
  _pv="${_pt%%:*}"
  _pi="${_pt##*:}"
  [[ "$_pi" == "$_pv" ]] && _pi="0"
  py_full_version "$_pv" >/dev/null
  if [[ "$_pi" != "0" && "$_pi" != "1" ]]; then
    echo "ERROR: Invalid isolation flag '$_pi' in --py-targets entry '$_pt' (expected 0 or 1)" >&2
    exit 2
  fi
done
PY_SINGLE_VER="${PY_TARGET_LIST[0]%%:*}"
PY_SINGLE_ISO="${PY_TARGET_LIST[0]##*:}"
[[ "$PY_SINGLE_ISO" == "$PY_SINGLE_VER" ]] && PY_SINGLE_ISO="0"

is_py_multi_spec() {
  case "$1" in
    libcomps-xg.spec|libxslt-xg.spec|libtalloc-xg.spec|libtdb-xg.spec|libtevent-xg.spec|createrepo_c-xg.spec|uwsgi-xg.spec|unit-xg.spec)
      return 0 ;;
    *) return 1 ;;
  esac
}

is_py_single_spec() {
  case "$1" in
    freeradius-xg.spec|mod_wsgi.spec) return 0 ;;
    *) return 1 ;;
  esac
}

is_py_pkg_spec() {
  case "$1" in
    python-packaging-xg.spec|python-wheel-xg.spec|python-setuptools-xg.spec|Cython-xg.spec|python-markupsafe-xg.spec|\
    python-multidict-xg.spec|python-psutil-xg.spec|python-pycparser-xg.spec|\
    python-cffi-xg.spec|python-pynacl-xg.spec|python-cryptography-vectors-xg.spec|\
    python-cryptography-xg.spec|python-gunicorn-xg.spec|\
    pybind11-xg.spec|pyOpenSSL-xg.spec|python-bcrypt-xg.spec|python-bracex-xg.spec|\
    python-chardet-xg.spec|python-charset-normalizer-xg.spec|python-docutils-xg.spec|\
    python-humanize-xg.spec|python-idna-xg.spec|python-invoke-xg.spec|python-jinja2-xg.spec|\
    python-jmespath-xg.spec|python-netaddr-xg.spec|python-pygments-xg.spec|python-pyvmomi-xg.spec|\
    python-resolvelib-xg.spec|python-smmap-xg.spec|python-spnego-xg.spec|python-straight-plugin-xg.spec|\
    python-urllib3-xg.spec|python-wcwidth-xg.spec|python-xmltodict-xg.spec|pytz-xg.spec|\
    pyparsing-xg.spec|python-argcomplete-xg.spec|python-certifi-xg.spec|python-click-xg.spec|\
    python-defusedxml-xg.spec|python-funcsigs-xg.spec|python-genshi-xg.spec|python-llfuse-xg.spec|\
    python-mdurl-xg.spec|python-markdown-it-py-xg.spec|python-msgpack-xg.spec|python-pkgconfig-xg.spec|\
    python-ply-xg.spec|python-pyasn1-xg.spec|python-pysocks-xg.spec|python-simplejson-xg.spec|\
    python-six-xg.spec|python-typing-extensions-xg.spec|\
    python-paramiko-xg.spec|python-pyrad-xg.spec|python-blessed-xg.spec|python-requests-xg.spec|\
    python-rich-xg.spec|python-requests_ntlm-xg.spec|python-requests-toolbelt-xg.spec|python-winrm-xg.spec|\
    pyodbc-xg.spec|python-attrs-xg.spec|python-CommonMark-xg.spec|python-configobj-xg.spec|\
    python-dateutil-xg.spec|python-dns-xg.spec|python-docopt-xg.spec|python-jwt-xg.spec|\
    python-keyring-xg.spec|python-lxml-xg.spec|PyYAML-xg.spec|python-ntlm-auth-xg.spec|python-paste-xg.spec|\
    python-pillow-xg.spec|python-pycryptodomex-xg.spec|python-pycurl-xg.spec|python-regex-xg.spec|\
    python-setproctitle-xg.spec|python-sqlalchemy-xg.spec|python-tqdm-xg.spec|python-zipp-xg.spec|\
    python-aiohttp-xg.spec|python-botocore-xg.spec|python-cli-helpers-xg.spec|python-etcd-xg.spec|\
    python-pendulum-xg.spec|python-boto3-xg.spec|\
    python-jinxed-xg.spec|python-tzdata-xg.spec|\
    python-jeepney-xg.spec|python-SecretStorage-xg.spec|python-more-itertools-xg.spec|python-jaraco-classes-xg.spec|\
    python-jaraco-context-xg.spec|python-jaraco-functools-xg.spec|\
    python-aiohappyeyeballs-xg.spec|python-frozenlist-xg.spec|python-aiosignal-xg.spec|\
    python-propcache-xg.spec|python-yarl-xg.spec|python-tabulate-xg.spec|\
    python-s3transfer-xg.spec|\
    mariadb-connector-python-xg.spec|mysql-connector-python-xg.spec|python-PyMySQL-xg.spec|\
    python-oracledb-xg.spec|python-pymssql-xg.spec|PyGreSQL-xg.spec|\
    python-psycopg2-xg.spec|python-psycopg3-xg.spec|python-apsw-xg.spec|\
    python-lmdb-xg.spec|python-pymongo-xg.spec|python-sqlparse-xg.spec|python-pgspecial-xg.spec|\
    python-mongoengine-xg.spec|python-hdbcli-xg.spec|\
    python-greenlet-xg.spec|python-ujson-xg.spec|python-zstandard-xg.spec|\
    python-pycares-xg.spec|python-aiodns-xg.spec|python-maxminddb-xg.spec|\
    python-geoip2-xg.spec|python-mysqlclient-xg.spec|python-xmlsec-xg.spec|\
    python-decorator-xg.spec|python-gssapi-xg.spec|python-requests-gssapi-xg.spec|\
    python-pikepdf-xg.spec|python-img2pdf-xg.spec|\
    python-annotated-types-xg.spec|python-typing-inspection-xg.spec|\
    python-pydantic-core-xg.spec|python-pydantic-xg.spec|\
    python-tomlkit-xg.spec|python-mssql-python-rs-xg.spec|\
    python-mssql-python-odbc-xg.spec|python-mssql-python-xg.spec|\
    python-protobuf-xg.spec|python-snowflake-connector-python-xg.spec|\
    python-snowflake-core-xg.spec|python-snowflake-xg.spec|\
    python-thrift-xg.spec|numpy-xg.spec|python-pandas-xg.spec|\
    python-pyarrow-xg.spec|python-lz4-xg.spec|python-oauthlib-xg.spec|\
    python-et_xmlfile-xg.spec|python-openpyxl-xg.spec|python-pybreaker-xg.spec|\
    python-krb5-xg.spec|python-requests-kerberos-xg.spec|\
    python-clang-xg.spec|python-pygit2-xg.spec|python-pip-xg.spec|\
    python-databricks-sql-connector-xg.spec)
      return 0 ;;
    *) return 1 ;;
  esac
}

is_python_spec() {
  [[ "$1" == "python-xg.spec" ]] || is_py_multi_spec "$1" || is_py_single_spec "$1" || is_py_pkg_spec "$1"
}

check_py_devel_prereqs() {
  local spec="$1" _t _pv _pi _pkg _missing=()
  local -a _reqs=()
  if is_py_multi_spec "$spec" || is_py_pkg_spec "$spec"; then
    _reqs=("${PY_TARGET_LIST[@]}")
  elif is_py_single_spec "$spec"; then
    _reqs=("${PY_SINGLE_VER}:${PY_SINGLE_ISO}")
  else
    return 0
  fi
  for _t in "${_reqs[@]}"; do
    _pv="${_t%%:*}"
    _pi="${_t##*:}"
    [[ "$_pi" == "$_pv" ]] && _pi="0"
    if [[ "$_pi" == "1" ]]; then
      _pkg="python${_pv//./}-cs-devel"
    else
      _pkg="python${_pv//./}-devel"
    fi
    if ! rpm -q "$_pkg" >/dev/null 2>&1; then
      _missing+=("$_pkg")
    fi
  done
  if (( ${#_missing[@]} > 0 )); then
    echo "ERROR: Missing required ${_missing[*]} for $spec" >&2
    echo "       Build & install first: $0 --only python-xg.spec --py-targets \"${PY_TARGETS}\"" >&2
    exit 1
  fi
}

# Step format: "<tier>|<spec>|<extra rpmbuild args>|<install glob filter>"
# If <extra rpmbuild args> is empty, --with isolated is added automatically for
# specs containing `%bcond_with isolated`.
STEPS=(
  # --- Tier 0: Base isolated libs (no internal *xg.spec deps) ---
  "tier0|re2c-xg.spec||"
  "tier0|ninja-build-xg.spec||"
  "tier0|zlib-ng-xg.spec||"
  "tier0|abseil-cpp-xg.spec||"
  "tier0|gflags-xg.spec||"
  "tier0|utf8proc-xg.spec||"
  "tier0|simdjson-xg.spec||"
  "tier0|rapidjson-xg.spec||"
  "tier0|xsimd-xg.spec||"
  "tier0|lua-xg.spec||"
  "tier0|libxcrypt-xg.spec||"
  "tier0|libmd-xg.spec||"
  "tier0|libbsd-xg.spec||"
  "tier0|libcbor-xg.spec||"
  "tier0|libsigsegv-xg.spec||"
  "tier0|libthreadar-xg.spec||"
  "tier0|libnl3-xg.spec||"
  "tier0|attr-xg.spec||"
  "tier0|argon2-xg.spec||"
  "tier0|rhash-xg.spec||"
  "tier0|libuv-xg.spec||"
  "tier0|librsync-xg.spec||"
  "tier0|gdbm-xg.spec||"
  "tier0|openpgm-xg.spec||"
  "tier0|openssl-cs-xg.spec||"
  "tier0|expat-xg.spec||"
  "tier0|aws-lc-xg.spec||"
  "tier0|apr-cs-xg.spec||"
  # --- brotli bootstrap (python bindings need py-core; freetype needs brotli-cs-devel) ---
  "brotli-boot|brotli-xg.spec|--without python|"
  "tier0|snappy-xg.spec||"
  "tier0|zstd-xg.spec||"
  "tier0|xz-xg.spec||"
  "tier0|lz4-xg.spec||"
  "tier0|bzip2-xg.spec||"
  "tier0|lzo-xg.spec||"
  "tier0|lzlib-xg.spec||"
  "tier0|lzip-xg.spec||"
  "tier0|libyaml-xg.spec||"
  "tier0|xcb-proto-xg.spec||"
  "tier0|libxcb-xg.spec||"
  "tier0|highway-xg.spec||"
  "tier0|jbigkit-xg.spec||"
  "tier0|libjpeg-turbo-xg.spec||"
  "tier0|libpng-xg.spec||"
  "tier0|libsodium-xg.spec||"
  "tier0|libvpx-xg.spec||"
  "tier0|nghttp3-xg.spec||"
  "tier0|pcre2-xg.spec||"
  "tier0|mimalloc-xg.spec||"
  "tier0|jemalloc-xg.spec||"
  "tier0|quickjs-ng-xg.spec||"
  "tier0|perl-xg.spec||"
  "tier0|rpm-sequoia-xg.spec||"
  "tier0|libde265-xg.spec||"
  "tier0|svt-av1-xg.spec||"
  "tier0|icu-xg.spec||"
  "tier0|rust-rav1e-xg.spec||"
  "tier0|liblerc-xg.spec||"
  "tier0|libunistring-xg.spec||"
  "tier0|gmp-xg.spec||"
  "tier0|liburing-xg.spec||"
  "tier0|numactl-xg.spec||"
  "tier0|x265-xg.spec||"
  "tier0|libtommath-xg.spec||"
  "tier0|ocilib-xg.spec||"
  "tier0|odpi-xg.spec||"
  "tier0|graphite2-xg.spec||"
  "tier0|libffi-xg.spec||"
  "tier0|npth-xg.spec||"
  "tier0|libgpg-error-xg.spec||"
  "tier0|uriparser-xg.spec||"
  "tier0|lizard-xg.spec||"
  "tier0|llhttp-xg.spec||"
  "tier0|jansson-xg.spec||"
  "tier0|libmaxminddb-xg.spec||"
  "tier0|libimagequant-xg.spec||"
  "tier0|blake3-xg.spec||"
  "tier0|libb2-xg.spec||"
  "tier0|lmdb-xg.spec||"
  "tier0|xxhash-xg.spec||"
  "tier0|c-ares-xg.spec||"
  "tier0|libtool-xg.spec||"
  "tier0|libntlm-xg.spec||"
  "tier0|json-c-xg.spec||"
  "tier0|jsoncpp-xg.spec||"
  "tier0|giflib-xg.spec||"
  "tier0|freeglut-xg.spec||"
  "tier0|fmt-xg.spec||"
  # --- zxing-cpp bootstrap (python bindings need pybind11 from py-apps; mupdf needs zxing-cpp-cs-devel) ---
  "zxing-cpp-boot|zxing-cpp-xg.spec|--without python|"
  "tier0|cjson-xg.spec||"
  "tier0|sexpp-xg.spec||"

  # --- Tier 1: First-layer libs ---
  "tier1|unixODBC-xg.spec||"
  "tier1|file-xg.spec||"
  "tier1|freetype-xg.spec||"
  "tier1|libassuan-xg.spec||"
  "tier1|sqlite-xg.spec||"

  # --- Python core (must precede libcomps, libxslt, talloc..ldb, createrepo_c, unit, uwsgi) ---
  # (default: 3.13.18 OS + 3.15.3 isolated; --all-python: all 6)
  "py-core|python-xg.spec||"
  "py-core|python-packaging-xg.spec||"
  "py-core|python-wheel-xg.spec||"
  "py-core|python-setuptools-xg.spec||"
  "py-core|python-pip-xg.spec|pyver=3.13 --without isolated||-ba"
  "py-core|Cython-xg.spec||"
  "py-core|python-clang-xg.spec||"
  "tier1|brotli-xg.spec||"
  "tier1|gumbo-parser-xg.spec||"

  "tier1|meson-xg.spec||"
  "tier1|fribidi-xg.spec||"
  "tier1|vmaf-xg.spec||"
  "tier1|fuse3-xg.spec||"
  "tier1|e2fsprogs-xg.spec||"
  "tier1|krb5-cs-xg.spec||"
  "tier1|acl-xg.spec||"
  "tier1|pixman-xg.spec||"
  "tier1|elfutils-xg.spec||"
  "tier1|glib2-xg.spec||"
  "tier1|libcomps-xg.spec||"
  "tier1|libksba-xg.spec||"
  "tier1|libfido2-xg.spec||"
  "tier1|cjose-cs-xg.spec||"
  "tier1|p11-kit-xg.spec||"
  "tier1|hiredis-xg.spec||"
  "tier1|ccache-xg.spec||"
  "tier1|dav1d-xg.spec||"
  "tier1|jbig2dec-xg.spec||"
  "tier1|libarchive-xg.spec||"
  "tier1|tokyocabinet-xg.spec||"
  "tier1|qdbm-xg.spec||"
  "tier1|libevent-xg.spec||"
  # --- OpenLDAP cycle bootstrap (openldap-cs <-> cyrus-sasl-cs-ldap; before curl/gnupg2/libldb/libpq/apr-util) ---
  "openldap-boot|openldap-xg.spec|--without sasl|openldap-cs-*"
  "tier1|libssh2-xg.spec||"
  "tier1|libwebp-xg.spec||"
  "tier1|libzip-xg.spec||"
  "tier1|libgcrypt-xg.spec||"
  "tier1|libtomcrypt-xg.spec||"
  "tier1|nettle-xg.spec||"
  "tier1|libultrahdr-xg.spec||"
  "tier1|ngtcp2-xg.spec||"
  "tier1|freetds-xg.spec||"
  "tier1|net-snmp-xg.spec||"
  "tier1|njs-xg.spec||"
  "tier1|uw-imap-xg.spec||"
  "tier1|libidn2-xg.spec||"
  "tier1|libunwind-xg.spec||"
  "tier1|zeromq-xg.spec||"
  "tier1|botan3-xg.spec||"
  "tier1|xmlsec1-xg.spec||"
  "tier1|qpdf-xg.spec||"
  "tier1|protobuf-xg.spec||"
  "tier1|protobuf-c-xg.spec||"
  "tier1|glog-xg.spec||"
  "tier1|re2-xg.spec||"
  "tier1|grpc-xg.spec||"
  # --- boost bootstrap (python/numpy bindings need numpy-xg.spec from py-apps) ---
  "boost-boot|boost-xg.spec|--without python|"

  # --- Tier 2: Font/text, memcached, tiff, nghttp2, rpm ---
  "tier2|libxslt-xg.spec||"
  "tier2|libssh-xg.spec||"
  "tier2|gperftools-xg.spec||"
  "tier2|libpsl-xg.spec||"
  "tier2|enchant2-xg.spec||"
  "tier2|fontconfig-xg.spec||"
  "tier2|harfbuzz-xg.spec||"
  "tier2|liblqr-1-xg.spec||"
  "tier2|libtiff-xg.spec||"
  "tier2|nghttp2-xg.spec||"
  "tier2|rpm-xg.spec||"
  "tier2|softhsm-xg.spec||"
  "tier2|gnutls-xg.spec||"
  "tier2|libsecret-xg.spec||"
  "tier2|nss-xg.spec||"
  "tier2|gsasl-xg.spec||"
  "tier2|pinentry-xg.spec||"
  "tier2|rnp-xg.spec||"
  "tier2|lasso-xg.spec||"

  # --- Tier 3: Cairo, curl-cs, lcms2, libraqm, openjph ---
  "tier3|cairo-xg.spec||"
  "tier3|curl-xg.spec||"
  "tier3|cmake-xg.spec||"
  "tier3|lcms2-xg.spec||"
  "tier3|libraqm-xg.spec||"
  "tier3|openjph-xg.spec||"
  "tier3|libmicrohttpd-xg.spec||"
  "tier3|libwebsockets-xg.spec||"
  "tier3|gnupg2-xg.spec||"
  "tier3|gpgme-xg.spec||"
  "tier3|libtalloc-xg.spec||"
  "tier3|libtdb-xg.spec||"
  "tier3|libtevent-xg.spec||"

  # --- Tier 4: jpegxl, libgit2, libpq, apr-util, cyrus-sasl, memcached, openjpeg2, pango, zchunk ---
  "tier4|jpegxl-xg.spec||"
  "tier4|libpq-xg.spec||"
  "tier4|postgresql-odbc-xg.spec||"
  "tier4|mariadb-connector-c-cs-xg.spec||"
  "tier4|apr-util-cs-xg.spec||"
  "tier4|libjwt-xg.spec||"
  "tier4|cyrus-sasl-cs-xg.spec||"
  "tier4|openldap-xg.spec||"
  "tier4|mysql-xg.spec||"
  "tier4|librabbitmq-xg.spec||"
  "tier4|libgit2-xg.spec||"
  "tier4|memcached-xg.spec||"
  "tier4|libmemcached-xg.spec||"

  # --- MongoDB cycle bootstrap (mongo-c-driver <-> libmongocrypt) ---
  "mongo-boot|mongo-c-driver-xg.spec|--with isolated --without crypto|libbson-cs*"
  "mongo|libmongocrypt-xg.spec|--with isolated|"
  "mongo|mongo-c-driver-xg.spec|--with isolated|"

  "tier4|openjpeg2-xg.spec||"
  "tier4|thrift-xg.spec||"
  "tier4|pango-xg.spec||"
  "tier4|librdkafka-xg.spec||"
  "tier4|zchunk-xg.spec||"
  "tier4|mosquitto-xg.spec||"
  "tier4|gearmand-xg.spec||"

  # --- Tier 5: aom, ghostscript, gnutls, librsvg2, rrdtool, leptonica, tesseract ---
  "tier5|aom-xg.spec||"
  "tier5|leptonica-xg.spec||"
  "tier5|tesseract-xg.spec||"
  "tier5|liborc-xg.spec||"
  "tier5|libarrow-xg.spec||"
  "tier5|ghostscript-xg.spec||"
  "tier5|librsvg2-xg.spec||"
  "tier5|rrdtool-xg.spec||"

  # --- Tier 6: libavif, libheif ---
  "tier6|libavif-xg.spec||"
  "tier6|libheif-xg.spec||"

  # --- Tier 7: gd ---
  "tier7|gd-xg.spec||"

  # --- Tier 8: graphviz, libwmf ---
  "tier8|graphviz-xg.spec||"
  "tier8|libwmf-xg.spec||"

  # --- Tier 9: ImageMagick7 (special RPATH check handling below) ---
  "tier9|ImageMagick7-xg.spec||"

  # --- Apps / Misc ---
  "apps|createrepo_c-xg.spec||"
  "apps|apt-xg.spec||"
  "apps|lintian-xg.spec||"
  "apps|poppler-data-xg.spec||"
  "apps|poppler-xg.spec||"
  "apps|mupdf-xg.spec||"
  "apps|pngquant-xg.spec||"
  "apps|haproxy-xg.spec||"
  "apps|keepalived-xg.spec||"
  "apps|freeradius-xg.spec||"
  "apps|redis-xg.spec||"
  "apps|proxysql-xg.spec||"
  "apps|postgresql-xg.spec||"
  "apps|pg_back-xg.spec||"
  "apps|pgbouncer-xg.spec||"
  "apps|pgcenter-xg.spec||"
  "apps|pgmetrics-xg.spec||"
  "apps|sling-cli-xg.spec||"
  "apps|libduckdb-static-xg.spec||"
  "apps|usql-xg.spec||"
  "apps|pgpdump-xg.spec||"
  "apps|sequoia-xg.spec||"
  "apps|docker-compose-xg.spec||"
  "apps|dtop-xg.spec||"
  "apps|gcsfuse-xg.spec||"
  "apps|glauth-xg.spec||"
  "apps|minisign-xg.spec||"
  "apps|broot-xg.spec||"
  "apps|kaf-xg.spec||"
  "apps|nginx-xg.spec||"
  "apps|git-xg.spec||"
  "apps|mutt-xg.spec||"
  "apps|uasm-xg.spec||"
  "apps|7zip-xg.spec||"
  "apps|go-shareenum-xg.spec||"
  "apps|hashgen-xg.spec||"
  "apps|ugrep-xg.spec||"
  "apps|pdfgrep-xg.spec||"
  "apps|winrm-cli-xg.spec||"
  "apps|lzip-tools-xg.spec||"
  "apps|tmux-xg.spec||"
  "apps|tomcat-native-xg.spec||"
  "apps|blake2-xg.spec||"
  "apps|perl-BSD-Resource-xg.spec||"
  "apps|perl-Linux-Pid-xg.spec||"
  "apps|httpd-xg.spec||"
  "apps|liboauth2-xg.spec||"
  "apps|mod_auth_mellon-xg.spec||"
  "apps|mod_auth_openidc-xg.spec||"
  "apps|mod_qos-xg.spec||"
  "apps|mod_perl-xg.spec||"
  "apps|perl-Image-ExifTool-xg.spec||"

  # --- Python Apache module (needs httpd-xg.spec from apps and py-core above) ---
  "py-apps|mod_wsgi.spec||"

  # --- Dedicated Python packages (expanded over PY_TARGETS in bootstrap order) ---
  "py-apps|python-markupsafe-xg.spec||"
  "py-apps|python-multidict-xg.spec||"
  "py-apps|python-psutil-xg.spec||"
  "py-apps|python-pycparser-xg.spec||"
  "py-apps|python-cffi-xg.spec||"
  "py-apps|qpid-proton-xg.spec||"
  "py-apps|python-pygit2-xg.spec||"
  "py-apps|python-pynacl-xg.spec||"
  "py-apps|python-cryptography-vectors-xg.spec||"
  "py-apps|python-cryptography-xg.spec||"
  "py-apps|python-gunicorn-xg.spec||"
  "py-apps|pybind11-xg.spec||"
  "py-apps|zxing-cpp-xg.spec||"
  "py-apps|pyOpenSSL-xg.spec||"
  "py-apps|python-bcrypt-xg.spec||"
  "py-apps|python-bracex-xg.spec||"
  "py-apps|python-chardet-xg.spec||"
  "py-apps|python-charset-normalizer-xg.spec||"
  "py-apps|python-docutils-xg.spec||"
  "py-apps|python-humanize-xg.spec||"
  "py-apps|python-idna-xg.spec||"
  "py-apps|python-invoke-xg.spec||"
  "py-apps|python-jinja2-xg.spec||"
  "py-apps|python-jmespath-xg.spec||"
  "py-apps|python-netaddr-xg.spec||"
  "py-apps|python-pygments-xg.spec||"
  "py-apps|python-pyvmomi-xg.spec||"
  "py-apps|python-resolvelib-xg.spec||"
  "py-apps|python-smmap-xg.spec||"
  "py-apps|python-decorator-xg.spec||"
  "py-apps|python-gssapi-xg.spec||"
  "py-apps|python-krb5-xg.spec||"
  "py-apps|python-spnego-xg.spec||"
  "py-apps|python-straight-plugin-xg.spec||"
  "py-apps|python-urllib3-xg.spec||"
  "py-apps|python-wcwidth-xg.spec||"
  "py-apps|python-xmltodict-xg.spec||"
  "py-apps|pytz-xg.spec||"
  "py-apps|pyparsing-xg.spec||"
  "py-apps|python-argcomplete-xg.spec||"
  "py-apps|python-certifi-xg.spec||"
  "py-apps|python-click-xg.spec||"
  "py-apps|python-defusedxml-xg.spec||"
  "py-apps|python-funcsigs-xg.spec||"
  "py-apps|python-genshi-xg.spec||"
  "py-apps|python-llfuse-xg.spec||"
  "py-apps|python-mdurl-xg.spec||"
  "py-apps|python-markdown-it-py-xg.spec||"
  "py-apps|python-msgpack-xg.spec||"
  "py-apps|python-pkgconfig-xg.spec||"
  "py-apps|borgbackup-xg.spec||"
  "py-apps|python-ply-xg.spec||"
  "py-apps|python-pyasn1-xg.spec||"
  "py-apps|python-pysocks-xg.spec||"
  "py-apps|python-simplejson-xg.spec||"
  "py-apps|python-six-xg.spec||"
  "py-apps|python-typing-extensions-xg.spec||"
  "py-apps|python-paramiko-xg.spec||"
  "py-apps|python-pyrad-xg.spec||"
  "py-apps|python-jinxed-xg.spec||"
  "py-apps|python-blessed-xg.spec||"
  "py-apps|python-requests-xg.spec||"
  "py-apps|python-rich-xg.spec||"
  "py-apps|python-requests_ntlm-xg.spec||"
  "py-apps|python-requests-toolbelt-xg.spec||"
  "py-apps|python-winrm-xg.spec||"
  "py-apps|pyodbc-xg.spec||"
  "py-apps|python-attrs-xg.spec||"
  "py-apps|python-CommonMark-xg.spec||"
  "py-apps|python-configobj-xg.spec||"
  "py-apps|python-tzdata-xg.spec||"
  "py-apps|python-dateutil-xg.spec||"
  "py-apps|python-dns-xg.spec||"
  "py-apps|python-docopt-xg.spec||"
  "py-apps|python-jwt-xg.spec||"
  "py-apps|python-jeepney-xg.spec||"
  "py-apps|python-SecretStorage-xg.spec||"
  "py-apps|python-more-itertools-xg.spec||"
  "py-apps|python-jaraco-classes-xg.spec||"
  "py-apps|python-jaraco-context-xg.spec||"
  "py-apps|python-jaraco-functools-xg.spec||"
  "py-apps|python-keyring-xg.spec||"
  "py-apps|python-lxml-xg.spec||"
  "py-apps|PyYAML-xg.spec||"
  "py-apps|python-ntlm-auth-xg.spec||"
  "py-apps|python-paste-xg.spec||"
  "py-apps|python-pillow-xg.spec||"
  "py-apps|python-pycryptodomex-xg.spec||"
  "py-apps|python-pycurl-xg.spec||"
  "py-apps|python-regex-xg.spec||"
  "py-apps|python-setproctitle-xg.spec||"
  "py-apps|python-sqlalchemy-xg.spec||"
  "py-apps|python-tqdm-xg.spec||"
  "py-apps|python-zipp-xg.spec||"
  "py-apps|python-aiohappyeyeballs-xg.spec||"
  "py-apps|python-frozenlist-xg.spec||"
  "py-apps|python-aiosignal-xg.spec||"
  "py-apps|python-propcache-xg.spec||"
  "py-apps|python-yarl-xg.spec||"
  "py-apps|python-aiohttp-xg.spec||"
  "py-apps|python-botocore-xg.spec||"
  "py-apps|python-tabulate-xg.spec||"
  "py-apps|python-cli-helpers-xg.spec||"
  "py-apps|python-etcd-xg.spec||"
  "py-apps|python-pendulum-xg.spec||"
  "py-apps|python-s3transfer-xg.spec||"
  "py-apps|python-boto3-xg.spec||"
  "py-apps|mariadb-connector-python-xg.spec||"
  "py-apps|mysql-connector-python-xg.spec||"
  "py-apps|python-PyMySQL-xg.spec||"
  "py-apps|python-oracledb-xg.spec||"
  "py-apps|python-pymssql-xg.spec||"
  "py-apps|PyGreSQL-xg.spec||"
  "py-apps|python-psycopg2-xg.spec||"
  "py-apps|python-psycopg3-xg.spec||"
  "py-apps|python-apsw-xg.spec||"
  "py-apps|python-lmdb-xg.spec||"
  "py-apps|python-pymongo-xg.spec||"
  "py-apps|python-sqlparse-xg.spec||"
  "py-apps|python-pgspecial-xg.spec||"
  "py-apps|python-mongoengine-xg.spec||"
  "py-apps|python-hdbcli-xg.spec||"
  "py-apps|python-greenlet-xg.spec||"
  "py-apps|python-ujson-xg.spec||"
  "py-apps|python-zstandard-xg.spec||"
  "py-apps|python-pycares-xg.spec||"
  "py-apps|python-aiodns-xg.spec||"
  "py-apps|python-maxminddb-xg.spec||"
  "py-apps|python-geoip2-xg.spec||"
  "py-apps|python-mysqlclient-xg.spec||"
  "py-apps|python-xmlsec-xg.spec||"
  "py-apps|python-requests-gssapi-xg.spec||"
  "py-apps|python-pikepdf-xg.spec||"
  "py-apps|python-img2pdf-xg.spec||"
  "py-apps|python-annotated-types-xg.spec||"
  "py-apps|python-typing-inspection-xg.spec||"
  "py-apps|python-pydantic-core-xg.spec||"
  "py-apps|python-pydantic-xg.spec||"
  "py-apps|python-tomlkit-xg.spec||"
  "py-apps|python-mssql-python-rs-xg.spec||"
  "py-apps|python-mssql-python-odbc-xg.spec||"
  "py-apps|python-mssql-python-xg.spec||"
  "py-apps|python-protobuf-xg.spec||"
  "py-apps|python-snowflake-connector-python-xg.spec||"
  "py-apps|python-snowflake-core-xg.spec||"
  "py-apps|python-snowflake-xg.spec||"
  "py-apps|python-thrift-xg.spec||"
  "py-apps|numpy-xg.spec||"
  "py-apps|boost-xg.spec||"
  "py-apps|python-pandas-xg.spec||"
  "py-apps|python-pyarrow-xg.spec||"
  "py-apps|python-lz4-xg.spec||"
  "py-apps|python-oauthlib-xg.spec||"
  "py-apps|python-et_xmlfile-xg.spec||"
  "py-apps|python-openpyxl-xg.spec||"
  "py-apps|python-pybreaker-xg.spec||"
  "py-apps|python-requests-kerberos-xg.spec||"
  "py-apps|python-databricks-sql-connector-xg.spec||"
  "apps|rsync-xg.spec||"
  "apps|samba-xg.spec||"
  "apps|openssh-xg.spec||"
  "apps|dar-xg.spec||"
  "apps|pgbackrest-xg.spec||"
  "apps|pg_activity-xg.spec||"

  # --- PHP core ---
  "php-core|php86-xg.spec||"

  # --- Post-PHP apps (depend on OS php-devel / php-embedded) ---
  "post-php|uwsgi-xg.spec||"
  "post-php|unit-xg.spec||"

  # --- PHP extensions Layer 1 (prereqs) ---
  "php-l1|php-pear-xg.spec||"
  "php-l1|php-pecl-apcu-xg.spec||"
  "php-l1|php-pecl-raphf-xg.spec||"

  # --- PHP extensions Layer 2 (serializers / compression) ---
  "php-l2|php-pecl-igbinary-xg.spec||"
  "php-l2|php-pecl-msgpack-xg.spec||"
  "php-l2|php-brotli-xg.spec||"
  "php-l2|php-snappy-xg.spec||"
  "php-l2|php-lz4-xg.spec||"
  "php-l2|php-zstd-xg.spec||"

  # --- PHP extensions Layer 3 (isolated-lib extensions) ---
  "php-l3|php-pecl-crypto-xg.spec||"
  "php-l3|php-pecl-event-xg.spec||"
  "php-l3|php-pecl-grpc-xg.spec||"
  "php-l3|php-pecl-http-xg.spec||"
  "php-l3|php-pecl-imagick-xg.spec||"
  "php-l3|php-pecl-imap-xg.spec||"
  "php-l3|php-pecl-memcached-xg.spec||"
  "php-l3|php-pecl-mongodb-xg.spec||"
  "php-l3|php-pecl-oauth-xg.spec||"
  "php-l3|php-pecl-pq-xg.spec||"
  "php-l3|php-pecl-redis-xg.spec||"
  "php-l3|php-pecl-rrd-xg.spec||"
  "php-l3|php-pecl-ssh2-xg.spec||"
  "php-l3|php-pecl-yaml-xg.spec||"
  "php-l3|php-xz-xg.spec||"

  # --- PHP extensions Layer 4 (remaining OS-dep PECL extensions) ---
  "php-l4|php-pecl-amqp-xg.spec||"
  "php-l4|php-pecl-apfd-xg.spec||"
  "php-l4|php-pecl-crack-xg.spec||"
  "php-l4|php-pecl-gearman-xg.spec||"
  "php-l4|php-pecl-gnupg-xg.spec||"
  "php-l4|php-pecl-inotify-xg.spec||"
  "php-l4|php-pecl-ip2location-xg.spec||"
  "php-l4|php-pecl-ip2proxy-xg.spec||"
  "php-l4|php-pecl-json-post-xg.spec||"
  "php-l4|php-pecl-jsonpath-xg.spec||"
  "php-l4|php-pecl-lzf-xg.spec||"
  "php-l4|php-pecl-mailparse-xg.spec||"
  "php-l4|php-pecl-mcrypt-xg.spec||"
  "php-l4|php-pecl-memcache-xg.spec||"
  "php-l4|php-pecl-oci8-xg.spec||"
  "php-l4|php-pecl-pam-xg.spec||"
  "php-l4|php-pecl-pdo-oci-xg.spec||"
  "php-l4|php-pecl-protobuf-xg.spec||"
  "php-l4|php-pecl-pspell-xg.spec||"
  "php-l4|php-pecl-rdkafka-xg.spec||"
  "php-l4|php-pecl-rnp-xg.spec||"
  "php-l4|php-pecl-rpminfo-xg.spec||"
  "php-l4|php-pecl-scrypt-xg.spec||"
  "php-l4|php-pecl-solr2-xg.spec||"
  "php-l4|php-pecl-uploadprogress-xg.spec||"
  "php-l4|php-pecl-xdebug-xg.spec||"
  "php-l4|php-phpiredis-xg.spec||"
  "php-l4|php-sqlsrv-xg.spec||"
)

# Expand dual-mode PHP steps so both OS and isolated packages build in
# topological order without duplicating STEPS. Only the OS (--without isolated)
# pass uses -ba so a single non-cs .src.rpm is emitted; the isolated
# (--with isolated) pass uses -bb (binary RPMs only). Perl modules are
# mandatory isolated and build directly via -ba.
# Expand py-core steps directly from PY_TARGETS (single source of truth):
#   default:      3.13:0 (-ba) + 3.15:1 (-bb)
#   --all-python: 3.13/3.14/3.15 × 0/1
#   --py-targets: arbitrary space-separated VER:ISO list
EXPANDED_STEPS=()
PHP_ISO_STEPS=()
for entry in "${STEPS[@]}"; do
  IFS='|' read -r tier spec extra install_glob rb_mode <<< "$entry"
  rb_mode="${rb_mode:--ba}"
  if [[ "$spec" == "python-xg.spec" && -z "$extra" ]]; then
    for _pt in "${PY_TARGET_LIST[@]}"; do
      _pv="${_pt%%:*}"
      _pi="${_pt##*:}"
      [[ "$_pi" == "$_pv" ]] && _pi="0"
      _full="$(py_full_version "$_pv")"
      if [[ "$_pi" == "1" ]]; then
        EXPANDED_STEPS+=("${tier}|${spec}|py_version=${_full} --with isolated|${install_glob}|-bb")
      else
        EXPANDED_STEPS+=("${tier}|${spec}|py_version=${_full} --without isolated|${install_glob}|-ba")
      fi
    done
  elif is_py_pkg_spec "$spec" && [[ -z "$extra" ]]; then
    _first=1
    for _pt in "${PY_TARGET_LIST[@]}"; do
      _pv="${_pt%%:*}"
      _pi="${_pt##*:}"
      [[ "$_pi" == "$_pv" ]] && _pi="0"
      _pmode="-bb"
      [[ "$_first" -eq 1 ]] && _pmode="-ba"
      _first=0
      if [[ "$_pi" == "1" ]]; then
        EXPANDED_STEPS+=("${tier}|${spec}|pyver=${_pv} --with isolated|${install_glob}|${_pmode}")
      else
        EXPANDED_STEPS+=("${tier}|${spec}|pyver=${_pv} --without isolated|${install_glob}|${_pmode}")
      fi
    done
  elif [[ "$tier" == php-* && -z "$extra" ]]; then
    EXPANDED_STEPS+=("${tier}|${spec}|--without isolated|${install_glob}|-ba")
    PHP_ISO_STEPS+=("${tier}|${spec}|--with isolated|${install_glob}|-bb")
  else
    EXPANDED_STEPS+=("${tier}|${spec}|${extra}|${install_glob}|${rb_mode}")
  fi
done
STEPS=("${EXPANDED_STEPS[@]}" ${PHP_ISO_STEPS[@]+"${PHP_ISO_STEPS[@]}"})

# Specs touched for the brotli-cs / snappy-cs / curl-cs zstd / ImageMagick7 / Tier 1 / Tier 2 + wiring rebuild
is_modified_spec() {
  case "$1" in
    dav1d-xg.spec|libde265-xg.spec|svt-av1-xg.spec|vmaf-xg.spec|x265-xg.spec|\
    blake3-xg.spec|xxhash-xg.spec|ccache-xg.spec|libb2-xg.spec|blake2-xg.spec|\
    c-ares-xg.spec|libidn2-xg.spec|libpsl-xg.spec|libtool-xg.spec|bzip2-xg.spec|lzo-xg.spec|lzlib-xg.spec|lzip-xg.spec|lzip-tools-xg.spec|tokyocabinet-xg.spec|qdbm-xg.spec|libntlm-xg.spec|gsasl-xg.spec|\
    json-c-xg.spec|jsoncpp-xg.spec|giflib-xg.spec|gumbo-parser-xg.spec|freeglut-xg.spec|fmt-xg.spec|zxing-cpp-xg.spec|cjson-xg.spec|sexpp-xg.spec|botan3-xg.spec|xmlsec1-xg.spec|qpdf-xg.spec|abseil-cpp-xg.spec|gflags-xg.spec|utf8proc-xg.spec|simdjson-xg.spec|rapidjson-xg.spec|xsimd-xg.spec|glog-xg.spec|re2-xg.spec|grpc-xg.spec|boost-xg.spec|thrift-xg.spec|libarrow-xg.spec|liborc-xg.spec|protobuf-xg.spec|protobuf-c-xg.spec|leptonica-xg.spec|tesseract-xg.spec|pngquant-xg.spec|rnp-xg.spec|lasso-xg.spec|\
    libassuan-xg.spec|libksba-xg.spec|libmd-xg.spec|libcbor-xg.spec|libsigsegv-xg.spec|libthreadar-xg.spec|libnl3-xg.spec|attr-xg.spec|acl-xg.spec|argon2-xg.spec|rhash-xg.spec|libuv-xg.spec|librsync-xg.spec|e2fsprogs-xg.spec|libssh-xg.spec|dar-xg.spec|broot-xg.spec|kaf-xg.spec|postgresql-xg.spec|pg_activity-xg.spec|pg_back-xg.spec|pgbackrest-xg.spec|pgbouncer-xg.spec|pgcenter-xg.spec|pgmetrics-xg.spec|sling-cli-xg.spec|libduckdb-static-xg.spec|usql-xg.spec|gdbm-xg.spec|gearmand-xg.spec|uasm-xg.spec|7zip-xg.spec|go-shareenum-xg.spec|hashgen-xg.spec|ugrep-xg.spec|pdfgrep-xg.spec|winrm-cli-xg.spec|tmux-xg.spec|rsync-xg.spec|openssh-xg.spec|minisign-xg.spec|libfido2-xg.spec|cjose-cs-xg.spec|p11-kit-xg.spec|pinentry-xg.spec|softhsm-xg.spec|nss-xg.spec|gnupg2-xg.spec|libsecret-xg.spec|\
    libmicrohttpd-xg.spec|libwebsockets-xg.spec|cmake-xg.spec|re2c-xg.spec|ninja-build-xg.spec|mosquitto-xg.spec|php-pear-xg.spec|php-pecl-rnp-xg.spec|\
    icu-xg.spec|rust-rav1e-xg.spec|\
    zlib-ng-xg.spec|xcb-proto-xg.spec|libxcb-xg.spec|liblerc-xg.spec|libunistring-xg.spec|gmp-xg.spec|liburing-xg.spec|numactl-xg.spec|fuse3-xg.spec|libtommath-xg.spec|libtomcrypt-xg.spec|ocilib-xg.spec|odpi-xg.spec|meson-xg.spec|\
    graphite2-xg.spec|libffi-xg.spec|libgpg-error-xg.spec|libgcrypt-xg.spec|\
    nghttp3-xg.spec|ngtcp2-xg.spec|nghttp2-xg.spec|\
    nettle-xg.spec|glib2-xg.spec|harfbuzz-xg.spec|libtiff-xg.spec|aom-xg.spec|libavif-xg.spec|\
    freetype-xg.spec|curl-xg.spec|jpegxl-xg.spec|gnutls-xg.spec|libheif-xg.spec|\
    mongo-c-driver-xg.spec|ImageMagick7-xg.spec|nginx-xg.spec|\
    zstd-xg.spec|libpng-xg.spec|libssh2-xg.spec|libzip-xg.spec|libarchive-xg.spec|\
    lcms2-xg.spec|openjpeg2-xg.spec|rpm-xg.spec|rrdtool-xg.spec|graphviz-xg.spec|\
    php86-xg.spec|php-brotli-xg.spec|php-snappy-xg.spec|php-zstd-xg.spec|php-pecl-http-xg.spec|\
    php-pecl-imagick-xg.spec|php-pecl-mongodb-xg.spec|php-pecl-gnupg-xg.spec|\
    perl-xg.spec|\
    php-pecl-rpminfo-xg.spec|php-pecl-memcache-xg.spec|php-pecl-grpc-xg.spec|\
    php-pecl-memcached-xg.spec|\
    uriparser-xg.spec|lizard-xg.spec|gpgme-xg.spec|poppler-data-xg.spec|poppler-xg.spec|\
    createrepo_c-xg.spec|haproxy-xg.spec|memcached-xg.spec|freeradius-xg.spec|\
    git-xg.spec|zchunk-xg.spec|\
    jansson-xg.spec|hiredis-xg.spec|libmaxminddb-xg.spec|librdkafka-xg.spec|\
    php-phpiredis-xg.spec|\
    libultrahdr-xg.spec|gd-xg.spec|freetds-xg.spec|jbigkit-xg.spec|\
    mod_perl-xg.spec|ghostscript-xg.spec|\
    libimagequant-xg.spec|libsodium-xg.spec|php-pecl-rdkafka-xg.spec|\
    php-pecl-redis-xg.spec|php-pecl-xdebug-xg.spec|php-sqlsrv-xg.spec|\
    enchant2-xg.spec|llhttp-xg.spec|njs-xg.spec|libgit2-xg.spec|libpq-xg.spec|postgresql-odbc-xg.spec|\
    unixODBC-xg.spec|php-pecl-ip2proxy-xg.spec|php-pecl-jsonpath-xg.spec|\
    keepalived-xg.spec|tomcat-native-xg.spec|uwsgi-xg.spec|unit-xg.spec|\
    quickjs-ng-xg.spec|mimalloc-xg.spec|jemalloc-xg.spec|npth-xg.spec|libxslt-xg.spec|mutt-xg.spec|lmdb-xg.spec|\
    apr-cs-xg.spec|apr-util-cs-xg.spec|cyrus-sasl-cs-xg.spec|krb5-cs-xg.spec|mysql-xg.spec|\
    librabbitmq-xg.spec|qpid-proton-xg.spec|\
    expat-xg.spec|sqlite-xg.spec|libtalloc-xg.spec|libtevent-xg.spec|libtdb-xg.spec|samba-xg.spec|php-pecl-solr2-xg.spec|\
    libjwt-xg.spec|liboauth2-xg.spec|mariadb-connector-c-cs-xg.spec|libcomps-xg.spec|openssl-cs-xg.spec|apt-xg.spec|lintian-xg.spec|file-xg.spec|lua-xg.spec|libxcrypt-xg.spec|\
    httpd-xg.spec|mod_auth_mellon-xg.spec|mod_auth_openidc-xg.spec|mod_qos-xg.spec|mod_wsgi.spec|net-snmp-xg.spec|gperftools-xg.spec|\
    python-packaging-xg.spec|python-wheel-xg.spec|python-setuptools-xg.spec|Cython-xg.spec|python-markupsafe-xg.spec|python-multidict-xg.spec|python-psutil-xg.spec|\
    python-pycparser-xg.spec|python-cffi-xg.spec|python-pynacl-xg.spec|python-cryptography-vectors-xg.spec|python-cryptography-xg.spec|python-gunicorn-xg.spec|\
    pybind11-xg.spec|pyOpenSSL-xg.spec|python-bcrypt-xg.spec|python-bracex-xg.spec|python-chardet-xg.spec|python-charset-normalizer-xg.spec|python-docutils-xg.spec|\
    python-humanize-xg.spec|python-idna-xg.spec|python-invoke-xg.spec|python-jinja2-xg.spec|python-jmespath-xg.spec|python-netaddr-xg.spec|python-pygments-xg.spec|\
    python-pyvmomi-xg.spec|python-resolvelib-xg.spec|python-smmap-xg.spec|python-spnego-xg.spec|python-straight-plugin-xg.spec|python-urllib3-xg.spec|\
    python-wcwidth-xg.spec|python-xmltodict-xg.spec|pytz-xg.spec|python-paramiko-xg.spec|python-pyrad-xg.spec|python-blessed-xg.spec|python-requests-xg.spec|\
    pyparsing-xg.spec|python-argcomplete-xg.spec|python-certifi-xg.spec|python-click-xg.spec|python-defusedxml-xg.spec|python-funcsigs-xg.spec|\
    python-genshi-xg.spec|python-llfuse-xg.spec|python-mdurl-xg.spec|python-markdown-it-py-xg.spec|python-msgpack-xg.spec|python-pkgconfig-xg.spec|\
    python-ply-xg.spec|python-pyasn1-xg.spec|python-pysocks-xg.spec|python-simplejson-xg.spec|python-six-xg.spec|python-typing-extensions-xg.spec|\
    python-rich-xg.spec|python-requests_ntlm-xg.spec|python-requests-toolbelt-xg.spec|python-winrm-xg.spec|\
    pyodbc-xg.spec|python-attrs-xg.spec|python-CommonMark-xg.spec|python-configobj-xg.spec|\
    python-dateutil-xg.spec|python-dns-xg.spec|python-docopt-xg.spec|python-jwt-xg.spec|\
    python-keyring-xg.spec|python-lxml-xg.spec|PyYAML-xg.spec|python-ntlm-auth-xg.spec|python-paste-xg.spec|\
    python-pillow-xg.spec|python-pycryptodomex-xg.spec|python-pycurl-xg.spec|python-regex-xg.spec|\
    python-setproctitle-xg.spec|python-sqlalchemy-xg.spec|python-tqdm-xg.spec|python-zipp-xg.spec|\
    python-aiohttp-xg.spec|python-botocore-xg.spec|python-cli-helpers-xg.spec|python-etcd-xg.spec|\
    python-pendulum-xg.spec|python-boto3-xg.spec|\
    python-jinxed-xg.spec|python-tzdata-xg.spec|\
    python-jeepney-xg.spec|python-SecretStorage-xg.spec|python-more-itertools-xg.spec|python-jaraco-classes-xg.spec|\
    python-jaraco-context-xg.spec|python-jaraco-functools-xg.spec|\
    python-aiohappyeyeballs-xg.spec|python-frozenlist-xg.spec|python-aiosignal-xg.spec|\
    python-propcache-xg.spec|python-yarl-xg.spec|python-tabulate-xg.spec|\
    python-s3transfer-xg.spec|\
    mariadb-connector-python-xg.spec|mysql-connector-python-xg.spec|python-PyMySQL-xg.spec|\
    python-oracledb-xg.spec|python-pymssql-xg.spec|PyGreSQL-xg.spec|\
    python-psycopg2-xg.spec|python-psycopg3-xg.spec|python-apsw-xg.spec|\
    python-lmdb-xg.spec|python-pymongo-xg.spec|python-sqlparse-xg.spec|python-pgspecial-xg.spec|\
    python-mongoengine-xg.spec|python-hdbcli-xg.spec|borgbackup-xg.spec|\
    python-greenlet-xg.spec|python-ujson-xg.spec|python-zstandard-xg.spec|\
    python-pycares-xg.spec|python-aiodns-xg.spec|python-maxminddb-xg.spec|\
    python-geoip2-xg.spec|python-mysqlclient-xg.spec|python-xmlsec-xg.spec|\
    python-decorator-xg.spec|python-gssapi-xg.spec|python-requests-gssapi-xg.spec|\
    python-pikepdf-xg.spec|python-img2pdf-xg.spec|\
    python-annotated-types-xg.spec|python-typing-inspection-xg.spec|\
    python-pydantic-core-xg.spec|python-pydantic-xg.spec|\
    python-tomlkit-xg.spec|python-mssql-python-rs-xg.spec|\
    python-mssql-python-odbc-xg.spec|python-mssql-python-xg.spec|\
    python-protobuf-xg.spec|python-snowflake-connector-python-xg.spec|\
    python-snowflake-core-xg.spec|python-snowflake-xg.spec|\
    python-thrift-xg.spec|numpy-xg.spec|python-pandas-xg.spec|\
    python-pyarrow-xg.spec|python-lz4-xg.spec|python-oauthlib-xg.spec|\
    python-et_xmlfile-xg.spec|python-openpyxl-xg.spec|python-pybreaker-xg.spec|\
    python-krb5-xg.spec|python-requests-kerberos-xg.spec|\
    python-clang-xg.spec|python-pygit2-xg.spec|python-pip-xg.spec|\
    python-databricks-sql-connector-xg.spec)
      return 0 ;;
    *)
      return 1 ;;
  esac
}

in_scope() {
  local tier="$1" spec="$2"
  case "$SCOPE" in
    all)      return 0 ;;
    libs)     [[ "$tier" != php-* && "$tier" != py-apps ]] ;;
    php)      [[ "$tier" == php-* ]] ;;
    perl)     [[ "$spec" == "perl-xg.spec" || "$spec" == "mod_perl-xg.spec" || "$spec" == perl-*-xg.spec ]] ;;
    python)   is_python_spec "$spec" ;;
    modified) [[ "$tier" != *-boot ]] && is_modified_spec "$spec" ;;
  esac
}

build_args_for() {
  local spec="$1" extra="$2"
  local path="${SPEC_DIR}/${spec}"
  local -a raw=() args=()
  local tok
  if [[ -n "$extra" ]]; then
    read -r -a raw <<< "$extra"
    for tok in "${raw[@]}"; do
      case "$tok" in
        py_version=*) args+=(--define "py_version ${tok#py_version=}") ;;
        pyver=*)      args+=(--define "pyver ${tok#pyver=}") ;;
        *)            args+=("$tok") ;;
      esac
    done
  elif grep -qE '^%bcond_with[[:space:]]+isolated\b' "$path" && ! is_py_single_spec "$spec"; then
    args+=(--with isolated)
  fi
  if [[ -z "$extra" ]]; then
    if is_py_multi_spec "$spec"; then
      args+=(--define "py_targets ${PY_TARGETS}")
    elif is_py_single_spec "$spec"; then
      args+=(--define "pyver ${PY_SINGLE_VER}" --define "py_isolated ${PY_SINGLE_ISO}")
    fi
  fi
  # Validate all specs cleanly with with_iso_check=1 (template pkg-checkiso.sh
  # now preloads buildroot libs via --libdir/--preload-dir without host shadowing).
  if (( ${#args[@]} > 0 )); then
    printf '%s\n' "${args[@]}"
  fi
}

# Validate --only / --from exist if provided
if [[ -n "$ONLY_SPEC" && ! -f "${SPEC_DIR}/${ONLY_SPEC}" ]]; then
  echo "ERROR: Spec not found: ${SPEC_DIR}/${ONLY_SPEC}" >&2
  exit 1
fi
if [[ -n "$START_FROM" && ! -f "${SPEC_DIR}/${START_FROM}" ]]; then
  echo "ERROR: Spec not found: ${SPEC_DIR}/${START_FROM}" >&2
  exit 1
fi

if [[ "$DRY_RUN" -eq 0 && "$LIST_ONLY" -eq 0 && "$DO_INSTALL" -eq 1 && "$DO_CHECK" -eq 1 ]]; then
  if [[ ! -x "$CHECK_TOOL" ]]; then
    echo "ERROR: Integrity check tool not executable: $CHECK_TOOL (use --no-check to bypass)" >&2
    exit 1
  fi
fi

if [[ "$LIST_ONLY" -eq 0 && "$DRY_RUN" -eq 0 ]]; then
  mkdir -p "$LOG_DIR"
fi

started=0
[[ -z "$START_FROM" ]] && started=1
count=0

for entry in "${STEPS[@]}"; do
  IFS='|' read -r tier spec extra install_glob rb_mode <<< "$entry"
  rb_mode="${rb_mode:--ba}"

  if [[ -n "$ONLY_SPEC" ]]; then
    [[ "$spec" == "$ONLY_SPEC" ]] || continue
  else
    if [[ "$started" -eq 0 ]]; then
      if [[ "$START_FROM" == *:* ]]; then
        if [[ "${tier}:${spec}" == "$START_FROM" ]]; then
          started=1
        else
          continue
        fi
      elif [[ "$spec" == "$START_FROM" ]]; then
        started=1
      else
        continue
      fi
    fi
    in_scope "$tier" "$spec" || continue
  fi

  path="${SPEC_DIR}/${spec}"
  if [[ ! -f "$path" ]]; then
    echo "WARN: Skipping missing spec: $path" >&2
    continue
  fi

  mapfile -t bargs < <(build_args_for "$spec" "$extra")
  count=$((count + 1))

  if [[ "$LIST_ONLY" -eq 1 ]]; then
    printf "%3d. [%-8s] rpmbuild %s%s %s%s\n" \
      "$count" "$tier" "$rb_mode" "${bargs[*]:+ ${bargs[*]}}" "$spec" \
      "${install_glob:+  (install only: $install_glob)}"
    continue
  fi

  echo ""
  echo "==> [$count] [$tier] Building $spec${bargs[*]:+ ${bargs[*]}} ($rb_mode)"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "    CMD: rpmbuild $rb_mode${bargs[*]:+ ${bargs[*]}} $path"
    if [[ "$DO_INSTALL" -eq 1 ]]; then
      echo "    INS: sudo rpm -Uvh --oldpackage --replacepkgs --replacefiles <newly built ${install_glob:-*.rpm}>"
      if [[ "$DO_CHECK" -eq 1 && "$tier" != *-boot && ! ( "$tier" == php-* && " ${bargs[*]:-} " == *" --without isolated "* ) ]]; then
        echo "    CHK: $CHECK_TOOL --module <built-mod> --srpm <built-srpm.src.rpm> --fail-on $CHECK_FAIL_ON"
      fi
    fi
    continue
  fi

  check_py_devel_prereqs "$spec"
  stamp="$(mktemp)"
  log_file="${LOG_DIR}/${count}-${spec%.spec}.log"
  if [[ "$spec" == "tomcat-native-xg.spec" || "$spec" == "uwsgi-xg.spec" || "$spec" == "unit-xg.spec" ]]; then
    export JAVA_HOME="${JAVA_HOME:-/u01/java/jdk110}"
  fi
  if [[ "$spec" == "unit-xg.spec" ]]; then
    export NODE_BASE="${NODE_BASE:-/u01/node}"
  fi
  if [[ "$spec" == "php-pecl-oci8-xg.spec" || "$spec" == "php-pecl-pdo-oci-xg.spec" ]]; then
    export ORACLE_HOME="${ORACLE_HOME:-/u01/oracle/oraclient21c}"
  fi
  if ! rpmbuild "$rb_mode" ${bargs[@]+"${bargs[@]}"} "$path" >"$log_file" 2>&1; then
    rm -f "$stamp"
    echo "ERROR: Build failed for $spec (log: $log_file)" >&2
    tail -n 40 "$log_file" >&2 || true
    echo "Resume with: $0 --from ${tier}:${spec}" >&2
    exit 1
  fi

  if [[ "$DO_INSTALL" -eq 1 ]]; then
    if [[ -n "$install_glob" ]]; then
      mapfile -t rpms < <(find "$RPM_TOPDIR" -type f -name "${install_glob}.rpm" -newer "$stamp" | sort)
    else
      mapfile -t rpms < <(find "$RPM_TOPDIR" -type f -name "*.rpm" -newer "$stamp" | sort)
    fi
    rm -f "$stamp"

    if [[ "${#rpms[@]}" -eq 0 ]]; then
      echo "ERROR: No newly built RPMs found under $RPM_TOPDIR for $spec" >&2
      exit 1
    fi

    echo "    Installing ${#rpms[@]} RPM(s)..."
    # shellcheck disable=SC2024
    if ! sudo rpm -Uvh --oldpackage --replacepkgs --replacefiles "${rpms[@]}" >>"$log_file" 2>&1; then
      echo "ERROR: Install failed for $spec (log: $log_file)" >&2
      tail -n 30 "$log_file" >&2 || true
      echo "Resume with: $0 --from ${tier}:${spec}" >&2
      exit 1
    fi

    # Post-install sanity check for ImageMagick7 PerlMagick XS module
    if [[ "$spec" == "ImageMagick7-xg.spec" ]]; then
      magick_so="/opt/lib/perl5/lib64/vendor_perl/auto/Image/Magick/Magick.so"
      if [[ -f "$magick_so" ]]; then
        if ldd "$magick_so" | grep -E '=> /lib64/libzstd|not found'; then
          echo "ERROR: Post-install ldd check failed for $magick_so" >&2
          exit 1
        fi
        echo "    OK: Post-install ldd check passed for Magick.so"
      fi
    fi

    # Post-install sanity check for createrepo_c libs, Python module, and CLI
    if [[ "$spec" == "createrepo_c-xg.spec" ]]; then
      for cr_bin in /usr/lib64/libcreaterepo_c.so.1 /usr/lib64/python3.13/site-packages/createrepo_c/_createrepo_c.so /usr/bin/createrepo_c; do
        if [[ -f "$cr_bin" ]]; then
          if ldd "$cr_bin" | grep -E '=> /lib64/(libcrypto|libssl|libcurl|libxml2|libz\.so|libzstd|liblzma|librpm)|not found'; then
            echo "ERROR: Post-install ldd check failed for $cr_bin" >&2
            exit 1
          fi
        fi
      done
      echo "    OK: Post-install ldd check passed for createrepo_c"
    fi

    # Automatic post-install build integrity check (--module <srpm> --srpm <exact.src.rpm>)
    if [[ "$DO_CHECK" -eq 1 && "$tier" != *-boot && ! ( "$tier" == php-* && " ${bargs[*]:-} " == *" --without isolated "* ) ]]; then
      check_mod=""
      check_srpm=""
      for _rpm in "${rpms[@]}"; do
        [[ "$_rpm" == *.src.rpm ]] && continue
        _srpm="$(rpm -qp --qf '%{SOURCERPM}\n' "$_rpm" 2>/dev/null || true)"
        if [[ -n "$_srpm" && "$_srpm" != "(none)" ]]; then
          check_srpm="$_srpm"
          check_mod="$(sed -E 's/-[^-]+-[^-]+\.src\.rpm$//' <<< "$_srpm")"
          break
        fi
      done
      if [[ -z "$check_mod" || "$check_mod" == "(none)" ]]; then
        check_mod="${spec%-xg.spec}"
      fi
      check_args=(--module "$check_mod" --fail-on "$CHECK_FAIL_ON")
      if [[ -n "$check_srpm" ]]; then
        check_args+=(--srpm "$check_srpm")
      fi
      echo "    Checking integrity (${check_args[*]})..."
      if ! check_out="$("$CHECK_TOOL" "${check_args[@]}" 2>&1)"; then
        printf '%s\n' "$check_out" >>"$log_file"
        echo "ERROR: Integrity check failed for $spec (${check_args[*]}, log: $log_file)" >&2
        printf '%s\n' "$check_out" >&2
        echo "Resume with: $0 --from ${tier}:${spec}" >&2
        exit 1
      fi
      printf '%s\n' "$check_out" >>"$log_file"
      check_summary="$(grep -m1 'Active:' <<< "$check_out" || true)"
      echo "    OK: Integrity check passed${check_summary:+ (${check_summary#    })}"
    fi
  else
    rm -f "$stamp"
  fi

  echo "    OK: $spec (log: $log_file)"
done

if [[ "$LIST_ONLY" -eq 0 ]]; then
  echo ""
  echo "Done: processed $count step(s)."
  if [[ "$DRY_RUN" -eq 0 ]]; then
    echo "Logs: $LOG_DIR"
  fi
fi
