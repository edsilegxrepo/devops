#!/usr/bin/env bash
# ==============================================================================
# rebuild-stack.sh - Dependency-ordered rebuild & install script for *xg.spec
#
# Usage:
#   ./rebuild-stack.sh --dry-run                 # Show full plan without building
#   ./rebuild-stack.sh                           # Build & install all tiers
#   ./rebuild-stack.sh --scope libs              # Only C/C++ isolated libs + apps
#   ./rebuild-stack.sh --scope php               # Only PHP core + extensions (both OS php and isolated php-cs)
#   ./rebuild-stack.sh --scope perl              # Only perl-cs + Perl modules (both OS perl and isolated perl-cs) + mod_perl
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
#   - Handles the ImageMagick-cs DT_RPATH check-time shadowing false positive when
#     an older ImageMagick-cs-libs is already installed, then verifies Magick.so
#     via ldd immediately after installation.
#   - Runs build_integrity_checks.py --module <srpm> after each install by default
#     (disable with --no-check; skips mongo-boot and OS --without isolated PHP passes).
#   - Foundation /opt/lib specs without *xg.spec in SPECS/ (libxml2-cs,
#     openldap-cs) are assumed to be already installed.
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
    --scope)         SCOPE="${2:?Missing value for --scope}"; shift 2 ;;
    --from)          START_FROM="${2:?Missing value for --from}"; shift 2 ;;
    --only)          ONLY_SPEC="${2:?Missing value for --only}"; shift 2 ;;
    -h|--help)
      sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'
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
  all|libs|php|perl|modified) ;;
  *)
    echo "ERROR: Invalid --scope '$SCOPE' (expected: all|libs|php|perl|modified)" >&2
    exit 2
    ;;
esac

