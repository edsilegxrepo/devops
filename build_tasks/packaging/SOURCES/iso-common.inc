# ==============================================================================
# File:          /usr/src/packages/TEMPLATE/SOURCES/iso-common.inc
# Purpose:       Shared RPM directives, toggles, and lifecycle macros for isolated
#                C/C++ packages installed under /opt/lib/<name> (-cs suffix).
# Applicability: Native EL C/C++ isolation specs (pkg-c-isolation-template-xg.spec)
#                and Apache modules linking /opt/lib dependencies.
# Usage:         %%include %%{_sourcedir}/iso-common.inc
#
# Objectives:
#   Eliminate duplicated QA_RPATHS, buildroot cleanup, PKG_CONFIG_PATH/RPATH
#   flag aggregation, ELF stripping, and ELF isolation check boilerplate across
#   all isolated C/C++ RPM specfiles.
#
# Core Components:
#   - RPM directives: _build_id_links, __brp_check_rpaths (QA_RPATHS=0x0002),
#     debug_package, __strip, __os_install_post, /etc/rpm/includes/macros-cs.inc.
#   - Default feature/dep toggles: is_library, has_bins, has_mans, use_iso_deps,
#     use_bsymbolic, use_ldflags_strip, with_static, with_docs, with_iso_check,
#     with_tests, libdep{1..3}, libpkg{1..3}, iso_extra_deps, iso_extra_pkgs,
#     iso_forbidden_needed, iso_check_stems.
#   - Lifecycle macros: %%iso_clean_buildroot, %%iso_setup_env, %%iso_strip_elf,
#     %%iso_check_elf, %%iso_test_ldpath.
#
# Functionality & Data Flows:
#   1. Included at the top of a spec; loads /etc/rpm/includes/macros-cs.inc and
#      establishes lazy defaults (%%{!?var:...}) that specs override per package.
#   2. %%iso_setup_env constructs PKG_CONFIG_PATH, ISO_*, and DT_RPATH LDFLAGS
#      in %%build from libdep{1..3}/iso_extra_deps and libpkg{1..3}/iso_extra_pkgs.
#   3. %%iso_strip_elf (%%install) delegates to SOURCE98 (pkg-isostrip.sh) and
#      %%iso_check_elf (%%check) delegates to SOURCE99 (pkg-checkiso.sh).
# ==============================================================================

# ------------------------------------------------------------------------------
# 1. RPM Build Directives & /opt/lib Isolation Defaults
# ------------------------------------------------------------------------------
%global _build_id_links none
%global debug_package %{nil}
%global __channel xg

# Disable RPM automatic brp-strip (ELF binaries/libs are stripped explicitly via %%iso_strip_elf)
%global __strip /bin/true
%{!?__brp_remove_la_files:%global __brp_remove_la_files %{nil}}

# Package isolation macros (_suffix, srcbase, _prefix_sys, _prefix_local, with_symlink)
%include %{_sysconfdir}/rpm/includes/macros-cs.inc

# Allow 0x0002 (non-standard %%{srcbase}/* prefix) while suppressing noisy WARNING 0002 lines
# for valid %%{srcbase}/* RPATHs and keeping 0x0001/0x0004/0x0008/0x0010/0x0020 fatal
%global __brp_check_rpaths if [ -x /usr/lib/rpm/check-rpaths ]; then _rpath_log=$(mktemp); _rc=0; QA_RPATHS=0x0002 /usr/lib/rpm/check-rpaths 2>"$_rpath_log" || _rc=$?; grep -Ev "^WARNING 0002: .* contains an invalid rpath '%{srcbase}/" "$_rpath_log" >&2 || :; rm -f "$_rpath_log"; [ "$_rc" -eq 0 ]; fi
%global __os_install_post \
    /usr/lib/rpm/brp-compress %%{?_prefix} \
    %{?__brp_check_rpaths} \
%{nil}

# Prevent RPM 4.19+ (RHEL 10) libsymlink.attr from turning isolated lib*.so symlinks into unprovided SONAME Requires
%global __libsymlink_exclude_path %{?__libsymlink_exclude_path:%{__libsymlink_exclude_path}|}^%{srcbase}/.*$

