# ==============================================================================
# File:          /usr/src/packages/TEMPLATE/SOURCES/python-common.inc
# Purpose:       Shared RPM directives, toggles, dependency macros, and build
#                lifecycle helpers for EL8+ Python RPMs (non-isolated /usr,
#                isolated /opt/lib/python*, and bundled /opt/<app> venvs).
# Usage:         %%include %%{_xg_tpl_src}/python-common.inc
#                (Define package toggles and srcname, then invoke %%py_init)
#
# Core Components:
#   - Global directives & defaults: _build_id_links, __channel, pyver,
#     py_isolated, py_prefix, py_owner/py_group, is_pure_python,
#     is_bundled_app, use_iso_deps, use_cffi, use_cython, use_rust,
#     allow_isolated_build, with_auto_br, is_daemon, clean_c_sources.
#   - Initializer macro: %%py_init (computes py_pkgver, __python3, sysconfig
#     site dirs, %%__pythondist_path, QA_RPATHS=0x0002, ELF/symlink filters).
#   - Lifecycle macros: %%py_common_buildrequires, %%py_gen_buildrequires,
#     %%py_check_buildrequires, %%py_clean_buildroot, %%py_setup_env,
#     %%py_pep517_build, %%py_pep517_install, %%py_install_daemon,
#     %%py_verify_install, %%py_run_tests, %%py_files_daemon,
#     %%py_systemd_scriptlets.
# ==============================================================================

# ------------------------------------------------------------------------------
# 1. Baseline RPM Build Engine Directives
# ------------------------------------------------------------------------------
%{!?_xg_tpl_root:%global _xg_tpl_root /usr/src/packages/TEMPLATE}
%{!?_xg_tpl_src:%global _xg_tpl_src %{_xg_tpl_root}/SOURCES}
%{!?_xg_macros_cs_loaded:%include %{_xg_tpl_src}/macros-cs.inc}
%global _build_id_links none
%global debug_package %{nil}
%{!?__pathfix313:%global __pathfix313 /usr/bin/pathfix3.13.py}

%{!?_unitdir:%global _unitdir %{_prefix}/lib/systemd/system}
%{!?_sysusersdir:%global _sysusersdir %{_prefix}/lib/sysusers.d}
%{!?_tmpfilesdir:%global _tmpfilesdir %{_prefix}/lib/tmpfiles.d}
%{!?_sysconfdir:%global _sysconfdir /etc}

