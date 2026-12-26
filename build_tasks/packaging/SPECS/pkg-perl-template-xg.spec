# ==============================================================================
# RPM Spec Template for Mandatory-Isolated Perl Module Packages (EL8+)
# ==============================================================================
#
# INSTRUCTIONS FOR CREATING A NEW PERL MODULE PACKAGE:
#   1. Copy this template and shared helpers into SPECS/ and SOURCES/:
#        cp /usr/src/packages/TEMPLATE/SPECS/pkg-perl-template-xg.spec SPECS/perl-<Dist>-xg.spec
#        cp /usr/src/packages/TEMPLATE/SOURCES/perl-common.inc SOURCES/
#        # When an XS module links isolated /opt/lib C libraries (use_iso_deps=1 or use_crypto=1):
#        cp /usr/src/packages/TEMPLATE/SOURCES/{iso-common.inc,pkg-isostrip.sh,pkg-checkiso.sh} SOURCES/
#        # When using the multi-backend crypto selector (use_crypto=1):
#        cp /usr/src/packages/TEMPLATE/SOURCES/crypto-common.inc SOURCES/
#   2. Set feature toggles below:
#        is_pure_perl:     1 = pure-Perl noarch (%%{perl_vendorlib})
#                          0 = XS archful module (%%{perl_vendorarch} + gcc)
#        has_bins:         1 = package CLI scripts under %%{perl_bin_dir}
#                              (shebangs pinned to %%{perl_bin}; symlinked into %%{_prefix_local}/bin
#                               by default — disable with --define 'perl_symlink_bins 0')
#        has_mans:         1 = package man pages under %%{perl_man_dir}
#        use_iso_deps:     1 = link against isolated /opt/lib/<dep> C libraries via iso-common.inc
#                              (set libdep1/libpkg1, optional libdep2/libpkg2, iso_extra_deps,
#                               iso_forbidden_needed, iso_check_stems, and libsoname_regex)
#        use_crypto:       1 = enable multi-backend crypto_lib selector via crypto-common.inc
#                              (XS only; aws-lc default, openssl OS 3.5.x, openssl-cs soname 41)
#        with_iso_check:   1 = verify ELF DT_NEEDED/RPATH/ldd isolation via pkg-checkiso.sh
#        with_tests:       (bcond) run `make test` in %%check (default off)
#   3. Replace all <placeholder> tags and place the upstream archive in SOURCES/.
#
# BUILD EXAMPLES:
#   rpmbuild -ba SPECS/perl-<Dist>-xg.spec                                  # /opt/lib/perl5 (perl-cs-<Dist>)
#   rpmbuild -ba --with tests SPECS/perl-<Dist>-xg.spec                     # run module test suite
#   # Crypto backend override (when use_crypto = 1 and is_pure_perl = 0):
#   rpmbuild -ba --define 'crypto_lib openssl' SPECS/perl-<Dist>-xg.spec
#   rpmbuild -ba --define 'crypto_lib openssl-cs' SPECS/perl-<Dist>-xg.spec
#
# BEST PRACTICES & GOTCHAS (EL8 / EL9 / EL10):
#   - perl-cs and all Perl module specs are mandatory isolated (never replace OS Perl modules).
#   - When use_iso_deps=1 or use_crypto=1, include iso-common.inc BEFORE perl-common.inc
#     so iso_strip_elf is defined and perl-common.inc skips standalone __os_install_post.
#   - Never use %%{name} in Source0:/Patch*: filenames (%%{name} expands to perl-cs-<Dist>).
#   - Never call perl_default_filter alongside perl_cs_default_filter; perl-common.inc
#     appends isolation exclusions safely without clobbering C-dep SONAME regexes.
#   - Always install CLIs under %%{perl_bin_dir} and mans under %%{perl_man_dir}
#     (never hardcode /usr/bin or /usr/share/man) so OS and perl-cs packages coexist.
#   - Never use %%elif, %%bcond <name> <0|1>, or %%patchlist (unsupported on EL8 RPM 4.14).
#   - Escape literal %% as %%%% inside RPM # comments.
#   - Keep %%changelog in descending chronological order with non-empty descriptions.
# ==============================================================================

%bcond_with tests
%bcond_with docs

