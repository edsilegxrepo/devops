# ==============================================================================
# RPM Spec Template for Dual-Mode PHP PECL/Extension Packages (EL8+)
# ==============================================================================
#
# INSTRUCTIONS FOR CREATING A NEW PHP EXTENSION PACKAGE:
#   1. Copy this template and shared helpers into SPECS/ and SOURCES/:
#        cp /usr/src/packages/TEMPLATE/SPECS/pkg-php-template-xg.spec SPECS/php-pecl-<pecl_name>-xg.spec
#        cp /usr/src/packages/TEMPLATE/SOURCES/php-common.inc SOURCES/
#        # When linking isolated /opt/lib C libraries (use_iso_deps=1 or use_crypto=1):
#        cp /usr/src/packages/TEMPLATE/SOURCES/{iso-common.inc,pkg-isostrip.sh,pkg-checkiso.sh} SOURCES/
#        # When using the multi-backend crypto selector (use_crypto=1):
#        cp /usr/src/packages/TEMPLATE/SOURCES/crypto-common.inc SOURCES/
#   2. Set feature toggles below:
#        has_devel:        1 = ship -devel subpackage with headers under %%{php_incldir}/ext/%%{pecl_name}
#        has_pdo:          1 = emit %%php_requires_pdo_abi (for PDO driver extensions)
#        has_pecl_xml:     1 = install/package PECL package.xml in %%{pecl_xmldir}
#                              (set 0 for pure GitHub forge tarballs without package.xml)
#        use_iso_deps:     1 = link against isolated /opt/lib/<dep> C libraries via iso-common.inc
#                              (set libdep1/libpkg1, optional libdep2/libpkg2, iso_extra_deps,
#                               iso_forbidden_needed, iso_check_stems, and libsoname_regex)
#        use_crypto:       1 = enable multi-backend crypto_lib selector via crypto-common.inc
#                              (aws-lc default, openssl OS 3.5.x, openssl-cs /opt/lib/openssl soname 41)
#        with_docs:        (bcond) install PECL role="doc" files (default off)
#        with_tests:       (bcond) run upstream run-tests.php suite in %%check (default off)
#        with_iso_check:   1 = verify ELF DT_NEEDED/RPATH/ldd isolation via pkg-checkiso.sh
#                              (active when use_iso_deps=1 or use_crypto=1)
#   3. Replace all <placeholder> tags and place the upstream archive in SOURCES/.
#
# BUILD EXAMPLES:
#   rpmbuild -ba SPECS/php-pecl-<pecl_name>-xg.spec                                  # OS /usr PHP
#   rpmbuild -ba --with isolated SPECS/php-pecl-<pecl_name>-xg.spec                  # /opt/lib/php86
#   rpmbuild -ba --with isolated --define 'php_vertag 85' SPECS/php-pecl-<pecl_name>-xg.spec
#   rpmbuild -ba --with isolated --with tests SPECS/php-pecl-<pecl_name>-xg.spec     # run test suite
#   # Crypto backend override (when use_crypto = 1):
#   rpmbuild -ba --with isolated --define 'crypto_lib openssl' SPECS/php-pecl-<pecl_name>-xg.spec
#   rpmbuild -ba --with isolated --define 'crypto_lib openssl-cs' SPECS/php-pecl-<pecl_name>-xg.spec
#
# BEST PRACTICES & GOTCHAS (EL8 / EL9 / EL10):
#   - Keep %%bcond_with isolated ABOVE %%include %%{_sourcedir}/php-common.inc.
#   - When use_iso_deps=1 or use_crypto=1, include iso-common.inc BEFORE php-common.inc
#     so iso_strip_elf is defined and php-common.inc skips standalone __os_install_post.
#   - Never use %%{name} in Source0:/Patch*: filenames (use literal php-pecl-%%{pecl_name}
#     or %%{pecl_name}); in --with isolated mode %%{name} expands to php86-cs-*.
#   - Never use %%{?filter_setup} — it sets _use_internal_dependency_generator 0 and
#     silently disables %%__requires_exclude.
#   - Never use %%elif, %%bcond <name> <0|1>, or %%patchlist (unsupported on EL8 RPM 4.14).
#   - Guard php-pear BuildRequires and %%post/%%postun (%%{pecl_install}/%%{pecl_uninstall})
#     with %%if %%{without isolated} (php86-cs is built --without-pear).
#   - Always use %%{php_inidir}, %%{php_ztsinidir}, %%{php_extdir}, %%{php_ztsextdir},
#     %%{php_incldir}, %%{php_ztsincldir}, %%{pecl_xmldir}, %%{pecl_docdir}, %%{pecl_testdir}
#     (never hardcode /etc/php.d, /usr/lib64/php, or /usr/include/php).
#   - Namespace all virtual Provides and inter-extension deps with %%{php_pkg_prefix}.
#   - Escape literal %% as %%%% inside RPM # comments.
#   - Keep %%changelog in descending chronological order with non-empty descriptions.
# ==============================================================================

