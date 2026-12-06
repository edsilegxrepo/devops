# ==============================================================================
# RPM Spec Template for Isolated C/C++ Packages (Autotools + /opt/lib Prefix)
# ==============================================================================
#
# INSTRUCTIONS FOR CREATING A NEW ISOLATED C/C++ PACKAGE:
#   1. Copy this template to SPECS/<name>-xg.spec:
#        cp /usr/src/packages/TEMPLATE/SPECS/pkg-c-isolation-template-xg.spec SPECS/<name>-xg.spec
#   2. Set feature toggles below:
#        is_library:    1 = package ships isolated shared libs + headers (-libs / -devel)
#                       0 = consumer binary/application only (no -libs / -devel subpackages)
#        has_bins:      1 = package installs executables into %%{_bindir}
#        has_mans:      1 = package installs man pages into %%{_mandir}
#        use_iso_deps:  1 = link against dependent isolated libraries under %%{srcbase}
#                           (configure libdep1/libpkg1 and optional libdep2/libpkg2)
#        use_bsymbolic: 1 = pass -Wl,-Bsymbolic (opt-in; keep 0 for C++ RTTI/interposition)
#        with_static:     1 = package static archives (*.a) in -devel
#        with_docs:       1 = build and package -doc subpackage (set doc_pkg_files)
#        with_iso_check:  1 = verify ELF RPATH/RUNPATH and ldd isolation in %%check
#        with_tests:      1 = enable upstream %%make_build check test suite in %%check
#        with_symlink:    1 = symlink installed binaries into %%{_prefix_local}/bin (from macros-cs.inc)
#   3. Set libsoname_regex to exclude this package's own isolated SONAMEs (when
#      shipping binaries) AND any use_iso_deps dependent SONAMEs from RPM auto-requires.
#   4. Replace all <placeholder> tags and place upstream archive in SOURCES/.
#
# ISOLATION ARCHITECTURE:
#   - Includes %%{_sysconfdir}/rpm/includes/macros-cs.inc:
#       _suffix=-cs, srcbase=/opt/lib, _prefix_sys=/usr, _prefix_local=/usr/local, with_symlink=0
#   - Redefines %%_prefix to %%{srcprefix} (/opt/lib/<srcname>) so %%configure,
#     %%{_bindir}, %%{_libdir}, %%{_includedir}, and %%{_mandir} target the isolated prefix.
#     (Any host tool macros defined afterward, e.g. %%__python3, must use %%{_prefix_sys}/bin/...)
#   - Excludes %%{srcprefix} from RPM auto-provides and excludes isolated SONAMEs
#     from RPM auto-requires so isolated libraries never collide with OS packages.
#   - Configures brp-check-rpaths with QA_RPATHS=0x0002 (allowing /opt/lib/* while
#     keeping relative, empty, and '..' RPATHs fatal) plus an explicit %%{srcbase}/
#     RPATH/RUNPATH allowlist in %%install so binaries/libs resolve without ld.so.conf.
# ==============================================================================

%global _build_id_links none
# Allow 0x0002 (non-standard %%{srcbase}/* prefix) while keeping 0x0004/0x0008/0x0010/0x0020 fatal
%global __brp_check_rpaths if [ -x /usr/lib/rpm/check-rpaths ]; then QA_RPATHS=0x0002 /usr/lib/rpm/check-rpaths; fi
%define debug_package %{nil}
%define __channel xg

# Disable RPM post-install brp-strip (ELF binaries/libs are stripped explicitly in %%install)
%define __strip /bin/true
%define __os_install_post \
    /usr/lib/rpm/brp-compress \
    %{?__brp_check_rpaths} \
%{nil}

# Package isolation macros (_suffix, srcbase, _prefix_sys, _prefix_local, with_symlink)
%include %{_sysconfdir}/rpm/includes/macros-cs.inc

# Feature toggles (overriding defaults as needed)
%global is_library      1
%global has_bins        1
%global has_mans        1
%global use_iso_deps    0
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

