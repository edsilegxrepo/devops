# RPM macros for isolated packages
%global _xg_macros_cs_loaded 1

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
%{!?with_symlink:%define with_symlink  0}
%{!?__channel:%global __channel xg}

# Repo-wide default toolchain / backend selectors
%{!?iso_default_crypto:%global iso_default_crypto aws-lc}
%{!?iso_php_vertag:%global iso_php_vertag 86}
%{!?iso_perl_prefix:%global iso_perl_prefix %{srcbase}/perl5}
%{!?iso_perl_bin:%global iso_perl_bin %{iso_perl_prefix}/bin/perl}
%{!?iso_java_home:%global iso_java_home /u01/java/jdk110}
%{!?iso_node_base:%global iso_node_base /u01/node}
%{!?xg_cache_base:%global xg_cache_base %(printf '%s' "${TEMP:-${TMPDIR:-/tmp}}/cache")}
%{!?_user_scripts_dir:%global _user_scripts_dir %(printf '%s' "${HOME:-/home/users/builder}/scripts")}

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

# Shared pure-Lua Python path/target helpers (zero side effects until called).
%{lua:
  local _xg_py_path_cache = {}
  function xg_py_site_paths(pybin, pfx, ver, libdir)
    local key = pybin .. "|" .. pfx .. "|" .. ver .. "|" .. libdir
    local hit = _xg_py_path_cache[key]
    if hit then return hit[1], hit[2] end
    local slib = pfx .. "/lib/python" .. ver .. "/site-packages"
    local sarch = pfx .. "/" .. libdir .. "/python" .. ver .. "/site-packages"
    local f = io.open(pybin, "rb")
    if f then
      f:close()
      local q = " -Ic \"import sysconfig; print(sysconfig.get_path('%s', vars={'base':'" .. pfx .. "','platbase':'" .. pfx .. "'}))\" 2>/dev/null"
      local p1 = io.popen(pybin .. q:format("purelib"))
      if p1 then local o = p1:read("*l"); p1:close(); if o and o ~= "" then slib = o end end
      local p2 = io.popen(pybin .. q:format("platlib"))
      if p2 then local o = p2:read("*l"); p2:close(); if o and o ~= "" then sarch = o end end
    end
    _xg_py_path_cache[key] = {slib, sarch}
    return slib, sarch
  end

  function xg_py_parse(tok)
    local ver, iso = tok:match("^([^:]+):?(.*)$")
    if not ver then
      error("invalid py_targets entry: '" .. tostring(tok) .. "' (expected VER[:0|1])")
    end
    local maj_s, min_s = ver:match("^(%d+)%.(%d+)$")
    local maj, min = tonumber(maj_s) or 0, tonumber(min_s) or 0
    if maj < 3 or (maj == 3 and min < 13) then
      error("unsupported Python version '" .. ver .. "' in py_targets; 3.13+ required")
    end
    if iso == "" then iso = "0" end
    if iso ~= "0" and iso ~= "1" then
      error("invalid isolation flag '" .. iso .. "' in py_targets entry '" .. tok .. "' (expected 0 or 1)")
    end
    local pv = ver:gsub("%.", "")
    local is_iso = (iso == "1")
    local sfx = is_iso and "-cs" or ""
    local usc = is_iso and "_cs" or ""
    local lbl = ver .. (is_iso and " (isolated)" or "")
    local sb = rpm.expand("%{srcbase}")
    local psys = rpm.expand("%{_prefix_sys}")
    if psys == "" or psys == "%{_prefix_sys}" then psys = "/usr" end
    local libdir = rpm.expand("%{_lib}")
    if libdir == "" or libdir == "%{_lib}" then libdir = "lib64" end
    local pfx = is_iso and (sb .. "/python" .. pv) or psys
    local pybin = pfx .. "/bin/python" .. ver
    local slib, sarch = xg_py_site_paths(pybin, pfx, ver, libdir)
    return {
      ver = ver, iso = iso, is_iso = is_iso, pv = pv,
      sfx = sfx, usc = usc, lbl = lbl, pfx = pfx,
      py = "python" .. pv .. sfx, bin = pybin,
      sitelib = slib, sitearch = sarch,
      req_libs = is_iso and ("python" .. pv .. "-cs-libs") or nil,
    }
  end

  function xg_py_targets()
    local list = {}
    for tok in rpm.expand("%{py_targets}"):gmatch("%S+") do
      table.insert(list, xg_py_parse(tok))
    end
    return list
  end
}