# ------------------------------------------------------------------------------
# 2. Initializer Macro (Invoke AFTER spec sets toggles and %%{srcname})
#    All defaults resolve lazily inside %%py_init so CLI --define overrides
#    take precedence over spec defaults, which take precedence over inc defaults.
# ------------------------------------------------------------------------------
%define py_init %{expand:%{lua:
  local function resolve_bcond(name, legacy_var, default_val)
    if rpm.expand("%{?_without_" .. name .. "}") ~= "" then return "0" end
    if rpm.expand("%{?_with_" .. name .. "}") ~= "" then return "1" end
    if legacy_var ~= nil then
      local lv = rpm.expand("%{?" .. legacy_var .. "}")
      if lv ~= "" then return lv end
    end
    local wv = rpm.expand("%{?with_" .. name .. "}")
    if wv ~= "" then return wv end
    return default_val
  end

  local defaults = {
    {"srcbase", "/opt/lib"},
    {"py_owner", "root"},
    {"py_group", "root"},
    {"is_pure_python", "0"},
    {"is_bundled_app", "0"},
    {"allow_isolated_build", "0"},
    {"use_cffi", "0"},
    {"use_cython", "0"},
    {"use_rust", "0"},
    {"use_iso_deps", "0"},
    {"use_ldflags_strip", "0"},
    {"use_bsymbolic", "0"},
    {"clean_c_sources", "1"},
    {"is_global_default", "0"},
    {"is_daemon", "0"},
    {"license_file", "LICENSE"},
    {"doclist", "README.md"},
  }
  if rpm.expand("%{?pyver}") == "" then
    print("%global pyver 3.13\\n")
  end
  for _, pair in ipairs(defaults) do
    local k, v = pair[1], pair[2]
    if rpm.expand("%{?" .. k .. "}") == "" then
      print("%global " .. k .. " " .. v .. "\\n")
    end
  end

  local py_iso = resolve_bcond("isolated", "py_isolated", "0")
  print("%global py_isolated " .. py_iso .. "\\n")
  if py_iso == "1" then
    if rpm.expand("%{?with_isolated}") == "" then
      print("%global with_isolated 1\\n")
    end
  elseif rpm.expand("%{?with_isolated}") ~= "" then
    print("%undefine with_isolated\\n")
  end

  print("%global _py_with_tests " .. resolve_bcond("tests", nil, "0") .. "\\n")
  print("%global _py_with_docs " .. resolve_bcond("docs", nil, "0") .. "\\n")
  print("%global _py_with_auto_br " .. resolve_bcond("auto_br", nil, "1") .. "\\n")
  print("%global _py_with_auto_req " .. resolve_bcond("auto_req", nil, "1") .. "\\n")
  print("%global _py_with_iso_check " .. resolve_bcond("iso_check", nil, "1") .. "\\n")
}}%{expand:%{lua:
  local pyver = rpm.expand("%{pyver}")
  local maj_s, min_s = pyver:match("^(%d+)%.(%d+)$")
  local maj, min = tonumber(maj_s) or 0, tonumber(min_s) or 0
  if maj < 3 or (maj == 3 and min < 13) then
    print("%{error:pyver '" .. pyver .. "' is unsupported; Python 3.13+ is required}\\n")
  end
  local py_pkgver = pyver:gsub("%.", "")
  local py_isolated = rpm.expand("%{py_isolated}")
  local is_bundled = rpm.expand("%{is_bundled_app}")
  local is_pure = rpm.expand("%{is_pure_python}")
  local use_iso_deps = rpm.expand("%{use_iso_deps}")
  local srcname = rpm.expand("%{srcname}")
  local srcbase = rpm.expand("%{srcbase}")
  local libdir_name = rpm.expand("%{_lib}")

  local py_prefix = rpm.expand("%{?py_prefix}")
  if py_prefix == "" then
    if py_isolated == "1" then
      py_prefix = srcbase .. "/python" .. py_pkgver
    else
      py_prefix = "/usr"
    end
  end

  local app_prefix = rpm.expand("%{?app_prefix}")
  if app_prefix == "" then
    app_prefix = "/opt/" .. srcname
  end

  local py_target_prefix = rpm.expand("%{?py_target_prefix}")
  if py_target_prefix == "" then
    if is_bundled == "1" then
      py_target_prefix = app_prefix
    else
      py_target_prefix = py_prefix
    end
  end

  local py_subpkg_name = rpm.expand("%{?py_subpkg_name}")
  if py_subpkg_name == "" then
    if is_bundled == "1" then
      py_subpkg_name = srcname
    elseif py_isolated == "1" then
      py_subpkg_name = "python" .. py_pkgver .. "-cs-" .. srcname
    else
      py_subpkg_name = "python" .. py_pkgver .. "-" .. srcname
    end
  end

  local python_bin = py_prefix .. "/bin/python" .. pyver
  local sitelib, sitearch = xg_py_site_paths(python_bin, py_prefix, pyver, libdir_name)

  local py_devel_pkg = rpm.expand("%{?py_devel_pkg}")
  if py_devel_pkg == "" then
    if py_isolated == "1" then
      py_devel_pkg = "python" .. py_pkgver .. "-cs-devel"
    else
      py_devel_pkg = "python" .. py_pkgver .. "-devel"
    end
  end

  print("%global py_pkgver " .. py_pkgver .. "\\n")
  print("%global py_prefix " .. py_prefix .. "\\n")
  print("%global py_devel_pkg " .. py_devel_pkg .. "\\n")
  print("%global app_prefix " .. app_prefix .. "\\n")
  print("%global py_target_prefix " .. py_target_prefix .. "\\n")
  print("%global py_subpkg_name " .. py_subpkg_name .. "\\n")
  print("%global __python3 " .. python_bin .. "\\n")
  print("%global python3_pkgprefix python" .. pyver .. "\\n")
  print("%global python3_pkgversion " .. py_pkgver .. "\\n")
  print("%global python3_version " .. pyver .. "\\n")
  print("%global python3_sitelib " .. sitelib .. "\\n")
  print("%global python3_sitearch " .. sitearch .. "\\n")

  local bs = string.char(92)
  local b2 = bs .. bs
  local function append_unique_regex(macro_name, pat_literal)
    local cur = rpm.expand("%{?" .. macro_name .. "}")
    if cur == "" then
      print("%global " .. macro_name .. " " .. pat_literal:gsub(bs, b2) .. "\\n")
    elseif not cur:find(pat_literal, 1, true) then
      print("%global " .. macro_name .. " " .. cur:gsub(bs, b2) .. "|" .. pat_literal:gsub(bs, b2) .. "\\n")
    end
  end

  if py_isolated == "1" then
    local opt_pd = "^" .. py_prefix .. "/lib(64)?/python[3-9]" .. bs .. ".[[:digit:]]+/site-packages/[^/]+" .. bs .. ".(dist-info|egg-info|egg-link)$"
    append_unique_regex("__pythondist_path", opt_pd)
  end

  if py_isolated == "1" or use_iso_deps == "1" or is_bundled == "1" then
    local nl = string.char(10)
    local orig = rpm.expand("%{?__os_install_post}")
    local lines = {}
    local replaced = false
    for line in orig:gmatch("[^" .. nl .. "]+") do
      local t = line:match("^%s*(.-)%s*$")
      if t ~= "" then
        if t:find("check%-rpaths") then
          table.insert(lines, "    %{?__brp_check_rpaths}")
          replaced = true
        else
          table.insert(lines, "    " .. t)
        end
      end
    end
    if not replaced then
      table.insert(lines, "    %{?__brp_check_rpaths}")
    end
    -- Only suppress/exclude py_target_prefix when it is not /usr (C1 fix)
    local rpath_re = srcbase .. "/"
    local sym_re = "^" .. srcbase .. "/.*$"
    if py_target_prefix ~= "/usr" then
      rpath_re = "(" .. srcbase .. "|" .. py_target_prefix .. ")/"
      sym_re = "^(" .. srcbase .. "|" .. py_target_prefix .. ")/.*$"
      append_unique_regex("__perlcompat_exclude_path", "^" .. py_target_prefix .. "/.*$")
    end
    append_unique_regex("__perlcompat_exclude_path", "^" .. srcbase .. "/.*$")
    print([=[%global __brp_check_rpaths if [ -x /usr/lib/rpm/check-rpaths ]; then _rpath_log=$(mktemp); _rc=0; QA_RPATHS=0x0002 /usr/lib/rpm/check-rpaths 2>"$_rpath_log" || _rc=$?; grep -Ev "^WARNING 0002: .* contains an invalid rpath ']=] .. rpath_re .. [=['" "$_rpath_log" >&2 || :; rm -f "$_rpath_log"; [ "$_rc" -eq 0 ]; fi]=] .. "\\n")
    print("%global __os_install_post \\\\\\n" .. table.concat(lines, " \\\\\\n") .. " \\\\\\n%{nil}\\n")
    append_unique_regex("__libsymlink_exclude_path", sym_re)
  end

  local add_prov = ""
  if is_bundled == "1" then
    add_prov = "^" .. app_prefix .. "/.*" .. bs .. ".so(" .. bs .. "..*)?$"
  elseif is_pure ~= "1" then
    add_prov = "^" .. sitearch .. "/.*" .. bs .. ".so(" .. bs .. "..*)?$"
  end
  if add_prov ~= "" then
    append_unique_regex("__provides_exclude_from", add_prov)
  end

  -- C2 fix: double-escape perl(:MODULE_COMPAT_.*) and append without clobbering existing __requires_exclude
  local soname_re = rpm.expand("%{?libsoname_regex}")
  if soname_re ~= "" then
    append_unique_regex("__requires_exclude", "^(" .. soname_re .. ")$")
  end
  append_unique_regex("__requires_exclude", "^perl" .. bs .. "(:MODULE_COMPAT_.*" .. bs .. ")$")
  if rpm.expand("%{_py_with_auto_req}") == "0" then
    print("%global __pythondist_requires %{nil}\\n")
  end
}}