# Step format: "<tier>|<spec>|<extra rpmbuild args>|<install glob filter>"
# If <extra rpmbuild args> is empty, --with isolated is added automatically for
# specs containing `%bcond_with isolated`.
STEPS=(
  # --- Tier 0: Base isolated libs (no internal *xg.spec deps) ---
  "tier0|zlib-ng-xg.spec||"
  "tier0|lua-xg.spec||"
  "tier0|libxcrypt-xg.spec||"
  "tier0|libbsd-xg.spec||"
  "tier0|openpgm-xg.spec||"
  "tier0|openssl-cs-xg.spec||"
  "tier0|expat-xg.spec||"
  "tier0|aws-lc-xg.spec||"
  "tier0|apr-cs-xg.spec||"
  "tier0|krb5-cs-xg.spec||"
  "tier0|brotli-xg.spec||"
  "tier0|snappy-xg.spec||"
  "tier0|zstd-xg.spec||"
  "tier0|xz-xg.spec||"
  "tier0|lz4-xg.spec||"
  "tier0|bzip2-xg.spec||"
  "tier0|libyaml-xg.spec||"
  "tier0|fribidi-xg.spec||"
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
  "tier0|vmaf-xg.spec||"
  "tier0|x265-xg.spec||"
  "tier0|icu-xg.spec||"
  "tier0|rust-rav1e-xg.spec||"
  "tier0|liblerc-xg.spec||"
  "tier0|libunistring-xg.spec||"
  "tier0|gmp-xg.spec||"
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
  "tier0|pixman-xg.spec||"
  "tier0|blake3-xg.spec||"
  "tier0|libb2-xg.spec||"
  "tier0|lmdb-xg.spec||"
  "tier0|xxhash-xg.spec||"
  "tier0|c-ares-xg.spec||"
  "tier0|libtool-xg.spec||"
  "tier0|libntlm-xg.spec||"
  "tier0|json-c-xg.spec||"
  "tier0|cjson-xg.spec||"
  "tier0|sexpp-xg.spec||"

  # --- Tier 1: First-layer libs ---
  "tier1|unixODBC-xg.spec||"
  "tier1|file-xg.spec||"
  "tier1|libcomps-xg.spec||"
  "tier1|freetype-xg.spec||"
  "tier1|glib2-xg.spec||"
  "tier1|libassuan-xg.spec||"
  "tier1|sqlite-xg.spec||"
  "tier1|libksba-xg.spec||"
  "tier1|libfido2-xg.spec||"
  "tier1|cjose-cs-xg.spec||"
  "tier1|p11-kit-xg.spec||"
  "tier1|hiredis-xg.spec||"
  "tier1|ccache-xg.spec||"
  "tier1|dav1d-xg.spec||"
  "tier1|jbig2dec-xg.spec||"
  "tier1|libarchive-xg.spec||"
  "tier1|libevent-xg.spec||"
  "tier1|libssh2-xg.spec||"
  "tier1|libwebp-xg.spec||"
  "tier1|libzip-xg.spec||"
  "tier1|libgcrypt-xg.spec||"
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

  # --- Tier 2: Font/text, memcached, tiff, nghttp2, rpm ---
  "tier2|libxslt-xg.spec||"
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
  "tier3|lcms2-xg.spec||"
  "tier3|libraqm-xg.spec||"
  "tier3|openjph-xg.spec||"
  "tier3|libmicrohttpd-xg.spec||"
  "tier3|libwebsockets-xg.spec||"
  "tier3|gnupg2-xg.spec||"
  "tier3|gpgme-xg.spec||"
  "tier3|libtalloc-xg.spec||"
  "tier3|libtevent-xg.spec||"
  "tier3|libtdb-xg.spec||"
  "tier3|libldb-xg.spec||"

  # --- Tier 4: jpegxl, libgit2, libpq, apr-util, cyrus-sasl, memcached, openjpeg2, pango, zchunk ---
  "tier4|jpegxl-xg.spec||"
  "tier4|libpq-xg.spec||"
  "tier4|mariadb-connector-c-cs-xg.spec||"
  "tier4|apr-util-cs-xg.spec||"
  "tier4|libjwt-xg.spec||"
  "tier4|cyrus-sasl-cs-xg.spec||"
  "tier4|libgit2-xg.spec||"
  "tier4|memcached-xg.spec||"
  "tier4|libmemcached-xg.spec||"

  # --- MongoDB cycle bootstrap (mongo-c-driver <-> libmongocrypt) ---
  "mongo-boot|mongo-c-driver-xg.spec|--with isolated --without crypto|libbson-cs*"
  "mongo|libmongocrypt-xg.spec|--with isolated|"
  "mongo|mongo-c-driver-xg.spec|--with isolated|"

  "tier4|openjpeg2-xg.spec||"
  "tier4|pango-xg.spec||"
  "tier4|librdkafka-xg.spec||"
  "tier4|zchunk-xg.spec||"
  "tier4|mosquitto-xg.spec||"

  # --- Tier 5: aom, ghostscript, gnutls, librsvg2, rrdtool ---
  "tier5|aom-xg.spec||"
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
  "apps|poppler-xg.spec||"
  "apps|haproxy-xg.spec||"
  "apps|keepalived-xg.spec||"
  "apps|freeradius-xg.spec||"
  "apps|redis-xg.spec||"
  "apps|proxysql-xg.spec||"
  "apps|pgpdump-xg.spec||"
  "apps|sequoia-xg.spec||"
  "apps|nginx-xg.spec||"
  "apps|git-xg.spec||"
  "apps|mutt-xg.spec||"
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
EXPANDED_STEPS=()
PHP_ISO_STEPS=()
for entry in "${STEPS[@]}"; do
  IFS='|' read -r tier spec extra install_glob rb_mode <<< "$entry"
  rb_mode="${rb_mode:--ba}"
  if [[ "$tier" == php-* && -z "$extra" ]]; then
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
    c-ares-xg.spec|libidn2-xg.spec|libpsl-xg.spec|libtool-xg.spec|bzip2-xg.spec|libntlm-xg.spec|gsasl-xg.spec|\
    json-c-xg.spec|cjson-xg.spec|sexpp-xg.spec|botan3-xg.spec|xmlsec1-xg.spec|rnp-xg.spec|lasso-xg.spec|\
    libassuan-xg.spec|libksba-xg.spec|libfido2-xg.spec|cjose-cs-xg.spec|p11-kit-xg.spec|pinentry-xg.spec|softhsm-xg.spec|nss-xg.spec|gnupg2-xg.spec|libsecret-xg.spec|\
    libmicrohttpd-xg.spec|libwebsockets-xg.spec|mosquitto-xg.spec|php-pear-xg.spec|php-pecl-rnp-xg.spec|\
    icu-xg.spec|rust-rav1e-xg.spec|\
    zlib-ng-xg.spec|liblerc-xg.spec|libunistring-xg.spec|gmp-xg.spec|\
    graphite2-xg.spec|libffi-xg.spec|libgpg-error-xg.spec|libgcrypt-xg.spec|\
    nghttp3-xg.spec|ngtcp2-xg.spec|nghttp2-xg.spec|\
    nettle-xg.spec|glib2-xg.spec|harfbuzz-xg.spec|libtiff-xg.spec|aom-xg.spec|libavif-xg.spec|\
    freetype-xg.spec|curl-xg.spec|jpegxl-xg.spec|gnutls-xg.spec|libheif-xg.spec|\
    mongo-c-driver-xg.spec|ImageMagick7-xg.spec|nginx-xg.spec|\
    zstd-xg.spec|libpng-xg.spec|libssh2-xg.spec|libzip-xg.spec|libarchive-xg.spec|\
    lcms2-xg.spec|openjpeg2-xg.spec|rpm-xg.spec|rrdtool-xg.spec|graphviz-xg.spec|\
    php86-xg.spec|php-brotli-xg.spec|php-snappy-xg.spec|php-pecl-http-xg.spec|\
    php-pecl-imagick-xg.spec|php-pecl-mongodb-xg.spec|php-pecl-gnupg-xg.spec|\
    perl-xg.spec|\
    php-pecl-rpminfo-xg.spec|php-pecl-memcache-xg.spec|php-pecl-grpc-xg.spec|\
    php-pecl-memcached-xg.spec|\
    uriparser-xg.spec|lizard-xg.spec|gpgme-xg.spec|poppler-xg.spec|\
    createrepo_c-xg.spec|haproxy-xg.spec|memcached-xg.spec|freeradius-xg.spec|\
    git-xg.spec|zchunk-xg.spec|\
    jansson-xg.spec|hiredis-xg.spec|libmaxminddb-xg.spec|librdkafka-xg.spec|\
    php-phpiredis-xg.spec|\
    libultrahdr-xg.spec|gd-xg.spec|freetds-xg.spec|jbigkit-xg.spec|\
    mod_perl-xg.spec|ghostscript-xg.spec|\
    libimagequant-xg.spec|libsodium-xg.spec|php-pecl-rdkafka-xg.spec|\
    php-pecl-redis-xg.spec|php-pecl-xdebug-xg.spec|php-sqlsrv-xg.spec|\
    enchant2-xg.spec|llhttp-xg.spec|njs-xg.spec|libgit2-xg.spec|libpq-xg.spec|\
    unixODBC-xg.spec|php-pecl-ip2proxy-xg.spec|php-pecl-jsonpath-xg.spec|\
    keepalived-xg.spec|tomcat-native-xg.spec|uwsgi-xg.spec|unit-xg.spec|\
    quickjs-ng-xg.spec|mimalloc-xg.spec|jemalloc-xg.spec|npth-xg.spec|libxslt-xg.spec|mutt-xg.spec|lmdb-xg.spec|\
    apr-cs-xg.spec|apr-util-cs-xg.spec|cyrus-sasl-cs-xg.spec|krb5-cs-xg.spec|\
    expat-xg.spec|sqlite-xg.spec|libtalloc-xg.spec|libtevent-xg.spec|libtdb-xg.spec|libldb-xg.spec|php-pecl-solr2-xg.spec|\
    libjwt-xg.spec|liboauth2-xg.spec|mariadb-connector-c-cs-xg.spec|libcomps-xg.spec|openssl-cs-xg.spec|apt-xg.spec|lintian-xg.spec|file-xg.spec|lua-xg.spec|libxcrypt-xg.spec|\
    httpd-xg.spec|mod_auth_mellon-xg.spec|mod_auth_openidc-xg.spec|mod_qos-xg.spec|net-snmp-xg.spec)
      return 0 ;;
    *)
      return 1 ;;
  esac
}

