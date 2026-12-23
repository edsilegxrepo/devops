# ==============================================================================
# RPM Spec Template for Isolated C/C++ Packages (Autotools + /opt/lib Prefix)
# ==============================================================================
#
# INSTRUCTIONS FOR CREATING A NEW ISOLATED C/C++ PACKAGE:
#   1. Copy this template and shared helpers into SPECS/ and SOURCES/:
#        cp /usr/src/packages/TEMPLATE/SPECS/pkg-c-isolation-template-xg.spec SPECS/<name>-xg.spec
#        cp /usr/src/packages/TEMPLATE/SOURCES/{iso-common.inc,pkg-isostrip.sh,pkg-checkiso.sh} SOURCES/
#   2. Set feature toggles below:
#        is_library:    1 = package ships isolated shared libs + headers (-libs / -devel)
#                       0 = consumer binary/application only (no -libs / -devel subpackages)
#        has_bins:      1 = package installs executables into %%{_bindir}
#        has_mans:      1 = package installs man pages into %%{_mandir}
#        use_iso_deps:  1 = link against dependent isolated libraries under %%{srcbase}
#                           (configure libdep1/libpkg1, optional libdep2/libpkg2,
#                            iso_extra_deps, iso_forbidden_needed, iso_check_stems)
#        use_crypto:    1 = enable multi-backend crypto_lib selector via crypto-common.inc
#                           (aws-lc default, openssl OS 3.5.x, openssl-cs /opt/lib/openssl soname 41)
#        use_bsymbolic:   1 = pass -Wl,-Bsymbolic (opt-in; keep 0 for C++ RTTI/interposition)
#        with_static:     1 = package static archives (*.a) in -devel
#        with_docs:       1 = build and package -doc subpackage (set doc_pkg_files)
#        with_iso_check:  1 = verify ELF DT_NEEDED/RPATH/ldd isolation via pkg-checkiso.sh in %%check
#        with_tests:      1 = enable upstream %%make_build check test suite in %%check
#        with_symlink:    1 = symlink installed binaries into %%{_prefix_local}/bin (from macros-cs.inc)
#   3. Set libsoname_regex to exclude this package's own isolated SONAMEs (when
#      shipping binaries) AND any use_iso_deps dependent SONAMEs from RPM auto-requires.
#   4. Replace all <placeholder> tags and place upstream archive in SOURCES/.
#
# CRYPTO BUILD EXAMPLES (when use_crypto = 1):
#   rpmbuild -ba SPECS/<name>-xg.spec                                           # aws-lc (default)
#   rpmbuild -ba --define 'crypto_lib openssl' SPECS/<name>-xg.spec             # OS OpenSSL 3.5.x
#   rpmbuild -ba --define 'crypto_lib openssl-cs' SPECS/<name>-xg.spec          # /opt/lib/openssl (soname 41)
#   rpmbuild -ba --define 'crypto_lib openssl-cs' --define 'crypto_pc openssl' SPECS/<name>-xg.spec
#
# ISOLATION ARCHITECTURE:
#   - Includes %%{_sourcedir}/iso-common.inc (which loads %%{_sysconfdir}/rpm/includes/macros-cs.inc):
#       _suffix=-cs, srcbase=/opt/lib, _prefix_sys=/usr, _prefix_local=/usr/local, with_symlink=0
#   - Redefines %%_prefix to %%{srcprefix} (/opt/lib/<srcname>) so %%configure,
#     %%{_bindir}, %%{_libdir}, %%{_includedir}, and %%{_mandir} target the isolated prefix.
#     (Any host tool macros defined afterward, e.g. %%__python3, must use %%{_prefix_sys}/bin/...)
#   - Excludes %%{srcprefix} from RPM auto-provides and excludes isolated SONAMEs
#     from RPM auto-requires so isolated libraries never collide with OS packages.
#   - Uses %%iso_clean_buildroot, %%iso_setup_env, %%iso_strip_elf (Source98: pkg-isostrip.sh),
#     %%iso_check_elf (Source99: pkg-checkiso.sh), and %%iso_test_ldpath from iso-common.inc,
#     with QA_RPATHS=0x0002 allowing %%{srcbase}/* while keeping relative/empty/'..' fatal.
# ==============================================================================