# ------------------------------------------------------------------------------
# 4. Baseline & Conditional BuildRequires
# ------------------------------------------------------------------------------
%define py_common_buildrequires %{expand:%{lua:
  local pyver = rpm.expand("%{pyver}")
  local pkgver = rpm.expand("%{py_pkgver}")
  local py_isolated = rpm.expand("%{py_isolated}")
  local is_pure = rpm.expand("%{is_pure_python}")
  local is_bundled = rpm.expand("%{is_bundled_app}")
  local use_cffi = rpm.expand("%{use_cffi}")
  local use_cython = rpm.expand("%{use_cython}")
  local use_rust = rpm.expand("%{use_rust}")
  local is_daemon = rpm.expand("%{is_daemon}")

  if py_isolated == "1" then
    print("BuildRequires:  " .. rpm.expand("%{py_devel_pkg}") .. "\\n")
    print("BuildRequires:  " .. rpm.expand("%{py_prefix}") .. "/bin/pip" .. pyver .. "\\n")
  else
    print("BuildRequires:  " .. rpm.expand("%{py_devel_pkg}") .. "\\n")
    print("BuildRequires:  python" .. pkgver .. "-pip\\n")
  end
  if is_pure ~= "1" or is_bundled == "1" then
    print("BuildRequires:  gcc\\n")
  end
  local srcname_l = rpm.expand("%{srcname}"):lower()
  if use_cffi == "1" then
    if rpm.expand("%{use_iso_deps}") == "1" then
      print("BuildRequires:  libffi" .. rpm.expand("%{_suffix}") .. "-devel\\n")
    else
      print("BuildRequires:  libffi-devel\\n")
    end
    if srcname_l ~= "cffi" then
      if py_isolated == "1" then
        print("BuildRequires:  python" .. pkgver .. "-cs-cffi\\n")
      else
        print("BuildRequires:  python" .. pkgver .. "-cffi\\n")
      end
    end
  end
  if use_cython == "1" and srcname_l ~= "cython" then
    if py_isolated == "1" then
      print("BuildRequires:  python" .. pkgver .. "-cs-Cython\\n")
    else
      print("BuildRequires:  python" .. pkgver .. "-Cython\\n")
    end
  end
  if use_rust == "1" then
    -- rustc/cargo are provisioned under /usr/local/bin (not RPM packages);
    -- availability is enforced in %py_setup_env via command -v.
  end
  if is_daemon == "1" then
    local s21 = rpm.expand("%{?SOURCE21}")
    local sc = rpm.expand("%{?sysusers_requires_compat}")
    if s21 ~= "" and sc ~= "" then
      print(sc .. "\\n")
    end
  end
}}

