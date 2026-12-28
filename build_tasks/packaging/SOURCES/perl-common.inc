# ==============================================================================
# File:          /usr/src/packages/TEMPLATE/SOURCES/perl-common.inc
# Purpose:       Shared mandatory-isolated RPM macro layer for Perl module specs.
#                All Perl modules target /opt/lib/perl5 (perl-cs-*, via
#                /etc/rpm/includes/macros.perl-cs.inc) and never replace OS
#                Perl modules.
#
# Usage (at top of spec, BEFORE Name/BuildRequires/Requires):
#   # Optional (if XS module links /opt/lib C libraries):
#   %%include %%{_xg_tpl_src}/iso-common.inc
#   %%include %%{_xg_tpl_src}/perl-common.inc
#
# Exports:
#   perl_pkg_prefix    'perl%%{_suffix}' ('perl-cs')
#   perl_bin_dir       '%%{perl_prefix}/bin'
#   perl_man_dir       '%%{perl_prefix}/share/man'
#   perl_symlink_bins  1 (default) = symlink CLIs from %%{perl_bin_dir} into %%{_prefix_local}/bin
#                                    (set 0 via --define 'perl_symlink_bins 0' to disable)
#
# Loads /etc/rpm/includes/macros.perl-cs.inc, which remaps perl_abi, perl_prefix,
# perl_bin, perl_version, perl_privlib, perl_archlib, perl_vendorlib,
# perl_vendorarch, perl_sitelib, perl_sitearch, and __perl to /opt/lib/perl5.
#
# Helper macros:
#   %%perl_buildrequires       Common BRs for isolated Perl (add gcc for XS)
#   %%perl_requires_runtime    Runtime Requires for isolated Perl
#   %%perl_iso_setup_env       Runs %%iso_setup_env, unsets LIBS, appends system PKG_CONFIG_PATH
#   %%perl_clean_buildroot     Safely removes %%{buildroot} (refuses critical system paths)
#   %%perl_makefile_build ...  Runs Makefile.PL (INSTALLDIRS=vendor NO_PACKLIST=1) + %%make_build
#   %%perl_makefile_install    Installs via pure_install DESTDIR=%%{buildroot} (redirecting vendor bin/script/man dirs) + pins Perl shebangs + symlinks CLIs to %%{_prefix_local}/bin (symlinks.files) + gzip mans + cleanup + _fixperms
#   %%perl_strip_xs            Strips XS .so (and optional bin) + removes .la/.a via pkg-isostrip.sh
#   %%perl_check_load Mod      Smoke-loads Perl module against %%{buildroot} vendor dirs
# ==============================================================================

%global _build_id_links none
%global debug_package %{nil}

# Ensure isolation base macros exist even for pure-Perl modules that do not
# include iso-common.inc directly.
%{!?_xg_tpl_root:%global _xg_tpl_root /usr/src/packages/TEMPLATE}
%{!?_xg_tpl_src:%global _xg_tpl_src %{_xg_tpl_root}/SOURCES}
%{!?srcbase:%include %{_xg_tpl_src}/macros-cs.inc}
%{xg_enable_dts}
%include %{_sysconfdir}/rpm/includes/macros.perl%{_suffix}.inc

# Fail fast if macros.perl-cs.inc did not populate perl_prefix/perl_bin
%if "%{?perl_prefix}" == "" || "%{?perl_bin}" == ""
%{error:macros.perl%{_suffix}.inc not found or incomplete; install perl%{_suffix}}
%endif

%global perl_pkg_prefix  perl%{_suffix}
%global perl_bin_dir     %{perl_prefix}/bin
%global perl_man_dir     %{perl_prefix}/share/man
%{!?perl_symlink_bins:%global perl_symlink_bins 1}

# Standalone defaults for modules that do not include iso-common.inc
# (detected via iso_strip_elf, which is defined exclusively by iso-common.inc).
%if %{!?iso_strip_elf:1}%{?iso_strip_elf:0}
%global __brp_check_rpaths if [ -x /usr/lib/rpm/check-rpaths ]; then _rpath_log=$(mktemp); _rc=0; QA_RPATHS=0x0002 /usr/lib/rpm/check-rpaths 2>"$_rpath_log" || _rc=$?; grep -Ev "^WARNING 0002: .* contains an invalid rpath '%{srcbase}/" "$_rpath_log" >&2 || :; rm -f "$_rpath_log"; [ "$_rc" -eq 0 ]; fi
%global __os_install_post \
    if [ -d "%{buildroot}%{perl_prefix}/share/man" ] || [ -d "%{buildroot}%{perl_prefix}/man" ]; then /usr/lib/rpm/brp-compress "%{perl_prefix}"; fi\
    /usr/lib/rpm/brp-strip /usr/bin/strip\
    /usr/lib/rpm/brp-strip-comment-note /usr/bin/strip /usr/bin/objdump\
    %{?__brp_mangle_shebangs}\
    %{?__brp_check_rpaths}\
    %{nil}
%global __libsymlink_exclude_path %{?__libsymlink_exclude_path:%{__libsymlink_exclude_path}|}^%{srcbase}/.*$
%global __perlcompat_exclude_path %{?__perlcompat_exclude_path:%{__perlcompat_exclude_path}|}^%{srcbase}/.*$
%endif