# Feature toggles (set BEFORE includes; %%{!?...} allows both in-file edits and --define)
%{!?is_pure_perl:%global is_pure_perl     0}
%{!?has_bins:%global has_bins             0}
%{!?has_mans:%global has_mans             0}
%{!?use_iso_deps:%global use_iso_deps     0}
%{!?use_crypto:%global use_crypto         0}
%{!?with_iso_check:%global with_iso_check 1}

%if %{use_crypto} && %{is_pure_perl}
%{error:use_crypto=1 is only valid for XS archful modules (set is_pure_perl 0)}
%endif

# Load iso-common.inc BEFORE perl-common.inc when linking isolated /opt/lib C libraries
%if %{use_iso_deps} || %{use_crypto}
%include %{_sourcedir}/iso-common.inc
%global is_library        0
%global with_static       0
# Scan %%{buildroot} (XS extensions live in %%{perl_vendorarch}/auto, not %%{_libdir})
%global iso_check_libdir  %{nil}
%endif

# Mandatory-isolated Perl macro layer (targets /opt/lib/perl5 as perl-cs-*)
%include %{_sourcedir}/perl-common.inc

# Dependent isolated C libraries (active when use_iso_deps = 1)
%global libdep1              %{nil}
%global libpkg1              %{nil}
%global libdep2              %{nil}
%global libpkg2              %{nil}
%global iso_extra_deps       %{nil}
%global iso_extra_pkgs       %{nil}
%global iso_forbidden_needed %{nil}
%global iso_check_stems      %{nil}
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

# Append isolated C-dep SONAME exclusions without clobbering perl-common.inc's ^(perl|libperl).*
%if %{use_iso_deps} && "%{?libsoname_regex}" != ""
%global __requires_exclude %{?__requires_exclude:%{__requires_exclude}|}^%{libsoname_regex}
%endif
%if %{use_crypto} && "%{?crypto_soname_regex}" != ""
%global __requires_exclude %{?__requires_exclude:%{__requires_exclude}|}^%{crypto_soname_regex}
%endif

# Module identity (never derive Source/Patch filenames from %%{name})
%global dist_name    <Dist-Name>
%global mod_name     <Module::Name>
%global mod_topdir   <TopDir>
%global makefile_args %{nil}

Name:           %{perl_pkg_prefix}-%{dist_name}
Version:        <version>
Release:        <release_num>%{?dist}.%{__channel}
Summary:        <summary>
License:        <license>
URL:            https://metacpan.org/dist/%{dist_name}
Source0:        https://cpan.metacpan.org/authors/id/<X>/<XY>/<AUTHOR>/%{dist_name}-%{version}.tar.gz
Source96:       perl-common.inc
%if %{use_crypto}
Source95:       crypto-common.inc
%endif
%if %{use_iso_deps} || %{use_crypto}
Source97:       iso-common.inc
Source98:       pkg-isostrip.sh
Source99:       pkg-checkiso.sh
%endif

%if %{is_pure_perl}
BuildArch:      noarch
%endif

%perl_buildrequires
%if ! %{is_pure_perl}
BuildRequires:  gcc
%endif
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

%perl_requires_runtime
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

%description
<description>


%prep
%autosetup -p1 -n %{dist_name}-%{version}


%build
%if %{use_iso_deps}
%perl_iso_setup_env
%endif
%perl_makefile_build %{?makefile_args}


%install
%perl_makefile_install
%if %{use_iso_deps} && ! %{is_pure_perl}
%perl_strip_xs
%endif


%check
%if %{use_iso_deps} && ! %{is_pure_perl} && %{with_iso_check}
%iso_check_elf
%endif
%perl_check_load %{mod_name}
%if %{with tests}
export PATH="%{perl_prefix}/bin:${PATH}"
make test
%endif


%if %{has_bins}
%files -f symlinks.files
%else
%files
%endif
# Adjust doc filenames if upstream uses ChangeLog or omits README/Changes
%doc README Changes
%if %{has_bins}
%{perl_bin_dir}/*
%endif
%if %{is_pure_perl}
%{perl_vendorlib}/%{mod_topdir}/
%else
%{perl_vendorarch}/%{mod_topdir}/
%{perl_vendorarch}/auto/%{mod_topdir}/
%endif
%if %{has_mans}
%{perl_man_dir}/man1/*.1*
%{perl_man_dir}/man3/*.3*
%endif


%changelog
* <changelog_date> <maintainer> - <version>-<release_num>
- Initial isolated Perl module release via pkg-perl-template-xg.spec