# ------------------------------------------------------------------------------
# 5. Automatic Dependency Generation & EL8 Enforcement
# ------------------------------------------------------------------------------
%define _pydeps_extras %{lua:
  local parts = {}
  local base = rpm.expand("%{?py_extras}")
  if base ~= "" then table.insert(parts, base) end
  if rpm.expand("%{_py_with_tests}") == "1" then table.insert(parts, "test") end
  if rpm.expand("%{_py_with_docs}") == "1" then table.insert(parts, "doc") end
  print(table.concat(parts, ","))
}

%define py_gen_buildrequires \
_pydeps_args="--src-dir . --pyver %{pyver} --mode rpm-br" \
if [ -n "%{_pydeps_extras}" ]; then _pydeps_args="${_pydeps_args} --extras %{_pydeps_extras}"; fi \
if [ "%{allow_isolated_build}" = "1" ]; then _pydeps_args="${_pydeps_args} --isolated-build"; fi \
if [ "%{is_bundled_app}" = "1" ]; then _pydeps_args="${_pydeps_args} --skip-runtime"; fi \
%{__python3} %{_xg_tpl_src}/pkg-pydeps.py ${_pydeps_args} \
if [ -n "%{?extra_br}" ]; then for _ebr in %{extra_br}; do echo "${_ebr}"; done; fi

