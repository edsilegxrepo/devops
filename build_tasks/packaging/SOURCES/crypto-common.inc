# ==============================================================================
# File:          /usr/src/packages/TEMPLATE/SOURCES/crypto-common.inc
# Purpose:       Shared opt-in multi-backend TLS/crypto selector for EL8+ RPM
#                specs (C/C++ isolated stacks and archful Python extensions).
# Usage:         Included when a spec sets %%global use_crypto 1:
#                  %%if %%{use_crypto}
#                  %%include %%{_xg_tpl_src}/crypto-common.inc
#                  %%endif
#
# Profiles (override via rpmbuild --define 'crypto_lib <profile>'):
#   aws-lc      (default) isolated AWS-LC under %%{srcbase}/aws-lc
#   openssl               OS OpenSSL 3.5.x under /usr
#   openssl-cs            isolated OpenSSL under %%{srcbase}/openssl
#                         (defaults: crypto_soname=41, crypto_pc=openssl41;
#                          override via --define 'crypto_soname <N>' or
#                          --define 'crypto_pc <pc_name>')
#
# Exports:
#   crypto_lib, crypto_dep, crypto_soname, crypto_pc, crypto_pkg, crypto_base,
#   crypto_alias (bssl|ossl), crypto_type (boringssl|ossl), crypto_is_iso (0|1),
#   crypto_forbidden_needed, crypto_check_stems, crypto_soname_regex
#   Helper macros: %%crypto_buildrequires, %%crypto_requires
# ==============================================================================

# Ensure base isolation macros (_suffix, srcbase, _prefix_sys) are available
%{!?_xg_tpl_root:%global _xg_tpl_root /usr/src/packages/TEMPLATE}
%{!?_xg_tpl_src:%global _xg_tpl_src %{_xg_tpl_root}/SOURCES}
%{!?srcbase:%include %{_xg_tpl_src}/macros-cs.inc}

%{!?crypto_lib:%global crypto_lib %{iso_default_crypto}}

%if "%{crypto_lib}" == "aws-lc"
%global crypto_dep              aws-lc
%global crypto_soname           %{nil}
%global crypto_pc               aws-lc
%global crypto_pkg              aws-lc
%global crypto_base             %{srcbase}/aws-lc
%global crypto_alias            bssl
%global crypto_type             boringssl
%global crypto_is_iso           1
%global crypto_forbidden_needed libssl\\.so\\.[0-9]+|libcrypto\\.so\\.[0-9]+|libssl41\\.so.*|libcrypto41\\.so.*
%global crypto_check_stems      libssl libcrypto
%global crypto_soname_regex     lib(ssl|crypto)-awslc
%else
%if "%{crypto_lib}" == "openssl"
%global crypto_dep              %{nil}
%global crypto_soname           %{nil}
%global crypto_pc               openssl
%global crypto_pkg              openssl
%global crypto_base             %{_prefix_sys}
%global crypto_alias            ossl
%global crypto_type             ossl
%global crypto_is_iso           0
%global crypto_forbidden_needed libssl-awslc\\.so.*|libcrypto-awslc\\.so.*|libssl41\\.so.*|libcrypto41\\.so.*
%global crypto_check_stems      %{nil}
%global crypto_soname_regex     %{nil}
%else
%if "%{crypto_lib}" == "openssl-cs"
%global crypto_dep              openssl
%{!?crypto_soname:%global crypto_soname 41}
%{!?crypto_pc:%global crypto_pc openssl%{crypto_soname}}
%global crypto_pkg              openssl%{_suffix}
%global crypto_base             %{srcbase}/openssl
%global crypto_alias            ossl
%global crypto_type             ossl
%global crypto_is_iso           1
%global crypto_forbidden_needed libssl\\.so\\.[0-9]+|libcrypto\\.so\\.[0-9]+|libssl-awslc\\.so.*|libcrypto-awslc\\.so.*
%global crypto_check_stems      libssl libcrypto
%global crypto_soname_regex     lib(ssl|crypto)%{crypto_soname}
%else
%{error:Unsupported crypto_lib '%{crypto_lib}' (expected aws-lc, openssl, or openssl-cs)}
%endif
%endif
%endif

%define crypto_buildrequires \
%if "%{crypto_lib}" == "openssl" \
BuildRequires:  %{crypto_pkg}-devel >= 3.5 \
%else \
BuildRequires:  %{crypto_pkg}-devel \
%endif

%define crypto_requires \
%if "%{crypto_lib}" == "openssl" \
Requires:       %{crypto_pkg}-libs%{?_isa} >= 3.5 \
%else \
Requires:       %{crypto_pkg}-libs%{?_isa} \
%endif
