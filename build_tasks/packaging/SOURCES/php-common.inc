# ==============================================================================
# File:          /usr/src/packages/TEMPLATE/SOURCES/php-common.inc
# Purpose:       Shared dual-mode RPM macro layer for PHP PECL/extension specs.
#                Default (OS mode):  targets /usr PHP (php-*, php-devel,
#                                    /usr/lib64/php*/modules, /etc/php*.d).
#                --with isolated:    targets /opt/lib/php%%{php_vertag}
#                                    (php%%{php_vertag}-cs-*, php%%{php_vertag}-cs-devel,
#                                    /opt/lib/php%%{php_vertag}/...).
#
# Usage (at top of spec, BEFORE Name/BuildRequires/Requires):
#   %%bcond_with isolated
#   # Optional (if extension links /opt/lib C libraries):
#   %%include %%{_sourcedir}/iso-common.inc
#   %%include %%{_sourcedir}/php-common.inc
#   # Optional override for non-8.6 PHP (e.g. --define 'php_vertag 85'):
#   # defaults to php_vertag=86
#
# Exports:
#   php_vertag       Target PHP short tag (default: 86)
#   php_pkg_prefix   '%%{?scl_prefix}php' (OS) | 'php%%{php_vertag}%%{_suffix}' (isolated)
#   php_prefix_dir   '/usr' (OS)             | '%%{srcbase}/php%%{php_vertag}' (isolated)
#   __phptag         PHP short version tag (%%{php_vertag} in isolated; derived from php_version in OS mode)
#   with_zts         1 when target PHP defines %%{?__ztsphp} (unless --without zts), else 0
#
# In --with isolated mode, also remaps all standard Remi/Fedora PHP macros
# (php_core_api, php_zend_api, php_pdo_api, php_version, php_extdir,
#  php_ztsextdir, php_inidir, php_ztsinidir, php_incldir, php_ztsincldir,
#  __php, __ztsphp, __phpize, __ztsphpize, __phpconfig, __ztsphpconfig,
#  pecl_xmldir, pecl_docdir, pecl_testdir) to macros.php%%{php_vertag}.
#
# Helper macros:
#   %%php_buildrequires          Emits BuildRequires: %%{php_pkg_prefix}-devel (+ php-pear in OS mode)
#   %%php_requires_abi           Emits zend-abi + api Requires for %%{php_pkg_prefix}
#   %%php_requires_pdo_abi       Emits pdo-abi Requires for %%{php_pkg_prefix}
#   %%php_iso_setup_env          Runs %%iso_setup_env, unsets LIBS, appends system PKG_CONFIG_PATH
#   %%php_prep_makefile          Rewrites INSTALL_ROOT -> DESTDIR in Makefile.global
#   %%php_clean_buildroot        Safely removes %%{buildroot} (refuses critical system paths)
#   %%php_strip_ext              Strips NTS/ZTS extension DSOs & removes .la/.a via SOURCE98
#   %%php_check_load [mod]       Minimal --no-php-ini load smoke test (NTS + ZTS)
#   %%php_check_version hdr mac  Verifies upstream #define macro matches %%{version}
#   %%php_install_pecl_docs [d]  Installs role="doc" files from package.xml
#   %%php_install_pecl_tests [d] Installs role="test" files from package.xml
# ==============================================================================

%global _build_id_links none
%global debug_package %{nil}
%global __channel xg
# PHP extensions ship no Perl modules; prevent EL10 perlcompat.attr from emitting
# empty perl(:MODULE_COMPAT_) Requires when perl macros are undefined.
%global __perlcompat_exclude_path .*

# Build PHP extensions with GCC 14+ across all EL releases
# (gcc-toolset-14 on EL8/EL9; native GCC 14+ on EL10+).
%if 0%{?rhel} >= 10 || 0%{?__osid} >= 10
%global dtsprefix        %{nil}
%global dtsenable        %{nil}
%else
%global dtsprefix        gcc-toolset-14-
%global dtsenable        source scl_source enable gcc-toolset-14 || :
%global ___build_pre     %{___build_pre}; source scl_source enable gcc-toolset-14 || :
%endif

# iso-common.inc defines with_tests/with_docs as 0 when unset, which makes RPM's
# %%{with tests}/%%{with docs} evaluate TRUE (definedness test); clear unless passed.
%{!?_with_tests:%undefine with_tests}
%{!?_with_docs:%undefine with_docs}

%{!?php_vertag:%global php_vertag 86}