%bcond_with isolated
%bcond_with tests
%bcond_with docs

# Feature toggles (set BEFORE includes so iso-common.inc / crypto-common.inc load in order)
# Using %%{!?...} allows both in-file edits and rpmbuild --define overrides.
%{!?has_devel:%global has_devel           0}
%{!?has_pdo:%global has_pdo               0}
%{!?has_pecl_xml:%global has_pecl_xml     1}
%{!?use_iso_deps:%global use_iso_deps     0}
%{!?use_crypto:%global use_crypto         0}
%{!?with_iso_check:%global with_iso_check 1}

# Load iso-common.inc BEFORE php-common.inc when linking isolated /opt/lib C libraries
%if %{use_iso_deps} || %{use_crypto}
%include %{_sourcedir}/iso-common.inc
%global is_library        0
%global has_bins          0
%global has_mans          0
%global with_static       0
# Scan %%{buildroot} (PHP extensions live in %%{php_extdir}, not %%{_libdir})
%global iso_check_libdir  %{nil}
%endif

# Dual-mode PHP macro layer (defaults to php_vertag=86; override with --define 'php_vertag XX')
%include %{_sourcedir}/php-common.inc

# Dependent isolated C libraries (active when use_iso_deps = 1)
# libdepN = directory name under %%{srcbase} (e.g. libssh2, hiredis)
# libpkgN = pkg-config package name (e.g. libssh2, hiredis)
%global libdep1              %{nil}
%global libpkg1              %{nil}
%global libdep2              %{nil}
%global libpkg2              %{nil}
%global iso_extra_deps       %{nil}
%global iso_extra_pkgs       %{nil}
# Optional regex of forbidden DT_NEEDED SONAMEs (e.g. libssl\.so\.[0-9]+|libcrypto\.so\.[0-9]+)
%global iso_forbidden_needed %{nil}
# Optional space-separated SONAME stems checked against OS leaks (e.g. "libssh2")
%global iso_check_stems      %{nil}
# Regex of isolated SONAMEs to exclude from RPM auto-requires (e.g. libssh2\.so.*|pkgconfig\(libssh2\))
%global libsoname_regex      %{nil}

# Opt-in multi-backend crypto selector (aws-lc default, openssl OS 3.5.x, openssl-cs soname 41)
%if %{use_crypto}
%include %{_sourcedir}/crypto-common.inc
%if %{crypto_is_iso}
%global use_iso_deps         1
%global iso_extra_deps       %{?iso_extra_deps} %{crypto_dep}
%global iso_extra_pkgs       %{?iso_extra_pkgs} %{crypto_pc}
%endif
%if "%{?crypto_forbidden_needed}" != ""
%if "%{?iso_forbidden_needed}" != ""
%global iso_forbidden_needed %{iso_forbidden_needed}|%{crypto_forbidden_needed}
%else
%global iso_forbidden_needed %{crypto_forbidden_needed}
%endif
%endif
%if "%{?crypto_check_stems}" != ""
%global iso_check_stems      %{?iso_check_stems} %{crypto_check_stems}
%endif
%endif