# Lightweight Python binding/plugin parameterization for C-lib & daemon specs
# (never collides with C-library --with isolated; call %%py_binding_init after
# iso-common.inc). Supports:
#   --define 'pyver 3.13|3.14|3.15'        (default: 3.13)
#   --with py_isolated / --without py_isolated / --define 'py_isolated 0|1'
#   --define 'py_targets "3.13:0 3.15:1"'  (multi-target list for single-pass specs)
%define py_binding_init %{expand:%{lua:
  local nl = string.char(10)
  local pyver = rpm.expand("%{?pyver}")
  if pyver == "" then
    pyver = "3.13"
    print("%global pyver 3.13" .. nl)
  end
  local maj_s, min_s = pyver:match("^(%d+)%.(%d+)$")
  local maj, min = tonumber(maj_s) or 0, tonumber(min_s) or 0
  if maj < 3 or (maj == 3 and min < 13) then
    print("%{error:pyver '" .. pyver .. "' is unsupported; Python 3.13+ is required}" .. nl)
  end
  local py_targets = rpm.expand("%{?py_targets}")
  if py_targets == "" then
    py_targets = "3.13:0 3.15:1"
    print("%global py_targets " .. py_targets .. nl)
  end

  local pi = rpm.expand("%{?py_isolated}")
  if pi == "" then
    if rpm.expand("%{?_with_py_isolated}") ~= "" then
      pi = "1"
    elseif rpm.expand("%{?_without_py_isolated}") ~= "" then
      pi = "0"
    else
      pi = "0"
    end
  end
  if pi ~= "0" and pi ~= "1" then
    print("%{error:py_isolated must be 0 or 1 (got '" .. pi .. "')}" .. nl)
  end
  print("%global py_isolated " .. pi .. nl)

  local t0 = xg_py_parse(pyver .. ":" .. pi)
  local py_libdir = t0.pfx .. "/" .. (rpm.expand("%{_lib}") ~= "%{_lib}" and rpm.expand("%{_lib}") or "lib64")
  local py_rpath_ldflags = t0.is_iso
    and ("-Wl,-rpath," .. py_libdir .. " -Wl,-rpath-link," .. py_libdir .. " -Wl,--disable-new-dtags")
    or ""

  -- Collect regex fragments for isolated libpythonX.Y.so.* (with trailing '|')
  local seen, exc = {}, {}
  local function add_exc(t)
    if t.is_iso and not seen[t.ver] then
      seen[t.ver] = true
      table.insert(exc, "libpython" .. t.ver:gsub("%.", "\\\\\\\\.") .. "\\\\\\\\.so.*")
    end
  end
  add_exc(t0)
  for tok in py_targets:gmatch("%S+") do add_exc(xg_py_parse(tok)) end
  local py_iso_req_exc = (#exc > 0) and (table.concat(exc, "|") .. "|") or ""

  print("%global py_pkgver " .. t0.pv .. nl)
  print("%global py_prefix " .. t0.pfx .. nl)
  print("%global __python3 " .. t0.bin .. nl)
  print("%global python3_pkgversion " .. t0.pv .. nl)
  print("%global python3_pkgprefix python" .. t0.ver .. nl)
  print("%global python3_version " .. t0.ver .. nl)
  print("%global py_subpkg_prefix " .. t0.py .. nl)
  print("%global py_devel_pkg " .. t0.py .. "-devel" .. nl)
  print("%global py_iso_suffix " .. (t0.sfx ~= "" and t0.sfx or "%{nil}") .. nl)
  print("%global py_iso_uscore " .. (t0.usc ~= "" and t0.usc or "%{nil}") .. nl)
  print("%global python3_sitelib " .. t0.sitelib .. nl)
  print("%global python3_sitearch " .. t0.sitearch .. nl)
  print("%global py_rpath_ldflags " .. (py_rpath_ldflags ~= "" and py_rpath_ldflags or "%{nil}") .. nl)
  print("%global py_iso_req_exc " .. (py_iso_req_exc ~= "" and py_iso_req_exc or "%{nil}") .. nl)
}}

# Emit --extra-dir flags for every target sitearch in %%{py_targets}
# Usage: %%global iso_strip_extra_dirs %%{py_strip_extra_dirs}
#        %%global iso_strip_extra_dirs %%{py_strip_extra_dirs %%{srcname}}
%define py_strip_extra_dirs() %{lua:
  local sub = rpm.expand("%{?1}")
  local sfx = (sub ~= "") and ("/" .. sub) or ""
  local out = {}
  for _, t in ipairs(xg_py_targets()) do
    table.insert(out, "--extra-dir %{buildroot}" .. t.sitearch .. sfx)
  end
  print(table.concat(out, " "))
}

# Emit BuildRequires for every target in %%{py_targets} (e.g. %%py_binding_br devel)
# Optional leading flag: -o (OS/non-isolated targets only)
%define py_binding_br(o) %{lua:
  local nl = string.char(10)
  local os_only = (rpm.expand("%{-o}") ~= "")
  local req = rpm.expand("%{*}")
  for _, t in ipairs(xg_py_targets()) do
    if not os_only or not t.is_iso then
      print("BuildRequires:  " .. t.py .. "-" .. req .. nl)
    end
  end
}

# Parse a "VER:ISO" token (e.g. "3.15:1") into shell vars inside %%build/%%install
#   _PY_VER, _PY_ISO, _PY_PKGVER, _PY_PREFIX, _PY_BIN, _PY_LIBDIR,
#   _PY_SITELIB, _PY_SITEARCH, _PY_SUFFIX, _PY_USCORE, _PY_RPATH_LD
%define py_binding_parse_target() \
  _py_tok="%{1}" \
  _PY_VER="${_py_tok%%:*}" \
  _PY_ISO="${_py_tok##*:}" \
  if [ "$_PY_ISO" = "$_PY_VER" ]; then _PY_ISO="0"; fi \
  _PY_PKGVER="${_PY_VER//./}" \
  if [ "$_PY_ISO" = "1" ]; then \
    _PY_PREFIX="%{srcbase}/python${_PY_PKGVER}" \
    _PY_SUFFIX="-cs" \
    _PY_USCORE="_cs" \
    _PY_LIBDIR="${_PY_PREFIX}/%{_lib}" \
    _PY_RPATH_LD="-Wl,-rpath,${_PY_LIBDIR} -Wl,-rpath-link,${_PY_LIBDIR} -Wl,--disable-new-dtags" \
  else \
    _PY_PREFIX="%{_prefix_sys}" \
    _PY_SUFFIX="" \
    _PY_USCORE="" \
    _PY_LIBDIR="${_PY_PREFIX}/%{_lib}" \
    _PY_RPATH_LD="" \
  fi \
  _PY_BIN="${_PY_PREFIX}/bin/python${_PY_VER}" \
  _PY_SITELIB="$("${_PY_BIN}" -Ic "import sysconfig; print(sysconfig.get_path('purelib', vars={'base':'${_PY_PREFIX}','platbase':'${_PY_PREFIX}'}))" 2>/dev/null || echo "${_PY_PREFIX}/lib/python${_PY_VER}/site-packages")" \
  _PY_SITEARCH="$("${_PY_BIN}" -Ic "import sysconfig; print(sysconfig.get_path('platlib', vars={'base':'${_PY_PREFIX}','platbase':'${_PY_PREFIX}'}))" 2>/dev/null || echo "${_PY_LIBDIR}/python${_PY_VER}/site-packages")" \
  %{nil}
