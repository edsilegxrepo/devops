# ==============================================================================
# RPM Spec Template for EL8+ Python Packages (PEP 517 + Auto-Dependencies)
# ==============================================================================
#
# PREREQUISITE (once per build host):
#   /usr/src/packages/TEMPLATE/SOURCES/bootstrap/install.sh
#   (installs /etc/rpm/macros.cs-template defining %%{_xg_tpl_root} / %%{_xg_tpl_src})
#
# INSTRUCTIONS FOR CREATING A NEW PYTHON PACKAGE:
#   TIP: To automate scaffolding, use TEMPLATE/SOURCES/pkg-make.sh:
#        /usr/src/packages/TEMPLATE/SOURCES/pkg-make.sh --platform python --name <name> --version <ver> [options]
#
#   Manual Steps:
#   1. Copy this template into SPECS/ (shared helpers load directly from /usr/src/packages/TEMPLATE/SOURCES/):
#        cp /usr/src/packages/TEMPLATE/SPECS/pkg-python-template-xg.spec SPECS/python-<name>-xg.spec
#   2. Set feature toggles below:
#        py_isolated:          0 = /usr Python stack (pythonXXX, default);
#                              1 = isolated /opt/lib/pythonXXX (pythonXXX-cs)
#        py_owner / py_group:  root/root default; set to non-root admin user when py_isolated=1
#        is_pure_python:       1 = noarch (%%{python3_sitelib}); 0 = archful (%%{python3_sitearch})
#        is_bundled_app:       0 = shared site-packages RPM; 1 = standalone /opt/<name> venv
#        use_cffi / use_cython / use_rust: native build helpers (1 = enable)
#        allow_isolated_build: 0 = strict offline --no-build-isolation;
#                              1 = ephemeral /tmp PEP 517 venv for unpackaged build backends (e.g. maturin)
#        use_iso_deps:         1 = link against /opt/lib/<dep> C libraries
#        use_crypto:           1 = enable multi-backend crypto_lib selector via crypto-common.inc
#                              (archful only; aws-lc default, openssl OS 3.5.x, openssl-cs soname 41)
#        is_daemon:            1 = enable systemd service/sysusers/tmpfiles/.env
#   3. Replace all <placeholder> tags and place source archive in SOURCES/.
#
# BUILDING INSTRUCTIONS:
#   1. Default Python (3.13):
#        rpmbuild -ba SPECS/python-<name>-xg.spec
#   2. Target Python 3.14 / 3.15 (non-isolated /usr or isolated /opt/lib/pythonXXX):
#        rpmbuild --define "pyver 3.14" -ba SPECS/python-<name>-xg.spec
#        rpmbuild --with isolated --define "pyver 3.15" -ba SPECS/python-<name>-xg.spec
#        (Legacy single-prefix override if needed: --with isolated --define "pyver 3.15" --define "py_prefix /opt/lib/python3" --define "py_devel_pkg python-cs-devel")
#   3. Multi-version sequential build (--bb skips overwriting .src.rpm on isolated pass):
#        %%{_xg_tpl_src}/pkg-pymatrix.sh SPECS/python-<name>-xg.spec 3.13 3.15
#        %%{_xg_tpl_src}/pkg-pymatrix.sh --isolated --bb SPECS/python-<name>-xg.spec 3.15
#   4. Isolated bootstrap order (since python3XX-cs ships core + pip only):
#        flit-core/wheel/packaging -> setuptools -> pycparser -> cffi -> Cython -> cryptography -> rest
#   5. Crypto backend (when use_crypto = 1 and is_pure_python = 0):
#        rpmbuild -ba SPECS/python-<name>-xg.spec                                           # aws-lc (default)
#        rpmbuild -ba --define 'crypto_lib openssl' SPECS/python-<name>-xg.spec             # OS OpenSSL 3.5.x
#        rpmbuild -ba --define 'crypto_lib openssl-cs' SPECS/python-<name>-xg.spec          # /opt/lib/openssl (soname 41)
# ==============================================================================

%global _build_id_links none
%global debug_package %{nil}

%bcond_with     isolated
%bcond_with     tests
%bcond_with     docs
%bcond_without  auto_br
%bcond_without  auto_req

