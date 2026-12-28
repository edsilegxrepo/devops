# RPM macros for isolated packages

# Shared template helpers directory (single source of truth; primary definition
# lives in /etc/rpm/macros.cs-template from SOURCES/bootstrap/macros.cs-template)
%{!?_xg_tpl_root:%global _xg_tpl_root /usr/src/packages/TEMPLATE}
%{!?_xg_tpl_src:%global _xg_tpl_src %{_xg_tpl_root}/SOURCES}
%{!?_xg_tpl_spec:%global _xg_tpl_spec %{_xg_tpl_root}/SPECS}
%define rpm_includes /etc/rpm/includes

# Package isolation & naming defaults
%define _suffix       -cs
%define srcbase       /opt/lib
%define _prefix_sys   /usr
%define _prefix_local %{_prefix_sys}/local
%define with_symlink  0
%{!?__channel:%global __channel xg}

# Repo-wide default toolchain / backend selectors
%{!?iso_default_crypto:%global iso_default_crypto aws-lc}
%{!?iso_php_vertag:%global iso_php_vertag 86}
%{!?iso_perl_prefix:%global iso_perl_prefix %{srcbase}/perl5}
%{!?iso_perl_bin:%global iso_perl_bin %{iso_perl_prefix}/bin/perl}
%{!?iso_java_home:%global iso_java_home /u01/java/jdk110}
%{!?iso_node_base:%global iso_node_base /u01/node}
%{!?xg_cache_base:%global xg_cache_base %(printf '%s' "${TEMP:-${TMPDIR:-/tmp}}/cache")}

# Default hardening + DT_RPATH linker flags (prevents DT_RUNPATH drift)
%{!?iso_ld_hardening:%global iso_ld_hardening -Wl,-z,relro -Wl,-z,now -Wl,--disable-new-dtags}

# Shared GCC 14+ toolset activation helper for iso-common.inc, perl-common.inc,
# and php-common.inc. Uses deferred %%{___build_pre} inside __spec_build_pre so
# RPM never freezes ___build_pre eagerly at %%include time and never duplicates
# activation on repeated includes. Safe no-op on EL10+ or when gcc-toolset-14 is
# not installed (e.g. pure-Perl/noarch specs).
%define xg_enable_dts %{expand:%{lua:
  local nl = string.char(10)
  if rpm.expand("%{?_xg_dts_configured}") == "" then
    print("%global _xg_dts_configured 1" .. nl)
    local rhel = tonumber(rpm.expand("%{?rhel}")) or 0
    if rhel >= 10 then
      print("%global dtsprefix %{nil}" .. nl)
      print("%global dtsenable %{nil}" .. nl)
    else
      local bs = string.char(92)
      local enable_cmd = "if [ -r /opt/rh/gcc-toolset-14/enable ]; then . /opt/rh/gcc-toolset-14/enable; elif [ -d /opt/rh/gcc-toolset-14 ] && command -v scl_source >/dev/null 2>&1; then source scl_source enable gcc-toolset-14; fi"
      print("%global dtsprefix gcc-toolset-14-" .. nl)
      print("%global dtsenable " .. enable_cmd .. nl)
      print("%global __spec_build_pre %%{___build_pre}" .. bs .. nl .. "  " .. enable_cmd .. bs .. nl .. "%{nil}" .. nl)
    end
  end
}}