# Safe buildroot cleanup helper shared between %%install and %%clean
%define _iso_clean_buildroot \
case "%{buildroot}" in \
  ""|"/"|"."|".."|"/bin"|"/boot"|"/dev"|"/etc"|"/home"|"/lib"|"/lib64"|"/opt"|"/proc"|"/root"|"/run"|"/sbin"|"/sys"|"/tmp"|"/usr"|"/var") \
    echo "ERROR: Refusing unsafe buildroot path '%{buildroot}'" >&2; exit 1 ;; \
  *) \
    [ -d "%{buildroot}" ] && rm -rf -- "%{buildroot}" || : ;; \
esac

# Package Metadata
Name:           %{srcname}%{_suffix}
Version:        <version>
Release:        <release_num>%{?dist}.%{__channel}
Summary:        <summary>
Group:          System Environment/Libraries
License:        <license>
URL:            <url>
Source0:        %{srcname}-%{version}.tar.gz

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
CFLAGS_OPTS=""
LDFLAGS_OPTS="-Wl,-z,relro -Wl,-z,now -Wl,--disable-new-dtags"
%if %{use_bsymbolic}
LDFLAGS_OPTS="-Wl,-Bsymbolic ${LDFLAGS_OPTS}"
%endif

_self_rpath=""
%if %{is_library}
_self_rpath="-Wl,-rpath,%{_libdir}"
%endif

%if %{use_iso_deps}
# Dependent isolated libraries
_iso_pc_path=""
_iso_rpaths=""
_iso_pkgs=""
for _dep in %{?libdep1} %{?libdep2} %{?iso_extra_deps}; do
  [ -n "$_dep" ] || continue
  _dep_libdir="%{srcbase}/${_dep}/%{_lib}"
  _iso_pc_path="${_iso_pc_path:+${_iso_pc_path}:}${_dep_libdir}/pkgconfig"
  _iso_rpaths="${_iso_rpaths} -Wl,-rpath,${_dep_libdir} -Wl,-rpath-link,${_dep_libdir}"
done
for _pkg in %{?libpkg1} %{?libpkg2}; do
  [ -n "$_pkg" ] || continue
  _iso_pkgs="${_iso_pkgs:+${_iso_pkgs} }${_pkg}"
done
if [ -z "${_iso_pkgs}" ]; then
  echo "ERROR: use_iso_deps=1 requires at least one non-empty libpkgN" >&2
  exit 1
fi
# Tip: If configure hardcodes an unversioned .pc name (e.g. openssl.pc) for a versioned
# isolated dep (e.g. openssl36.pc), symlink it into .iso_pkgconfig/ and prepend to PKG_CONFIG_PATH.
export PKG_CONFIG_PATH="${_iso_pc_path}${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}"
pkg-config --exists ${_iso_pkgs}

# Flag aggregations
ISO_CFLAGS="$(pkg-config --cflags ${_iso_pkgs})"
ISO_INCS="$(pkg-config --cflags-only-I ${_iso_pkgs})"
ISO_LIBS="$(pkg-config --libs-only-l ${_iso_pkgs})"
ISO_LDPATH="$(pkg-config --libs-only-L ${_iso_pkgs})"

export CFLAGS="$ISO_CFLAGS ${CFLAGS:-} $CFLAGS_OPTS %{optflags}"
export CXXFLAGS="$ISO_CFLAGS ${CXXFLAGS:-} $CFLAGS_OPTS %{optflags}"
export CPPFLAGS="$ISO_INCS ${CPPFLAGS:-}"
export LIBS="$ISO_LIBS ${LIBS:-}"
export LDFLAGS="$ISO_LDPATH ${_iso_rpaths} ${_self_rpath} $LDFLAGS_OPTS ${LDFLAGS:-} %{build_ldflags}"
%else
export CFLAGS="%{optflags} $CFLAGS_OPTS ${CFLAGS:-}"
export CXXFLAGS="%{optflags} $CFLAGS_OPTS ${CXXFLAGS:-}"
export LDFLAGS="${_self_rpath} $LDFLAGS_OPTS %{build_ldflags} ${LDFLAGS:-}"
%endif

export CC="${CC:-gcc}"
export CXX="${CXX:-g++}"