%define py_check_buildrequires \
if [ "0%{?rhel}" -eq 8 ] && [ "%{_py_with_auto_br}" = "1" ]; then \
  _pydeps_args="--src-dir . --pyver %{pyver} --python-bin %{__python3} --mode check-installed" \
  if [ -n "%{_pydeps_extras}" ]; then _pydeps_args="${_pydeps_args} --extras %{_pydeps_extras}"; fi \
  if [ "%{allow_isolated_build}" = "1" ]; then _pydeps_args="${_pydeps_args} --isolated-build"; fi \
  if [ "%{is_bundled_app}" = "1" ]; then _pydeps_args="${_pydeps_args} --skip-runtime"; fi \
  %{__python3} %{_xg_tpl_src}/pkg-pydeps.py ${_pydeps_args} \
fi

# ------------------------------------------------------------------------------
# 6. Buildroot Hygiene, Compilation & Installation Lifecycle Macros
# ------------------------------------------------------------------------------
%define py_clean_buildroot \
case "%{buildroot}" in \
  ""|"/"|"."|".."|"/bin"|"/boot"|"/dev"|"/etc"|"/home"|"/lib"|"/lib64"|"/opt"|"/proc"|"/root"|"/run"|"/sbin"|"/sys"|"/tmp"|"/usr"|"/var") \
    echo "ERROR: Refusing unsafe buildroot path '%{buildroot}'" >&2; exit 1 ;; \
  *) \
    [ -d "%{buildroot}" ] && rm -rf -- "%{buildroot}" || : ;; \
esac

%define py_setup_env \
export CFLAGS="${CFLAGS:-%{optflags}}" \
export LDFLAGS="${LDFLAGS:-%{build_ldflags}}" \
if [ "%{py_isolated}" = "1" ]; then \
  export PATH="%{py_prefix}/bin:${PATH}" \
  export PKG_CONFIG_PATH="%{py_prefix}/%{_lib}/pkgconfig:%{py_prefix}/lib/pkgconfig${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}" \
fi \
if [ "%{use_iso_deps}" = "1" ]; then \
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
    [ -n "$_pkg" ] && _iso_pkgs="${_iso_pkgs:+${_iso_pkgs} }${_pkg}" || : \
  done \
  if [ -z "$_iso_pkgs" ]; then \
    echo "ERROR: use_iso_deps=1 requires at least one non-empty libpkgN/iso_extra_pkgs" >&2 \
    exit 1 \
  fi \
  export PKG_CONFIG_PATH="${_iso_pc_path}${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}" \
  pkg-config --exists ${_iso_pkgs} \
  _iso_cflags="$(pkg-config --cflags ${_iso_pkgs})" \
  _iso_incs="$(pkg-config --cflags-only-I ${_iso_pkgs})" \
  _iso_libs="$(pkg-config --libs ${_iso_pkgs})" \
  _ld_opts="%{iso_ld_hardening}" \
  if [ "%{use_ldflags_strip}" = "1" ]; then _ld_opts="-Wl,-s ${_ld_opts}"; fi \
  if [ "%{use_bsymbolic}" = "1" ]; then _ld_opts="-Wl,-Bsymbolic ${_ld_opts}"; fi \
  export CFLAGS="${_iso_cflags} ${CFLAGS}" \
  export CXXFLAGS="${_iso_cflags} ${CXXFLAGS:-%{optflags}}" \
  export CPPFLAGS="${_iso_incs} ${CPPFLAGS:-}" \
  export LDFLAGS="${LDFLAGS} ${_iso_libs} ${_iso_rpaths} ${_ld_opts}" \