%global _build_id_links none
%global debug_package %{nil}

# Common isolation directives, defaults, and lifecycle macros (loads macros-cs.inc)
%include %{_sourcedir}/iso-common.inc

# Feature toggles (overriding defaults as needed)
%global is_library      1
%global has_bins        1
%global has_mans        1
%global use_iso_deps    0
%global use_crypto      0
%global use_bsymbolic   0
%global with_static     0
%global with_docs       0
%global with_iso_check  1
%global with_tests      0
# Override macros-cs.inc with_symlink (0 = isolated prefix only, 1 = symlink bins to %%{_prefix_local}/bin)
# %%define with_symlink 1

# Isolation Prefix, Files & Naming
%global srcname         <name>
%global srcprefix       %{srcbase}/%{srcname}
%define _prefix         %{srcprefix}
%global license_file    LICENSE
%global doclist         README.md
# Space-separated doc files/dirs installed into %%{_docdir}/%%{name} when with_docs = 1
%global doc_pkg_files   README.md

# Prevent RPM from advertising isolated libraries as system packages or
# auto-requiring isolated SONAMEs, internal pkgconfig(<name>*), or EL10 empty perl(:MODULE_COMPAT_)
%global __provides_exclude_from ^%{srcprefix}/.*$
%global libsoname_regex <libsoname_regex>
%if %{is_library}
%if "%{?libsoname_regex}" != ""
%global __requires_exclude ^(%{libsoname_regex}|pkgconfig\\(%{srcname}.*\\)|perl\\(:MODULE_COMPAT_.*)$
%else
%global __requires_exclude ^(pkgconfig\\(%{srcname}.*\\)|perl\\(:MODULE_COMPAT_.*)$
%endif
%else
%if "%{?libsoname_regex}" != ""
%global __requires_exclude ^(%{libsoname_regex}|perl\\(:MODULE_COMPAT_.*)$
%else
%global __requires_exclude ^perl\\(:MODULE_COMPAT_.*$
%endif
%endif

# Dependent isolated libraries (active when use_iso_deps = 1)
# libdepN = directory name under %%{srcbase} (e.g. sqlite, openssl)
# libpkgN = pkg-config package name (e.g. sqlite3, openssl)
# iso_extra_deps = optional extra directory names under %%{srcbase} for transitive rpath/pkgconfig
%global libdep1         <libdep1>
%global libpkg1         <libpkg1>
%global libdep2         <libdep2>
%global libpkg2         <libpkg2>
%global iso_extra_deps  %{nil}
# Optional regex of forbidden DT_NEEDED SONAMEs (e.g. libssl\.so\.[0-9]+|libcrypto\.so\.[0-9]+)
%global iso_forbidden_needed %{nil}
# Optional space-separated SONAME stems checked against OS leaks (e.g. "libssl libcrypto" for aws-lc)
%global iso_check_stems %{nil}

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
%if "%{?crypto_soname_regex}" != ""
%global __requires_exclude   %{?__requires_exclude:%{__requires_exclude}|}^%{crypto_soname_regex}
%endif
%endif

# Package Metadata
Name:           %{srcname}%{_suffix}
Version:        <version>
Release:        <release_num>%{?dist}.%{__channel}
Summary:        <summary>
Group:          System Environment/Libraries
License:        <license>
URL:            <url>
Source0:        %{srcname}-%{version}.tar.gz
%if %{use_crypto}
Source96:       crypto-common.inc
%endif
Source97:       iso-common.inc
Source98:       pkg-isostrip.sh
Source99:       pkg-checkiso.sh

BuildRequires:  make
BuildRequires:  binutils
BuildRequires:  gcc
BuildRequires:  gcc-c++
BuildRequires:  autoconf
BuildRequires:  automake
BuildRequires:  libtool
BuildRequires:  pkgconfig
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

%if %{is_library}
Requires:       %{name}-libs%{?_isa} = %{version}-%{release}
%endif
%if %{use_iso_deps}
%if "%{?libdep1}" != ""
Requires:       %{libdep1}%{_suffix}-libs%{?_isa}
%endif
%if "%{?libdep2}" != ""
Requires:       %{libdep2}%{_suffix}-libs%{?_isa}
%endif
%endif
%if %{use_crypto} && ! %{is_library}
%crypto_requires
%endif

%description
<description>

%if %{is_library}
%package libs
Summary:        Shared libraries for %{name}
Group:          System Environment/Libraries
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

%description libs
This package contains the isolated shared libraries for %{srcname}
installed under %{srcprefix}/%{_lib}.

%package devel
Summary:        Development headers and pkg-config files for %{name}
Group:          Development/Libraries
Requires:       %{name}-libs%{?_isa} = %{version}-%{release}
Requires:       pkgconfig
%if %{use_iso_deps}
%if "%{?libdep1}" != ""
Requires:       %{libdep1}%{_suffix}-devel
%endif
%if "%{?libdep2}" != ""
Requires:       %{libdep2}%{_suffix}-devel
%endif
%endif

%description devel
This package contains the header files, pkg-config metadata, and development
libraries for developing applications against isolated %{srcname}.
%endif

%if %{with_docs}
%package doc
Summary:        Documentation for %{name}
Group:          Documentation
BuildArch:      noarch

%description doc
This package contains documentation files for %{srcname}.
%endif


%prep
%autosetup -p1 -n %{srcname}-%{version}


%build
%iso_setup_env

_conf_flags="--disable-dependency-tracking"
%if %{is_library} && ! %{with_static}
_conf_flags="${_conf_flags} --disable-static"
%endif

%configure ${_conf_flags}

%make_build


%install
%iso_clean_buildroot

%make_install

%iso_strip_elf

%if %{with_docs}
if [ -n "%{?doc_pkg_files}" ]; then
  install -d -m0755 "%{buildroot}%{_docdir}/%{name}"
  cp -a %{doc_pkg_files} "%{buildroot}%{_docdir}/%{name}/"
fi
%endif

# Optional convenience symlinks into %%{_prefix_local}/bin (controlled by macros-cs.inc with_symlink)
%if %{has_bins} && %{with_symlink}
: > symlinks.files
if [ -d "%{buildroot}%{_bindir}" ]; then
  install -d -m0755 %{buildroot}%{_prefix_local}/bin
  for _bin in %{buildroot}%{_bindir}/*; do
    [ -e "$_bin" ] || continue
    _bname="$(basename "$_bin")"
    ln -sf "%{_bindir}/${_bname}" "%{buildroot}%{_prefix_local}/bin/${_bname}"
    echo "%{_prefix_local}/bin/${_bname}" >> symlinks.files
  done
fi
%endif


%if %{with_iso_check} || %{with_tests}
%check
%if %{with_iso_check}
%iso_check_elf
%endif

%if %{with_tests}
%iso_test_ldpath
%make_build check
%endif
%endif


# Note: %%post/%%postun ldconfig is intentionally omitted; isolated libraries under
# %%{srcbase}/<name>/%%{_lib} are not in /etc/ld.so.conf and resolve via DT_RPATH.


%if %{has_bins} && %{with_symlink}
%files -f symlinks.files
%else
%files
%endif
%dir %{srcbase}
%dir %{srcprefix}
%license %{license_file}
%doc %{doclist}
%if %{has_bins}
%{_bindir}/*
%endif
%if %{has_mans}
%{_mandir}/man?/*
%endif

%if %{is_library}
%files libs
%dir %{srcbase}
%dir %{srcprefix}
%dir %{_libdir}
%{_libdir}/*.so.*

%files devel
%dir %{_includedir}
%{_includedir}/*
%{_libdir}/*.so
%dir %{_libdir}/pkgconfig
%{_libdir}/pkgconfig/*.pc
%if %{with_static}
%{_libdir}/*.a
%endif
%endif

%if %{with_docs}
%files doc
%dir %{_docdir}/%{name}
%{_docdir}/%{name}/*
%endif


%changelog
* <changelog_date> <maintainer> - <version>-<release_num>
- Initial isolated package release