_conf_flags="--disable-dependency-tracking"
%if %{is_library} && ! %{with_static}
_conf_flags="${_conf_flags} --disable-static"
%endif

%configure ${_conf_flags}

%make_build


%install
%_iso_clean_buildroot

%make_install

%if ! %{with_static}
rm -f %{buildroot}%{_libdir}/*.{la,a}
%else
rm -f %{buildroot}%{_libdir}/*.la
%endif

# Strip ELF binaries and shared libraries cleanly (preserve non-ELF scripts)
if [ -d "%{buildroot}%{_bindir}" ]; then
  for _f in %{buildroot}%{_bindir}/*; do
    if [ -f "$_f" ] && readelf -h "$_f" >/dev/null 2>&1; then
      strip --strip-unneeded "$_f"
    fi
  done
fi
if [ -d "%{buildroot}%{_libdir}" ]; then
  find %{buildroot}%{_libdir} -maxdepth 2 -type f -name "*.so*" -print0 | while IFS= read -r -d '' _so; do
    chmod 0755 "$_so"
    if readelf -h "$_so" >/dev/null 2>&1; then
      strip --strip-unneeded "$_so"
    fi
  done
fi

# Enforce strict %%{srcbase}/ RPATH/RUNPATH allowlist (rejects /tmp, builddir, empty, or '..')
find "%{buildroot}" -type f -print0 | while IFS= read -r -d '' _elf; do
  readelf -h "$_elf" >/dev/null 2>&1 || continue
  _rpaths="$(readelf -d "$_elf" 2>/dev/null | sed -En 's/.*\((RPATH|RUNPATH)\).*: \[(.*)\]/\2/p')"
  [ -n "$_rpaths" ] || continue
  case ":${_rpaths}:" in
    *::*)
      echo "ERROR: Empty RPATH/RUNPATH segment in ${_elf} ([${_rpaths}])" >&2
      exit 1
      ;;
  esac
  _old_ifs="$IFS"
  IFS=:
  for _rp in $_rpaths; do
    case "$_rp" in
      %{srcbase}/*|\$ORIGIN|\$ORIGIN/*)
        case "$_rp" in
          */..|*/../*)
            echo "ERROR: '..' traversal in RPATH/RUNPATH '${_rp}' of ${_elf}" >&2
            exit 1
            ;;
        esac
        ;;
      *)
        echo "ERROR: Disallowed RPATH/RUNPATH '${_rp}' in ${_elf} (expected %{srcbase}/...)" >&2
        exit 1
        ;;
    esac
  done
  IFS="$_old_ifs"
done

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
echo "==> Verifying ELF isolation (readelf NEEDED/RPATH + ldd)..."
_iso_dep_stems=""
_iso_dep_sonames=""
%if %{use_iso_deps}
for _dep in %{?libdep1} %{?libdep2} %{?iso_extra_deps}; do
  [ -n "$_dep" ] || continue
  _dep_libdir="%{srcbase}/${_dep}/%{_lib}"
  for _so_path in "${_dep_libdir}"/lib*.so*; do
    [ -e "$_so_path" ] || continue
    _so_base="$(basename "$_so_path")"
    _so_stem="${_so_base%%.so*}"
    _iso_dep_stems="${_iso_dep_stems}${_so_stem}
"
    _so_name="$(readelf -d "$_so_path" 2>/dev/null | sed -En 's/.*\(SONAME\).*\[(.*)\]/\1/p' | head -n1)"
    _iso_dep_sonames="${_iso_dep_sonames}${_so_name:-${_so_base}}
"
  done
done
%endif
find "%{buildroot}" -type f -print0 | while IFS= read -r -d '' _elf; do
  readelf -l "$_elf" 2>/dev/null | grep -q "DYNAMIC" || continue
  _dyn_out="$(readelf -d "$_elf" 2>/dev/null || true)"
  _rpaths="$(printf '%s\n' "${_dyn_out}" | sed -En 's/.*\((RPATH|RUNPATH)\).*: \[(.*)\]/\2/p')"
  _needed="$(printf '%s\n' "${_dyn_out}" | sed -En 's/.*\(NEEDED\).*\[(.*)\]/\1/p')"
  _needed_inline="$(printf '%s\n' "${_needed}" | tr '\n' ' ' | sed 's/ *$//')"
%if "%{?iso_forbidden_needed}" != ""
  if [ -n "${_needed}" ] && printf '%s\n' "${_needed}" | grep -Eq "^(%{iso_forbidden_needed})$"; then
    echo "ERROR: ${_elf} has forbidden DT_NEEDED entry matching '%{iso_forbidden_needed}':" >&2
    printf '%s\n' "${_needed}" >&2
    exit 1
  fi
%endif
  _ldd_out="$(LD_LIBRARY_PATH="%{buildroot}%{_libdir}" ldd "$_elf" 2>&1)" || {
    echo "ERROR: ldd failed for ${_elf}:" >&2
    echo "${_ldd_out}" >&2
    exit 1
  }
  if echo "${_ldd_out}" | grep -q "=> not found"; then
    echo "ERROR: Unresolved shared library in ${_elf} (missing RPATH or lib):" >&2
    echo "${_ldd_out}" >&2
    exit 1
  fi
%if %{use_iso_deps}
  for _n in ${_needed}; do
    _n_stem="${_n%%.so*}"
    if printf '%s' "${_iso_dep_stems}" | grep -qxF "${_n_stem}"; then
      if ! printf '%s' "${_iso_dep_sonames}" | grep -qxF "${_n}"; then
        echo "ERROR: ${_elf} DT_NEEDED '${_n}' does not match any isolated DT_SONAME in %{srcbase}/ deps" >&2
        exit 1
      fi
    fi
  done
  for _so_stem in $(printf '%s' "${_iso_dep_stems}" | sort -u); do
    [ -n "$_so_stem" ] || continue
    if echo "${_ldd_out}" | grep -E "^[[:space:]]+${_so_stem}\.so" | grep -qv "=> %{srcbase}/"; then
      echo "ERROR: ${_elf} linked system library matching '${_so_stem}' instead of %{srcbase}/:" >&2
      echo "${_ldd_out}" >&2
      exit 1
    fi
  done
  echo "    OK: ${_elf##%{buildroot}} [NEEDED=${_needed_inline:-none}] [RPATH=${_rpaths:-none}]"
%else
  echo "    OK: ${_elf##%{buildroot}} [NEEDED=${_needed_inline:-none}] [RPATH=${_rpaths:-none}]"
%endif
done
%endif

%if %{with_tests}
_check_ldpath="$(pwd)/.libs"
%if %{use_iso_deps}
_check_pc_path=""
for _dep in %{?libdep1} %{?libdep2} %{?iso_extra_deps}; do
  [ -n "$_dep" ] || continue
  _dep_libdir="%{srcbase}/${_dep}/%{_lib}"
  _check_ldpath="${_check_ldpath}:${_dep_libdir}"
  _check_pc_path="${_check_pc_path:+${_check_pc_path}:}${_dep_libdir}/pkgconfig"
done
export PKG_CONFIG_PATH="${_check_pc_path}${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}"
%endif
# Note: DT_RPATH (--disable-new-dtags) takes precedence over LD_LIBRARY_PATH if an
# older isolated library is already installed in %%{srcprefix}/%%{_lib} on the build host.
export LD_LIBRARY_PATH="${_check_ldpath}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
%make_build check
%endif
%endif


%clean
%_iso_clean_buildroot


# Note: %%post/%%postun ldconfig is intentionally omitted; isolated libraries under
# %%{srcbase}/<name>/%%{_lib} are not in /etc/ld.so.conf and resolve via DT_RPATH.


%if %{has_bins} && %{with_symlink}
%files -f symlinks.files
%else
%files
%endif
%defattr(-,root,root,-)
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
%defattr(-,root,root,-)
%dir %{srcbase}
%dir %{srcprefix}
%dir %{_libdir}
%{_libdir}/*.so.*

%files devel
%defattr(-,root,root,-)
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
%defattr(-,root,root,-)
%dir %{_docdir}/%{name}
%{_docdir}/%{name}/*
%endif


%changelog
* <changelog_date> <maintainer> - <version>-<release_num>
- Initial isolated package release