in_scope() {
  local tier="$1" spec="$2"
  case "$SCOPE" in
    all)      return 0 ;;
    libs)     [[ "$tier" != php-* ]] ;;
    php)      [[ "$tier" == php-* ]] ;;
    perl)     [[ "$spec" == "perl-xg.spec" || "$spec" == "mod_perl-xg.spec" || "$spec" == perl-*-xg.spec ]] ;;
    modified) [[ "$tier" != "mongo-boot" ]] && is_modified_spec "$spec" ;;
  esac
}

build_args_for() {
  local spec="$1" extra="$2"
  local path="${SPEC_DIR}/${spec}"
  local -a args=()
  if [[ -n "$extra" ]]; then
    read -r -a args <<< "$extra"
  elif grep -qE '^%bcond_with[[:space:]]+isolated\b' "$path"; then
    args+=(--with isolated)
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
      [[ "$spec" == "$START_FROM" ]] && started=1 || continue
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
      echo "    INS: sudo rpm -Uvh --replacepkgs --replacefiles <newly built ${install_glob:-*.rpm}>"
      if [[ "$DO_CHECK" -eq 1 && "$tier" != "mongo-boot" && ! ( "$tier" == php-* && " ${bargs[*]:-} " == *" --without isolated "* ) ]]; then
        echo "    CHK: $CHECK_TOOL --module <built-srpm> --fail-on $CHECK_FAIL_ON"
      fi
    fi
    continue
  fi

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
    echo "Resume with: $0 --from $spec" >&2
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
    if ! sudo rpm -Uvh --replacepkgs --replacefiles "${rpms[@]}" >>"$log_file" 2>&1; then
      echo "ERROR: Install failed for $spec (log: $log_file)" >&2
      tail -n 30 "$log_file" >&2 || true
      echo "Resume with: $0 --from $spec" >&2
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

    # Automatic post-install build integrity check (--module <srpm>)
    if [[ "$DO_CHECK" -eq 1 && "$tier" != "mongo-boot" && ! ( "$tier" == php-* && " ${bargs[*]:-} " == *" --without isolated "* ) ]]; then
      check_mod=""
      for _rpm in "${rpms[@]}"; do
        [[ "$_rpm" == *.src.rpm ]] && continue
        check_mod="$(rpm -qp --qf '%{SOURCERPM}\n' "$_rpm" 2>/dev/null | sed -E 's/-[^-]+-[^-]+\.src\.rpm$//')"
        [[ -n "$check_mod" && "$check_mod" != "(none)" ]] && break
      done
      if [[ -z "$check_mod" || "$check_mod" == "(none)" ]]; then
        check_mod="${spec%-xg.spec}"
      fi
      echo "    Checking integrity (--module ${check_mod}, --fail-on ${CHECK_FAIL_ON})..."
      if ! check_out="$("$CHECK_TOOL" --module "$check_mod" --fail-on "$CHECK_FAIL_ON" 2>&1)"; then
        printf '%s\n' "$check_out" >>"$log_file"
        echo "ERROR: Integrity check failed for $spec (--module $check_mod, log: $log_file)" >&2
        printf '%s\n' "$check_out" >&2
        echo "Resume with: $0 --from $spec" >&2
        exit 1
      fi
      printf '%s\n' "$check_out" >>"$log_file"
      check_summary="$(printf '%s\n' "$check_out" | grep -m1 'Active:' || true)"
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