# Prevent RHEL 10 perlcompat.attr from matching every file as ^(|||)/.+ and emitting empty
# perl(:MODULE_COMPAT_) Requires on isolated *.so files when perl macros are undefined
%global __perlcompat_exclude_path %{?__perlcompat_exclude_path:%{__perlcompat_exclude_path}|}^%{srcbase}/.*$

# ------------------------------------------------------------------------------
# 2. Overridable Feature & Dependency Toggles
# ------------------------------------------------------------------------------
%{!?is_library:%global is_library           1}
%{!?has_bins:%global has_bins               1}
%{!?has_mans:%global has_mans               1}
%{!?use_iso_deps:%global use_iso_deps       0}
%{!?use_bsymbolic:%global use_bsymbolic     0}
%{!?use_ldflags_strip:%global use_ldflags_strip 0}
%{!?with_static:%global with_static         0}
%{!?with_docs:%global with_docs             0}
%{!?with_iso_check:%global with_iso_check   1}
%{!?with_tests:%global with_tests           0}
%{!?iso_keep_la:%global iso_keep_la         0}

%{!?libdep1:%global libdep1                 %{nil}}
%{!?libpkg1:%global libpkg1                 %{nil}}
%{!?libdep2:%global libdep2                 %{nil}}
%{!?libpkg2:%global libpkg2                 %{nil}}
%{!?libdep3:%global libdep3                 %{nil}}
%{!?libpkg3:%global libpkg3                 %{nil}}
%{!?iso_extra_deps:%global iso_extra_deps   %{nil}}
%{!?iso_extra_pkgs:%global iso_extra_pkgs   %{nil}}
%{!?iso_forbidden_needed:%global iso_forbidden_needed %{nil}}
%{!?iso_check_stems:%global iso_check_stems %{nil}}
%{!?iso_check_libdir:%define iso_check_libdir %{buildroot}%{_libdir}}
%{!?iso_preload_dir:%define iso_preload_dir %{nil}}

# ------------------------------------------------------------------------------
# 3. DRY Lifecycle Macros
# ------------------------------------------------------------------------------
# Safely clean %%{buildroot} while refusing critical system paths
%define iso_clean_buildroot \
case "%{buildroot}" in \
  ""|"/"|"."|".."|"/bin"|"/boot"|"/dev"|"/etc"|"/home"|"/lib"|"/lib64"|"/opt"|"/proc"|"/root"|"/run"|"/sbin"|"/sys"|"/tmp"|"/usr"|"/var") \
    echo "ERROR: Refusing unsafe buildroot path '%{buildroot}'" >&2; exit 1 ;; \
  *) \
    [ -d "%{buildroot}" ] && rm -rf -- "%{buildroot}" || : ;; \
esac

# Aggregate PKG_CONFIG_PATH, ISO_* flags, DT_RPATHs, and hardening LDFLAGS in %%build
%define iso_setup_env \
CFLAGS_OPTS="" \
LDFLAGS_OPTS="-Wl,-z,relro -Wl,-z,now -Wl,--disable-new-dtags" \
%if %{use_ldflags_strip} \
LDFLAGS_OPTS="-Wl,-s ${LDFLAGS_OPTS}" \
%endif \
%if %{use_bsymbolic} \
LDFLAGS_OPTS="-Wl,-Bsymbolic ${LDFLAGS_OPTS}" \
%endif \
_self_rpath="" \
%if %{is_library} \
_self_rpath="-Wl,-rpath,%{_libdir}" \
%endif \
%if %{use_iso_deps} \
_iso_pc_path="" \
_iso_rpaths="" \
_iso_pkgs="" \
for _dep in %{?libdep1} %{?libdep2} %{?libdep3} %{?iso_extra_deps}; do \
  [ -n "$_dep" ] || continue \
  _dep_libdir="%{srcbase}/${_dep}/%{_lib}" \
  _iso_pc_path="${_iso_pc_path:+${_iso_pc_path}:}${_dep_libdir}/pkgconfig" \
  _iso_rpaths="${_iso_rpaths} -Wl,-rpath,${_dep_libdir} -Wl,-rpath-link,${_dep_libdir}" \
done \
for _pkg in %{?libpkg1} %{?libpkg2} %{?libpkg3} %{?iso_extra_pkgs}; do \
  [ -n "$_pkg" ] || continue \
  _iso_pkgs="${_iso_pkgs:+${_iso_pkgs} }${_pkg}" \