%include %{_xg_tpl_src}/python-common.inc

# Feature toggles (overriding defaults in python-common.inc; preserve CLI --define overrides)
%{!?py_owner:%global py_owner                root}
%{!?py_group:%global py_group                root}
%{!?is_pure_python:%global is_pure_python       <is_pure_python>}
%{!?is_bundled_app:%global is_bundled_app       0}
%{!?use_cffi:%global use_cffi                   <use_cffi>}
%{!?use_cython:%global use_cython               <use_cython>}
%{!?use_rust:%global use_rust                   <use_rust>}
%{!?allow_isolated_build:%global allow_isolated_build <allow_isolated_build>}
%{!?use_iso_deps:%global use_iso_deps           0}
%{!?use_crypto:%global use_crypto               0}
%{!?clean_c_sources:%global clean_c_sources     1}
%{!?is_global_default:%global is_global_default 0}
%{!?is_daemon:%global is_daemon                 0}

# Package Identity & Upstream Source Root
%global srcname              <name>
%global src_root             <src_root>
%global modname              %{nil}
%global license_file         <license_file>
%global doclist              <doclist>
# Optional C isolation deps (active when use_iso_deps = 1)
%global libdep1              %{nil}
%global libpkg1              %{nil}

# Opt-in multi-backend crypto selector (active when use_crypto = 1 and is_pure_python = 0)
%if %{use_crypto} && %{is_pure_python}
%{error:use_crypto=1 is only valid for archful packages (set is_pure_python 0)}
%endif
%if %{use_crypto} && ! %{is_pure_python}
%include %{_xg_tpl_src}/crypto-common.inc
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

# Compute interpreter paths, %%__pythondist_path, %%__provides_exclude_from, and RPATH rules
%py_init

# Append crypto SONAME exclusion after %%py_init (which sets __requires_exclude)
%if %{use_crypto} && ! %{is_pure_python} && "%{?crypto_soname_regex}" != ""
%if "%{?__requires_exclude}" != ""
%global __requires_exclude %{__requires_exclude}|^%{crypto_soname_regex}\\.so.*
%else
%global __requires_exclude ^%{crypto_soname_regex}\\.so.*
%endif
%endif

%global pkg_summary          <summary>
%global pkg_desc             <description>

Name:           python-%{srcname}
Version:        <version>
Release:        <release_num>%{?dist}.%{__channel}
Summary:        %{pkg_summary}
Group:          Development/Libraries
License:        <license>
URL:            <url>
Source0:        <source0>

%if %{is_daemon}
Source20:       %{srcname}.service
Source21:       %{srcname}.sysusers.conf
Source22:       %{srcname}.tmpfiles.conf
Source23:       %{srcname}.env
%endif

%if %{is_pure_python} && ! %{is_bundled_app}
BuildArch:      noarch
%endif

%py_common_buildrequires
%if %{use_crypto} && ! %{is_pure_python}
%crypto_buildrequires
%endif

%description
%{pkg_desc}

%package -n %{py_subpkg_name}
Summary:        %{pkg_summary}
Group:          Development/Libraries
%if %{is_pure_python} && ! %{is_bundled_app}
BuildArch:      noarch
%endif
%if %{is_bundled_app} || %{with isolated}
Requires:       %{__python3}
%endif
%if %{use_crypto} && ! %{is_pure_python}
%crypto_requires
%endif

%description -n %{py_subpkg_name}
%{pkg_desc}


%prep
%autosetup -p1 -n %{src_root}
%py_check_buildrequires


%if 0%{?rhel} >= 9 || 0%{?fedora} >= 30
%if %{with auto_br}
%generate_buildrequires
%py_gen_buildrequires
%endif
%endif


%build
%py_pep517_build


%install
%py_clean_buildroot
%py_pep517_install
%py_install_daemon


%check
%py_verify_install
%py_run_tests


%py_systemd_scriptlets


%files -n %{py_subpkg_name} -f python_pkg.files
%defattr(-,root,root,-)
%license %{license_file}
%doc %{doclist}
%py_files_daemon


%changelog
* <changelog_date> <maintainer> - <version>-<release_num>
- Packaged via pkg-python-template-xg.spec