%if %{with isolated}
# Ensure isolation base macros exist even for pure PECL extensions that do not
# include iso-common.inc directly (extensions with C deps should still include
# iso-common.inc BEFORE php-common.inc to get iso_setup_env / iso_check_elf).
%{!?srcbase:%include %{_sysconfdir}/rpm/includes/macros-cs.inc}

# Target isolated PHP tree (macros supplied by php%%{php_vertag}%%{_suffix}-devel)
%global php_prefix_dir   %{srcbase}/php%{php_vertag}
%global php_pkg_prefix   php%{php_vertag}%{_suffix}
%global __phptag         %{php_vertag}

# Fail fast if macros.php%%{php_vertag} is missing instead of emitting empty macros
%if "%{expand:%%{?php%{php_vertag}_core_api}}" == ""
%{error:macros.php%{php_vertag} not found; install php%{php_vertag}%{_suffix}-devel}
%endif

# Standalone defaults for pure PECL extensions that do not include iso-common.inc
# (detected via iso_strip_elf, which is defined exclusively by iso-common.inc).
%if %{!?iso_strip_elf:1}%{?iso_strip_elf:0}
%global __brp_check_rpaths if [ -x /usr/lib/rpm/check-rpaths ]; then _rpath_log=$(mktemp); _rc=0; QA_RPATHS=0x0002 /usr/lib/rpm/check-rpaths 2>"$_rpath_log" || _rc=$?; grep -Ev "^WARNING 0002: .* contains an invalid rpath '%{srcbase}/" "$_rpath_log" >&2 || :; rm -f "$_rpath_log"; [ "$_rc" -eq 0 ]; fi
%global __os_install_post \
    /usr/lib/rpm/brp-compress %{php_prefix_dir}\
    /usr/lib/rpm/brp-strip /usr/bin/strip\
    /usr/lib/rpm/brp-strip-comment-note /usr/bin/strip /usr/bin/objdump\
    %{?__brp_check_rpaths}\
    %{nil}
%global __libsymlink_exclude_path %{?__libsymlink_exclude_path:%{__libsymlink_exclude_path}|}^%{srcbase}/.*$
%endif

%global php_core_api     %{expand:%%{?php%{php_vertag}_core_api}}
%global php_zend_api     %{expand:%%{?php%{php_vertag}_zend_api}}
%global php_pdo_api      %{expand:%%{?php%{php_vertag}_pdo_api}}
%global php_version      %{expand:%%{?php%{php_vertag}_version}}

%global php_extdir       %{expand:%%{?php%{php_vertag}_extdir}}
%global php_ztsextdir    %{expand:%%{?php%{php_vertag}_ztsextdir}}
%global php_inidir       %{expand:%%{?php%{php_vertag}_inidir}}
%global php_ztsinidir    %{expand:%%{?php%{php_vertag}_ztsinidir}}
%global php_incldir      %{expand:%%{?php%{php_vertag}_incldir}}
%global php_ztsincldir   %{expand:%%{?php%{php_vertag}_ztsincldir}}

%global __php            %{expand:%%{?__php%{php_vertag}}}
%global __phpize         %{expand:%%{?__phpize%{php_vertag}}}
%global __phpconfig      %{expand:%%{?__phpconfig%{php_vertag}}}
%if "%{expand:%%{?__ztsphp%{php_vertag}}}" != ""
%global __ztsphp         %{expand:%%{?__ztsphp%{php_vertag}}}
%global __ztsphpize      %{expand:%%{?__ztsphpize%{php_vertag}}}
%global __ztsphpconfig   %{expand:%%{?__ztsphpconfig%{php_vertag}}}
%else
%undefine __ztsphp
%undefine __ztsphpize
%undefine __ztsphpconfig
%endif

%global pecl_xmldir      %{expand:%%{?pecl%{php_vertag}_xmldir}}
%global pecl_docdir      %{php_prefix_dir}/share/doc/pecl
%global pecl_testdir     %{php_prefix_dir}/share/tests/pecl

# Keep isolated extension .so provides out of the global RPM namespace
%if "%{?__provides_exclude_from}" != ""
%global __provides_exclude_from %{__provides_exclude_from}|^%{php_prefix_dir}/.*$
%else
%global __provides_exclude_from ^%{php_prefix_dir}/.*$
%endif

%define php_buildrequires \
BuildRequires: %{php_pkg_prefix}-devel

%else
%global php_prefix_dir   /usr
%global php_pkg_prefix   %{?scl_prefix}php
%global __phptag         %(echo %{php_version} | sed 's|[^0-9]||g' | colrm 3)