done \
if [ -z "${_iso_pkgs}" ]; then \
  echo "ERROR: use_iso_deps=1 requires at least one non-empty libpkgN/iso_extra_pkgs" >&2 \
  exit 1 \
fi \
export PKG_CONFIG_PATH="${_iso_pc_path}${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}" \
pkg-config --exists ${_iso_pkgs} \
ISO_CFLAGS="$(pkg-config --cflags ${_iso_pkgs})" \
ISO_INCS="$(pkg-config --cflags-only-I ${_iso_pkgs})" \
ISO_LIBS="$(pkg-config --libs-only-l ${_iso_pkgs})" \
ISO_LDPATH="$(pkg-config --libs-only-L ${_iso_pkgs})" \
export CFLAGS="$ISO_CFLAGS ${CFLAGS:-} $CFLAGS_OPTS %{optflags}" \
export CXXFLAGS="$ISO_CFLAGS ${CXXFLAGS:-} $CFLAGS_OPTS %{optflags}" \
export CPPFLAGS="$ISO_INCS ${CPPFLAGS:-}" \
export LIBS="$ISO_LIBS ${LIBS:-}" \
export LDFLAGS="$ISO_LDPATH ${_iso_rpaths} ${_self_rpath} $LDFLAGS_OPTS ${LDFLAGS:-} %{build_ldflags}" \
%else \
export CFLAGS="%{optflags} $CFLAGS_OPTS ${CFLAGS:-}" \
export CXXFLAGS="%{optflags} $CFLAGS_OPTS ${CXXFLAGS:-}" \
export LDFLAGS="${_self_rpath} $LDFLAGS_OPTS ${LDFLAGS:-} %{build_ldflags}" \
%endif \
export CC="${CC:-gcc}" \
export CXX="${CXX:-g++}"

# Strip ELF binaries/libs cleanly and remove .la (plus .a when with_static=0) via SOURCE98 (pkg-isostrip.sh)
%define iso_strip_elf \
bash %{SOURCE98} \\\
  --libdir "%{buildroot}%{_libdir}" \\\
  --bindir "%{buildroot}%{_bindir}" \\\
  --sbindir "%{buildroot}%{_sbindir}" \\\
  %{?iso_strip_extra_dirs} \\\
%if ! %{iso_keep_la} \
  --remove-la \\\
%endif \
%if ! %{with_static} \
  --remove-a \\\
%endif \
  %{nil}

# Verify ELF DT_NEEDED, DT_SONAME, RPATH/RUNPATH allowlist, and ldd isolation via SOURCE99 (pkg-checkiso.sh)
%define iso_check_elf \
bash %{SOURCE99} \\\
  --buildroot "%{buildroot}" \\\
  --srcbase "%{srcbase}" \\\
%if "%{?iso_check_libdir}" != "" \
  --libdir "%{iso_check_libdir}" \\\
%endif \
%if "%{?iso_preload_dir}" != "" \
  --preload-dir "%{iso_preload_dir}" \\\
%endif \
  --libsubdir "%{_lib}" \\\
  --forbidden "%{?iso_forbidden_needed}" \\\
  --stems "%{?iso_check_stems}" \\\
%if %{use_iso_deps} \
  --deps "%{?libdep1} %{?libdep2} %{?libdep3} %{?iso_extra_deps}" \
%else \
  --deps "" \
%endif

# Configure LD_LIBRARY_PATH and PKG_CONFIG_PATH for upstream test suites in %%check
%define iso_test_ldpath \
_check_ldpath="$(pwd)/.libs" \
%if %{use_iso_deps} \
_check_pc_path="" \
for _dep in %{?libdep1} %{?libdep2} %{?libdep3} %{?iso_extra_deps}; do \
  [ -n "$_dep" ] || continue \
  _dep_libdir="%{srcbase}/${_dep}/%{_lib}" \
  _check_ldpath="${_check_ldpath}:${_dep_libdir}" \
  _check_pc_path="${_check_pc_path:+${_check_pc_path}:}${_dep_libdir}/pkgconfig" \
done \
export PKG_CONFIG_PATH="${_check_pc_path}${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}" \
%endif \
export LD_LIBRARY_PATH="${_check_ldpath}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