# Keep isolated Perl module provides/requires out of the global OS Perl namespace
# while preserving any C-dep SONAME exclusions already in %%__requires_exclude
# and avoiding duplicate entries on re-include.
%{lua:
  local bs = string.char(92)
  local b2 = bs .. bs
  local nl = string.char(10)
  local function append_unique(macro_name, pat)
    local cur = rpm.expand("%{?" .. macro_name .. "}")
    if cur == "" then
      print("%global " .. macro_name .. " " .. pat:gsub(bs, b2) .. nl)
    elseif not cur:find(pat, 1, true) then
      print("%global " .. macro_name .. " " .. cur:gsub(bs, b2) .. "|" .. pat:gsub(bs, b2) .. nl)
    end
  end
  append_unique("__provides_exclude_from", "^" .. rpm.expand("%{perl_prefix}") .. "/.*$")
  append_unique("__requires_exclude", "^(perl|libperl).*")
}

%define perl_buildrequires \
BuildRequires: coreutils \
BuildRequires: findutils \
BuildRequires: make \
BuildRequires: %{perl_pkg_prefix} \
BuildRequires: %{perl_pkg_prefix}-devel \
BuildRequires: %{perl_pkg_prefix}-libs

%define perl_requires_runtime \
Requires: %{perl_pkg_prefix}-interpreter \
Requires: %{perl_pkg_prefix}-libs

# ------------------------------------------------------------------------------
# Shared DRY Helper Macros
# ------------------------------------------------------------------------------
%define perl_iso_setup_env \
%{iso_setup_env} \
unset LIBS \
export PKG_CONFIG_PATH="${PKG_CONFIG_PATH:+${PKG_CONFIG_PATH}:}%{_prefix_sys}/%{_lib}/pkgconfig:%{_prefix_sys}/share/pkgconfig" \
%{nil}

%define perl_clean_buildroot \
case "%{buildroot}" in \
  ""|"/"|"."|".."|"/bin"|"/boot"|"/dev"|"/etc"|"/home"|"/lib"|"/lib64"|"/opt"|"/proc"|"/root"|"/run"|"/sbin"|"/sys"|"/tmp"|"/usr"|"/var") \
    echo "ERROR: Refusing unsafe buildroot path '%{buildroot}'" >&2; exit 1 ;; \
  *) \
    [ -d "%{buildroot}" ] && rm -rf -- "%{buildroot}" || : ;; \
esac \
%{nil}

%define perl_makefile_build() \
export PATH="%{perl_prefix}/bin:${PATH}" \
%{?perl_ext_env_unset} \
%{__perl} Makefile.PL INSTALLDIRS=vendor OPTIMIZE="%{optflags}" NO_PACKLIST=1 %{?*} \
%if 0%{?use_iso_deps} \
%make_build LDDLFLAGS="-shared ${LDFLAGS:-} -Wl,-rpath,%{perl_archlib}/CORE" \
%else \
%make_build \
%endif \
%{nil}

%define perl_makefile_install \
%perl_clean_buildroot \
export PATH="%{perl_prefix}/bin:${PATH}" \
make pure_install DESTDIR="%{buildroot}" \\\
  INSTALLVENDORBIN="%{perl_bin_dir}" \\\
  INSTALLVENDORSCRIPT="%{perl_bin_dir}" \\\
  INSTALLVENDORMAN1DIR="%{perl_man_dir}/man1" \\\
  INSTALLVENDORMAN3DIR="%{perl_man_dir}/man3" \
find "%{buildroot}" -type f -name .packlist -delete \
find "%{buildroot}" -type f -name perllocal.pod -delete \
find "%{buildroot}" -type f -name '*.bs' -a -size 0 -delete \
rm -rf "%{buildroot}%{perl_vendorlib}"/*-linux-thread-multi 2>/dev/null || : \
find "%{buildroot}" -depth -type d -empty -delete \
if [ -d "%{buildroot}%{perl_bin_dir}" ]; then \
  for _bin in "%{buildroot}%{perl_bin_dir}"/*; do \
    [ -f "$_bin" ] && [ ! -L "$_bin" ] || continue \
    if head -n 1 "$_bin" 2>/dev/null | LC_ALL=C grep -qE '^#![[:space:]]*(/usr/bin/env[[:space:]]+perl|/usr/bin/perl)([[:space:]]|$)'; then \
      sed -i -E '1s@^#![[:space:]]*(/usr/bin/env[[:space:]]+perl|/usr/bin/perl)([[:space:]]|$)@#!%{perl_bin}\\2@' "$_bin" \
    fi \
  done \
fi \
rm -f symlinks.files && touch symlinks.files \
%if 0%{?perl_symlink_bins} \
if [ -d "%{buildroot}%{perl_bin_dir}" ]; then \
  mkdir -p "%{buildroot}%{_prefix_local}/bin" \
  for _bin in "%{buildroot}%{perl_bin_dir}"/*; do \
    [ -e "$_bin" ] || [ -L "$_bin" ] || continue \
    _name="$(basename "$_bin")" \
    ln -sf "%{perl_bin_dir}/${_name}" "%{buildroot}%{_prefix_local}/bin/${_name}" \
    echo "%{_prefix_local}/bin/${_name}" >> symlinks.files \
  done \
  rmdir "%{buildroot}%{_prefix_local}/bin" 2>/dev/null || : \
fi \
%endif \
[ -d "%{buildroot}%{perl_man_dir}" ] && find "%{buildroot}%{perl_man_dir}" -type f ! -name '*.gz' -exec gzip -9n {} + || : \
%{_fixperms} "%{buildroot}"/* \
%{nil}

%define perl_strip_xs \
bash %{_xg_tpl_src}/pkg-isostrip.sh \\\
  --extra-dir "%{buildroot}%{perl_vendorarch}/auto" \\\
%if 0%{?has_bins} \
  --bindir "%{buildroot}%{perl_bin_dir}" \\\
%endif \
  --remove-la \\\
  --remove-a \
%{nil}

%define perl_check_load() \
%{__perl} -I"%{buildroot}%{perl_vendorarch}" -I"%{buildroot}%{perl_vendorlib}" -M"%1" -e 1 \
%{nil}