%define php_buildrequires \
BuildRequires: %{php_pkg_prefix}-devel \
BuildRequires: %{php_pkg_prefix}-pear
%endif

# Evaluated after __ztsphp is finalized for the target PHP runtime
%global with_zts 0%{!?_without_zts:%{?__ztsphp:1}}

# ------------------------------------------------------------------------------
# Shared DRY Helper Macros
# ------------------------------------------------------------------------------
%define php_requires_abi \
Requires: %{php_pkg_prefix}(zend-abi) = %{php_zend_api} \
Requires: %{php_pkg_prefix}(api) = %{php_core_api}

%define php_requires_pdo_abi \
Requires: %{php_pkg_prefix}(pdo-abi) = %{php_pdo_api}

%define php_iso_setup_env \
%{iso_setup_env} \
unset LIBS \
export PKG_CONFIG_PATH="${PKG_CONFIG_PATH:+${PKG_CONFIG_PATH}:}%{_prefix_sys}/%{_lib}/pkgconfig:%{_prefix_sys}/share/pkgconfig" \
%{nil}

%define php_prep_makefile \
if [ -f Makefile.global ]; then _mkglobal=Makefile.global; else _mkglobal=build/Makefile.global; fi \
sed -e 's/INSTALL_ROOT/DESTDIR/' -i "${_mkglobal}" \
%{nil}

%define php_clean_buildroot \
case "%{buildroot}" in \
  ""|"/"|"."|".."|"/bin"|"/boot"|"/dev"|"/etc"|"/home"|"/lib"|"/lib64"|"/opt"|"/proc"|"/root"|"/run"|"/sbin"|"/sys"|"/tmp"|"/usr"|"/var") \
    echo "ERROR: Refusing unsafe buildroot path '%{buildroot}'" >&2; exit 1 ;; \
  *) \
    [ -d "%{buildroot}" ] && rm -rf -- "%{buildroot}" || : ;; \
esac \
%{nil}

%define php_strip_ext \
bash %{SOURCE98} \\\
  --extra-dir "%{buildroot}%{php_extdir}" \\\
%if %{with_zts} \
  --extra-dir "%{buildroot}%{php_ztsextdir}" \\\
%endif \
  --remove-la \\\
  --remove-a \
%{nil}

%define php_check_load() \
%{__php} --no-php-ini \\\
  --define extension_dir="%{buildroot}%{php_extdir}" \\\
  --define extension="%{?1}%{!?1:%{pecl_name}}.so" \\\
  --modules | grep '^%{?1}%{!?1:%{pecl_name}}$' \
%if %{with_zts} \
%{__ztsphp} --no-php-ini \\\
  --define extension_dir="%{buildroot}%{php_ztsextdir}" \\\
  --define extension="%{?1}%{!?1:%{pecl_name}}.so" \\\
  --modules | grep '^%{?1}%{!?1:%{pecl_name}}$' \
%endif \
%{nil}

%define php_check_version() \
if [ -f "%1" ]; then \
  _extver=$(sed -n '/#define %2/{s/.*[[:space:]]\\+"//;s/".*$//;p}' "%1") \
  if [ -n "${_extver}" ] && [ "x${_extver}" != "x%{version}" ]; then \
    echo "ERROR: Upstream version is ${_extver}, expecting %{version}" >&2 \
    exit 1 \
  fi \
fi \
%{nil}

%define php_install_pecl_docs() \
for _f in $(grep 'role="doc"' package.xml | sed -e 's/^.*name="//;s/".*$//'); do \
  [ -f "%{?1:%{1}/}${_f}" ] && install -D -p -m 0644 "%{?1:%{1}/}${_f}" "%{buildroot}%{pecl_docdir}/%{pecl_name}/${_f}" || : \
done \
%{nil}

%define php_install_pecl_tests() \
for _f in $(grep 'role="test"' package.xml | sed -e 's/^.*name="//;s/".*$//'); do \
  [ -f "%{?1:%{1}/}tests/${_f}" ] && install -D -p -m 0644 "%{?1:%{1}/}tests/${_f}" "%{buildroot}%{pecl_testdir}/%{pecl_name}/tests/${_f}" || : \
  [ -f "%{?1:%{1}/}${_f}" ]       && install -D -p -m 0644 "%{?1:%{1}/}${_f}"       "%{buildroot}%{pecl_testdir}/%{pecl_name}/${_f}" || : \
done \
%{nil}