fi \
if [ "%{use_rust}" = "1" ]; then \
  command -v cargo >/dev/null 2>&1 || { echo "ERROR: cargo not found in PATH" >&2; exit 1; } \
  command -v rustc >/dev/null 2>&1 || { echo "ERROR: rustc not found in PATH" >&2; exit 1; } \
  if [ -z "${RUSTC_WRAPPER:-}" ] && command -v sccache >/dev/null 2>&1; then \
    _py_scc_dir="${SCCACHE_DIR:-%{xg_cache_base}/rust/sccache}" \
    if mkdir -p "$_py_scc_dir" 2>/dev/null && [ -w "$_py_scc_dir" ]; then \
      export SCCACHE_DIR="$_py_scc_dir" RUSTC_WRAPPER="sccache" \
    fi \
  fi \
  if [ "%{?use_crypto}" = "1" ] && [ -n "%{?crypto_base}" ]; then \
    export OPENSSL_NO_VENDOR=1 \
    export OPENSSL_DIR="%{?crypto_base}" \
    export OPENSSL_LIB_DIR="%{?crypto_base}/%{_lib}" \
    export OPENSSL_INCLUDE_DIR="%{?crypto_base}/include" \
  fi \
  if [ -z "${RUSTFLAGS:-}" ] && [ -n "${LDFLAGS:-}" ]; then \
    _rust_links="" \
    for _lf in ${LDFLAGS}; do _rust_links="${_rust_links} -C link-arg=${_lf}"; done \
    export RUSTFLAGS="${_rust_links# }" \
  fi \
fi

%define py_pep517_build \
%py_setup_env \
bash %{_xg_tpl_src}/pkg-pybuild.sh build --python "%{__python3}" --pyver "%{pyver}" --wheel-dir "%{_builddir}/%{buildsubdir}/.rpm-wheels" --src-dir "." --isolated-build "%{allow_isolated_build}" %{?py_wheelhouse:--wheelhouse "%{py_wheelhouse}"}

%define py_pep517_install \
bash %{_xg_tpl_src}/pkg-pybuild.sh install --python "%{__python3}" --pyver "%{pyver}" --buildroot "%{buildroot}" --prefix "%{py_target_prefix}" --wheel-dir "%{_builddir}/%{buildsubdir}/.rpm-wheels" --src-dir "." --files-out "%{_builddir}/%{buildsubdir}/python_pkg.files" --pure "%{is_pure_python}" --bundled "%{is_bundled_app}" --isolated "%{py_isolated}" --owner "%{py_owner}" --group "%{py_group}" --modname "%{?modname}" --binary-name "%{srcname}" --global-default "%{is_global_default}" --clean-c-sources "%{clean_c_sources}" %{?py_wheelhouse:--wheelhouse "%{py_wheelhouse}"} %{?py_allow_binary:--allow-binary "%{py_allow_binary}"} \
if { [ "%{use_iso_deps}" = "1" ] || [ "%{__strip}" = "/bin/true" ]; } && [ "%{is_pure_python}" = "0" ]; then \
  _iso_strip_dir="%{buildroot}%{python3_sitearch}" \
  if [ "%{is_bundled_app}" = "1" ]; then _iso_strip_dir="%{buildroot}%{py_target_prefix}"; fi \
  bash %{_xg_tpl_src}/pkg-isostrip.sh --extra-dir "${_iso_strip_dir}" \
fi

%define py_install_daemon \
if [ "%{is_daemon}" = "1" ]; then \
  _py_exec="%{py_target_prefix}/bin/%{srcname}-%{pyver}" \
  if [ "%{is_bundled_app}" = "1" ]; then _py_exec="%{py_target_prefix}/bin/%{srcname}"; fi \
  if [ -n "%{?SOURCE20}" ]; then \
    install -D -p -m 0644 "%{SOURCE20}" "%{buildroot}%{_unitdir}/%{py_subpkg_name}.service" \
    sed -i -e "s|^ExecStart=/usr/bin/%{srcname}|ExecStart=${_py_exec}|" -e "s|/etc/%{srcname}/%{srcname}.env|%{_sysconfdir}/%{srcname}/%{py_subpkg_name}.env|g" "%{buildroot}%{_unitdir}/%{py_subpkg_name}.service" \
  fi \
  if [ -n "%{?SOURCE21}" ]; then install -D -p -m 0644 "%{SOURCE21}" "%{buildroot}%{_sysusersdir}/%{py_subpkg_name}.conf"; fi \
  if [ -n "%{?SOURCE22}" ]; then \
    install -D -p -m 0644 "%{SOURCE22}" "%{buildroot}%{_tmpfilesdir}/%{py_subpkg_name}.conf" \
    sed -i -e "s|/etc/%{srcname}/%{srcname}.env|%{_sysconfdir}/%{srcname}/%{py_subpkg_name}.env|g" "%{buildroot}%{_tmpfilesdir}/%{py_subpkg_name}.conf" \
  fi \
  if [ -n "%{?SOURCE23}" ]; then install -D -p -m 0640 "%{SOURCE23}" "%{buildroot}%{_sysconfdir}/%{srcname}/%{py_subpkg_name}.env"; fi \