# Exclude isolated dependency SONAMEs (and empty EL10 perl(:MODULE_COMPAT_)) from auto-requires
%if %{use_iso_deps} || %{use_crypto}
%if "%{?libsoname_regex}" != ""
%global __requires_exclude ^(%{libsoname_regex}|perl\\(:MODULE_COMPAT_.*)( .*|$)
%else
%global __requires_exclude ^perl\\(:MODULE_COMPAT_.*$
%endif
%if %{use_crypto} && "%{?crypto_soname_regex}" != ""
%global __requires_exclude %{__requires_exclude}|^%{crypto_soname_regex}
%endif
%endif

# Extension identity (never derive Source/Patch filenames from %%{name})
%global pecl_name   <pecl_name>
%global pie_vend    pecl
%global pie_proj    %{pecl_name}
%global src_dir     %{pecl_name}-%{version}
%global ini_name    40-%{pecl_name}.ini
%if %{has_pecl_xml}
%global _configure  ../%{src_dir}/configure
%else
%global _configure  ../configure
%endif
# Optional compile-time version check macro from PHP header (adjust symbol/file in %%prep)
%global ver_macro   PHP_%(echo %{pecl_name} | tr '[:lower:]-' '[:upper:]_')_VERSION
# Optional extra configure flags (e.g. --with-<pecl_name>=%%{srcbase}/<libdep1> --with-libdir=%%{_lib})
%global ext_configure_flags %{nil}
# Optional space-separated extensions to load during %%check when --with tests is enabled
%global test_modules %{nil}

Name:           %{php_pkg_prefix}-pecl-%{pecl_name}
Version:        <version>
Release:        <release_num>.php%{__phptag}%{?dist}.%{__channel}
Summary:        <summary>
License:        <license>
URL:            https://pecl.php.net/package/%{pecl_name}
Source0:        https://pecl.php.net/get/%{pecl_name}-%{version}.tgz
Source96:       php-common.inc
%if %{use_crypto}
Source95:       crypto-common.inc
%endif
%if %{use_iso_deps} || %{use_crypto}
Source97:       iso-common.inc
Source98:       pkg-isostrip.sh
Source99:       pkg-checkiso.sh
%endif
# Patch filenames MUST NOT use %%{name} (use literal php-pecl-%%{pecl_name}-*.patch)
# Patch0:       php-pecl-%%{pecl_name}-fix.patch

BuildRequires:  make
# php-common.inc defines dtsprefix (gcc-toolset-14- on EL8/EL9, empty on EL10+)
# and enables gcc-toolset-14 automatically in %%___build_pre.
BuildRequires:  %{?dtsprefix}gcc
# Emits BuildRequires: %%{php_pkg_prefix}-devel (+ %%{php_pkg_prefix}-pear in OS mode)
%php_buildrequires
%if %{use_iso_deps}
%if "%{?libdep1}" != ""
BuildRequires:  %{libdep1}%{_suffix}-devel
%endif
%if "%{?libdep2}" != ""
BuildRequires:  %{libdep2}%{_suffix}-devel
%endif
%endif
%if %{use_crypto}
%crypto_buildrequires
%endif
# Inter-extension build dependencies MUST use %%{php_pkg_prefix}-*:
# BuildRequires: %%{php_pkg_prefix}-pecl-igbinary-devel

# Emits Requires: %%{php_pkg_prefix}(zend-abi) = ... and %%{php_pkg_prefix}(api) = ...
%php_requires_abi
%if %{has_pdo}
%php_requires_pdo_abi
%endif
%if %{use_iso_deps}
%if "%{?libdep1}" != ""
Requires:       %{libdep1}%{_suffix}-libs%{?_isa}
%endif
%if "%{?libdep2}" != ""
Requires:       %{libdep2}%{_suffix}-libs%{?_isa}
%endif
%endif
%if %{use_crypto}
%crypto_requires
%endif

# Namespaced virtual Provides (extension / PECL / PIE)
Provides:       %{php_pkg_prefix}-%{pecl_name} = %{version}
Provides:       %{php_pkg_prefix}-%{pecl_name}%{?_isa} = %{version}
Provides:       %{php_pkg_prefix}-pecl(%{pecl_name}) = %{version}
Provides:       %{php_pkg_prefix}-pecl(%{pecl_name})%{?_isa} = %{version}
Provides:       %{php_pkg_prefix}-pie(%{pie_vend}/%{pie_proj}) = %{version}

%description
<description>

Package built for PHP %(%{__php} -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || echo %{php_version}).

%if %{has_devel}
%package devel
Summary:        Development headers for %{name}
Requires:       %{name}%{?_isa} = %{version}-%{release}
Requires:       %{php_pkg_prefix}-devel%{?_isa}
Provides:       %{php_pkg_prefix}-pecl-%{pecl_name}-devel = %{version}-%{release}
Provides:       %{php_pkg_prefix}-pecl-%{pecl_name}-devel%{?_isa} = %{version}-%{release}

%description devel
These are the files needed to compile extensions using %{name}.
%endif


%prep
%if %{has_pecl_xml}
%setup -qc
# Drop non-doc LICENSE role mismatch common in PECL package.xml
[ -f package.xml ] && sed -e '/LICENSE/s/role="doc"/role="src"/' -i package.xml || :
cd %{src_dir}
%else
%autosetup -p1 -n %{src_dir}
%endif

# Apply patches manually when has_pecl_xml=1 (%%autosetup applies Patch*: automatically when has_pecl_xml=0):
# %%patch -P0 -p1

# Sanity check: verify upstream header version matches spec Version
%php_check_version php_%{pecl_name}.h %{ver_macro}

%if %{has_pecl_xml}
cd ..
%endif

# Create module configuration file
cat > %{ini_name} << 'EOF'
; Enable %{pecl_name} extension module
extension=%{pecl_name}.so
EOF

mkdir -p NTS
%if %{with_zts}
mkdir -p ZTS
%endif


%build
%if %{use_iso_deps}
%php_iso_setup_env
%endif

%if %{has_pecl_xml}
cd %{src_dir}
%endif
%{__phpize}
%php_prep_makefile

%if %{has_pecl_xml}
cd ../NTS
%else
cd NTS
%endif
%configure \
    %{?ext_configure_flags} \
    --with-php-config=%{__phpconfig}
%make_build

%if %{with_zts}
cd ../ZTS
%configure \
    %{?ext_configure_flags} \
    --with-php-config=%{__ztsphpconfig}
%make_build
%endif


%install
%php_clean_buildroot

%make_install -C NTS
install -D -p -m 0644 %{ini_name} %{buildroot}%{php_inidir}/%{ini_name}

%if %{has_pecl_xml}
install -D -p -m 0644 package.xml %{buildroot}%{pecl_xmldir}/%{name}.xml
%endif

%if %{with_zts}
%make_install -C ZTS
install -D -p -m 0644 %{ini_name} %{buildroot}%{php_ztsinidir}/%{ini_name}
%endif

%if %{has_pecl_xml} && %{with docs}
%php_install_pecl_docs %{src_dir}
%endif

%if %{has_pecl_xml} && %{has_devel}
%php_install_pecl_tests %{src_dir}
%endif

# Strip extension DSOs and remove libtool/static artifacts when using iso-common.inc
%if %{use_iso_deps}
%php_strip_ext
%endif


%check
%if %{use_iso_deps} && %{with_iso_check}
%iso_check_elf
%endif

# Minimal load test for NTS (and ZTS) extension
%php_check_load

%if %{with tests}
%if %{has_pecl_xml}
cd %{src_dir}
_ext_path="${PWD}/../NTS/modules/%{pecl_name}.so"
%else
_ext_path="${PWD}/NTS/modules/%{pecl_name}.so"
%endif
_mods=""
for _m in %{?test_modules}; do
    [ -f "%{php_extdir}/${_m}.so" ] && _mods="${_mods} -d extension=${_m}.so"
done
TEST_PHP_EXECUTABLE=%{__php} \
TEST_PHP_ARGS="-n ${_mods} -d extension=${_ext_path}" \
NO_INTERACTION=1 \
REPORT_EXIT_STATUS=1 \
%{__php} -n run-tests.php --show-diff
%endif


# Note: PECL XML registration scriptlets are omitted in --with isolated mode
# because isolated php86-cs is built --without-pear.
%if %{without isolated} && %{has_pecl_xml}
%post
%{pecl_install} %{pecl_xmldir}/%{name}.xml >/dev/null || :

%postun
if [ $1 -eq 0 ]; then
    %{pecl_uninstall} %{pecl_name} >/dev/null || :
fi
%endif


%files
%if %{has_pecl_xml}
%license %{src_dir}/LICENSE
%{pecl_xmldir}/%{name}.xml
%if %{with docs}
%doc %{pecl_docdir}/%{pecl_name}
%endif
%else
%license LICENSE
%endif

%config(noreplace) %{php_inidir}/%{ini_name}
%{php_extdir}/%{pecl_name}.so

%if %{with_zts}
%config(noreplace) %{php_ztsinidir}/%{ini_name}
%{php_ztsextdir}/%{pecl_name}.so
%endif

%if %{has_devel}
%files devel
%if %{has_pecl_xml}
%doc %{pecl_testdir}/%{pecl_name}
%endif
%{php_incldir}/ext/%{pecl_name}
%if %{with_zts}
%{php_ztsincldir}/ext/%{pecl_name}
%endif
%endif


%changelog
* <changelog_date> <maintainer> - <version>-<release_num>
- Initial dual-mode PHP extension release via pkg-php-template-xg.spec