fi

%define py_verify_install \
bash %{_xg_tpl_src}/pkg-pyverify.sh --python "%{__python3}" --buildroot "%{buildroot}" --prefix "%{py_target_prefix}" --pure "%{is_pure_python}" --bundled "%{is_bundled_app}" %{?py_import_modules:--import-modules "%{py_import_modules}"} %{?py_exclude_imports:--exclude-imports "%{py_exclude_imports}"} \
if [ "%{use_iso_deps}" = "1" ] && [ "%{_py_with_iso_check}" = "1" ] && [ "%{is_pure_python}" = "0" ]; then \
  bash %{_xg_tpl_src}/pkg-checkiso.sh --buildroot "%{buildroot}" --srcbase "%{srcbase}" --libsubdir "%{_lib}" --deps "%{?libdep1} %{?libdep2} %{?libdep3} %{?iso_extra_deps}" %{?iso_forbidden_needed:--forbidden "%{iso_forbidden_needed}"} %{?iso_check_stems:--stems "%{iso_check_stems}"} \
fi

%define py_run_tests \
if [ "%{_py_with_tests}" = "1" ]; then \
  if [ "%{py_isolated}" = "1" ]; then \
    export PATH="%{py_prefix}/bin:${PATH}" \
  fi \
  _py_test_path="%{buildroot}%{python3_sitearch}:%{buildroot}%{python3_sitelib}" \
  if [ "%{is_bundled_app}" = "1" ]; then \
    _py_test_path="$(find "%{buildroot}%{py_target_prefix}" -maxdepth 4 -type d -name site-packages | paste -sd: -)" \
  fi \
  PYTHONPATH="${_py_test_path}" PYTHONDONTWRITEBYTECODE=1 %{__python3} -m pytest -v \
fi

%define py_files_daemon %{expand:%{lua:
  if rpm.expand("%{is_daemon}") == "1" then
    local pkg = rpm.expand("%{py_subpkg_name}")
    local svc = rpm.expand("%{srcname}")
    if rpm.expand("%{?SOURCE20}") ~= "" then print(rpm.expand("%{_unitdir}/") .. pkg .. ".service\\n") end
    if rpm.expand("%{?SOURCE21}") ~= "" then print(rpm.expand("%{_sysusersdir}/") .. pkg .. ".conf\\n") end
    if rpm.expand("%{?SOURCE22}") ~= "" then print(rpm.expand("%{_tmpfilesdir}/") .. pkg .. ".conf\\n") end
    print("%dir %attr(0750,root," .. svc .. ") " .. rpm.expand("%{_sysconfdir}/") .. svc .. "\\n")
    if rpm.expand("%{?SOURCE23}") ~= "" then
      print("%config(noreplace) %attr(0640,root," .. svc .. ") " .. rpm.expand("%{_sysconfdir}/") .. svc .. "/" .. pkg .. ".env\\n")
    end
  end
}}

%define py_systemd_scriptlets %{expand:%{lua:
  if rpm.expand("%{is_daemon}") == "1" then
    local pkg = rpm.expand("%{py_subpkg_name}")
    local rhel = tonumber(rpm.expand("%{?rhel}")) or 0
    local fedora = tonumber(rpm.expand("%{?fedora}")) or 0
    if rhel < 10 and fedora == 0 then
      if rpm.expand("%{?SOURCE21}") ~= "" then
        print("%pre -n " .. pkg .. "\\n")
        if rpm.expand("%{?sysusers_create_compat:1}") == "1" then
          print("%sysusers_create_compat %{SOURCE21}\\n")
        end
      end
    end
    print("%post -n " .. pkg .. "\\n%systemd_post " .. pkg .. ".service\\n\\n")
    print("%preun -n " .. pkg .. "\\n%systemd_preun " .. pkg .. ".service\\n\\n")
    print("%postun -n " .. pkg .. "\\n%systemd_postun_with_restart " .. pkg .. ".service\\n")
  end
}}
