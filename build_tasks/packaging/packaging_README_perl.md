# Enterprise Perl RPM Packaging Framework Guide
### Unified EL8+ Mandatory-Isolated Perl Packaging (`/opt/lib/perl5`, Pure-Perl, XS, `/opt/lib` C Dependencies & Multi-Backend Crypto)

This guide documents the shared template, macro layer, naming rules, isolation architecture, and best practices for building **Perl** modules (`perl-cs-<Dist>`) alongside the mandatory isolated **`perl-cs` 5.44.0** runtime across **Enterprise Linux 8, 9, and 10+**.

---

## Table of Contents
1. [Overview and Governance Policy](#1-overview-and-governance-policy)
2. [Architecture and Design Choices](#2-architecture-and-design-choices)
   - [Mandatory-Isolated Macro Strategy (`perl-common.inc`)](#mandatory-isolated-macro-strategy-perl-commoninc)
   - [Naming Convention & Side-by-Side Coexistence](#naming-convention--side-by-side-coexistence)
   - [Include Ordering & Architecture Diagram](#include-ordering--architecture-diagram)
3. [Current Perl Stack Inventory](#3-current-perl-stack-inventory)
4. [Complete Perl `TEMPLATE` Objects Catalog](#4-complete-perl-template-objects-catalog)
5. [Helper Macro & Template Toggle Reference](#5-helper-macro--template-toggle-reference)
6. [Security, Isolation & Cross-Release Portability](#6-security-isolation--cross-release-portability)
7. [Step-by-Step Packaging & Verification Examples](#7-step-by-step-packaging--verification-examples)

---

## 1. Overview and Governance Policy

- **`perl-cs-xg.spec` is mandatory isolated** (Perl 5.44.0 under `/opt/lib/perl5`, supplying `/etc/rpm/includes/macros.perl-cs.inc`).
- **Every Perl module spec** (`perl-<Dist>-xg.spec`) is **mandatory isolated** via [perl-common.inc](./SOURCES/perl-common.inc): it builds `perl-cs-<Dist>` against `/opt/lib/perl5` and emits a single `perl-cs-<Dist>-*.src.rpm` via plain `rpmbuild -ba`. Perl modules must **never** replace OS Perl modules.
- **`mod_perl-xg.spec` is tied to `perl-cs`** (links `perl-cs`, `apr-cs`, `apr-util-cs`, `expat-cs`, `openldap-cs`, and `crypto-common.inc` into `/usr/lib64/httpd/modules/mod_perl.so`).

---

## 2. Architecture and Design Choices

### Mandatory-Isolated Macro Strategy (`perl-common.inc`)

| Property | Value |
| --- | --- |
| Package prefix (`%{perl_pkg_prefix}`) | `perl-cs` (`perl%{_suffix}`) |
| Package name | `perl-cs-<Dist>` |
| Pure-Perl dir (`%{perl_vendorlib}`) | `/opt/lib/perl5/lib/vendor_perl` |
| XS arch dir (`%{perl_vendorarch}`) | `/opt/lib/perl5/lib64/vendor_perl` |
| CLI dir (`%{perl_bin_dir}`) | `/opt/lib/perl5/bin` (shebangs pinned to `#!%{perl_bin}`; symlinked into `/usr/local/bin` by default via `symlinks.files`) |
| Man dir (`%{perl_man_dir}`) | `/opt/lib/perl5/share/man` (gzipped via `gzip -9n`) |
| BuildRequires (`%perl_buildrequires`) | `coreutils`, `findutils`, `make`, `perl-cs`, `perl-cs-devel`, `perl-cs-libs` |
| Runtime Requires (`%perl_requires_runtime`) | `perl-cs-interpreter`, `perl-cs-libs` |
| Namespace filtering | Appends `^%{perl_prefix}/.*$` to `__provides_exclude_from` and `^(perl\|libperl).*` to `__requires_exclude` (preserving any C-dep SONAME regexes) |
| Standalone ELF/RPATH post-hooks | Installed when `iso-common.inc` is absent (`QA_RPATHS=0x0002`, `brp-strip`, EL10 exclusions) |

### Naming Convention & Side-by-Side Coexistence

- Module specs use `Name: %{perl_pkg_prefix}-<Dist>` (matching `php86-cs-*` and `pythonXXX-cs-*`).
- CLI binaries and man pages **must** use `%{perl_bin_dir}` and `%{perl_man_dir}` (never hardcoded `/usr/bin` or `/usr/share/man`) so `perl-cs-*` packages always coexist cleanly with OS Perl.
- `%perl_makefile_install` rewrites `#!/usr/bin/env perl` and `#!/usr/bin/perl` shebangs under `%{perl_bin_dir}` to `#!%{perl_bin}` and symlinks CLIs into `/usr/local/bin` by default (recorded in `symlinks.files`; use `%files -f symlinks.files` when `has_bins=1`, or disable with `--define 'perl_symlink_bins 0'`). Never symlink `perl` itself into `/usr/local/bin`.
- Never use `%{name}` in `Source0:`/`Patch*:` filenames (`%{name}` expands to `perl-cs-<Dist>`).
- Never call `%{?perl_default_filter}` alongside `perl-common.inc` — let `perl-common.inc` handle filtering.

### Include Ordering & Architecture Diagram

```mermaid
flowchart TD
    TOG["%bcond_with tests / docs\nFeature toggles (is_pure_perl, has_bins, has_mans, use_iso_deps, use_crypto)"]
    ISO["iso-common.inc\n(optional: XS linking /opt/lib C deps)"]
    PERL["perl-common.inc\n(loads macros.perl-cs.inc)"]
    CRY["crypto-common.inc\n(optional: aws-lc / openssl / openssl-cs)"]
    IS["Mandatory Isolated Output\nperl-cs-<Dist>\n/opt/lib/perl5/{lib,lib64}/vendor_perl\n/opt/lib/perl5/{bin,share/man}"]

    TOG -->|"use_iso_deps=1 or use_crypto=1"| ISO
    ISO --> PERL
    TOG -->|"pure Perl or core-only XS"| PERL
    PERL -->|"use_crypto=1"| CRY
    PERL --> IS
```

1. When `use_iso_deps=1` or `use_crypto=1`, include `iso-common.inc` **before** `perl-common.inc` so `iso_strip_elf` is defined and `perl-common.inc` skips standalone `__os_install_post`.
2. `perl-common.inc` automatically clears `with_tests`/`with_docs` unless `--with tests`/`--with docs` was passed (preventing `iso-common.inc`'s `0` default from activating RPM's definedness-based `%{with ...}` checks).

---

## 3. Current Perl Stack Inventory

| Spec | Mode | Type | Notes |
| --- | --- | --- | --- |
| `perl-cs-xg.spec` | **Mandatory isolated** | Core runtime (5.44.0) | Ships `/etc/rpm/includes/macros.perl-cs.inc`, uses `iso-common.inc` + `crypto-common.inc` |
| `perl-BSD-Resource-xg.spec` | **Mandatory isolated** (`perl-common.inc`) | XS (archful) | Required by `mod_perl` as `perl-cs-BSD-Resource` |
| `perl-Linux-Pid-xg.spec` | **Mandatory isolated** (`perl-common.inc`) | XS (archful) | Required by `mod_perl` as `perl-cs-Linux-Pid` |
| `perl-Image-ExifTool-xg.spec` | **Mandatory isolated** (`perl-common.inc`) | Pure-Perl (`noarch`) + CLI + mans | Isolates `exiftool` and man pages into `/opt/lib/perl5/{bin,share/man}` |
| `mod_perl-xg.spec` | **Isolated `perl-cs`** | Apache module (`mod_perl.so`) | Links `perl-cs`, `apr-cs`, `apr-util-cs`, `expat-cs`, `openldap-cs`, `crypto-common.inc` |

> **Stack orchestration:** Build order across the wider stack is managed by `/usr/src/redhat/rebuild-stack.sh` (a stack-wide tool, not Perl-specific). With `--scope perl`, it builds `perl-cs`, `perl-BSD-Resource-xg.spec`, `perl-Linux-Pid-xg.spec`, `mod_perl-xg.spec`, and `perl-Image-ExifTool-xg.spec` once each via `rpmbuild -ba` (5 steps).

---

## 4. Complete Perl `TEMPLATE` Objects Catalog

| Path (under `/usr/src/packages/TEMPLATE/`) | Role |
| --- | --- |
| [`SPECS/pkg-perl-template-xg.spec`](./SPECS/pkg-perl-template-xg.spec) | Master mandatory-isolated `ExtUtils::MakeMaker` spec template |
| [`SOURCES/perl-common.inc`](./SOURCES/perl-common.inc) | Shared mandatory-isolated Perl macro layer |
| [`SOURCES/iso-common.inc`](./SOURCES/iso-common.inc) | Optional `/opt/lib` C isolation layer (XS modules with C deps) |
| [`SOURCES/crypto-common.inc`](./SOURCES/crypto-common.inc) | Optional TLS/crypto selector (`aws-lc`, `openssl`, `openssl-cs`) |
| [`SOURCES/pkg-isostrip.sh`](./SOURCES/pkg-isostrip.sh) | `Source98`: ELF stripper (`--extra-dir %{buildroot}%{perl_vendorarch}/auto`) |
| [`SOURCES/pkg-checkiso.sh`](./SOURCES/pkg-checkiso.sh) | `Source99`: ELF `DT_NEEDED`/`DT_RPATH`/`ldd` verifier |
| [`packaging_README_perl.md`](./packaging_README_perl.md) | This reference guide |

> Keep all shared `SOURCES/*` files byte-for-byte identical between `/usr/src/packages/TEMPLATE/SOURCES/` and `/usr/src/redhat/SOURCES/`.

---

## 5. Helper Macro & Template Toggle Reference

### `perl-common.inc` Helper Macros

| Macro | Purpose |
| --- | --- |
| `%perl_buildrequires` | Emits common `BuildRequires` for isolated Perl (add `gcc` for XS modules) |
| `%perl_requires_runtime` | Emits `perl-cs-interpreter` + `perl-cs-libs` |
| `%perl_iso_setup_env` | Runs `%iso_setup_env`, `unset LIBS`, appends system `PKG_CONFIG_PATH` |
| `%perl_clean_buildroot` | Safely removes `%{buildroot}` (refuses critical system paths) |
| `%perl_makefile_build [args]` | Prepends `%{perl_prefix}/bin`, runs `perl_ext_env_unset`, `Makefile.PL INSTALLDIRS=vendor OPTIMIZE="%{optflags}" NO_PACKLIST=1`, `%make_build` (forwarding `LDDLFLAGS="-shared ${LDFLAGS:-} -Wl,-rpath,%{perl_archlib}/CORE"` when `use_iso_deps=1` so `ExtUtils::MakeMaker` preserves `DT_RPATH`) |
| `%perl_makefile_install` | Cleans buildroot, runs `make pure_install DESTDIR=%{buildroot}` (redirecting vendor bin/script/man dirs), removes `.packlist`/`perllocal.pod`/empty `*.bs`/empty dirs, pins Perl script shebangs to `#!%{perl_bin}`, symlinks `%{perl_bin_dir}/*` into `%{_prefix_local}/bin` via `symlinks.files` (ON by default; `perl_symlink_bins 0` disables), runs `gzip -9n` on man pages, runs `%{_fixperms}` |
| `%perl_strip_xs` | Runs `bash %{SOURCE98} --extra-dir %{buildroot}%{perl_vendorarch}/auto` (+ `--bindir %{buildroot}%{perl_bin_dir}` when `has_bins=1`) `--remove-la --remove-a` |
| `%perl_check_load Mod` | Smoke-loads `Mod` via `%{__perl} -I%{buildroot}%{perl_vendorarch} -I%{buildroot}%{perl_vendorlib} -MMod -e 1` |

### `pkg-perl-template-xg.spec` Toggles (`%{!?...}` supports in-file edits and `--define`)

| Toggle | Default | Description |
| --- | --- | --- |
| `is_pure_perl` | `0` | `1` = `noarch` (`%{perl_vendorlib}`); `0` = XS archful (`%{perl_vendorarch}` + `gcc`) |
| `has_bins` | `0` | `1` = package CLI scripts under `%{perl_bin_dir}` (uses `%files -f symlinks.files` for `/usr/local/bin` symlinks) |
| `perl_symlink_bins` | `1` | `1` = symlink `%{perl_bin_dir}/*` into `%{_prefix_local}/bin` (default ON); `0` = skip symlinks |
| `has_mans` | `0` | `1` = package `man1`/`man3` pages under `%{perl_man_dir}` |
| `use_iso_deps` | `0` | `1` = load `iso-common.inc`, enable `%perl_iso_setup_env`, `%perl_strip_xs`, `%iso_check_elf` |
| `use_crypto` | `0` | `1` = enable `crypto-common.inc` (XS only; `crypto_lib=openssl` skips isolation steps when `use_iso_deps=0`) |
| `with_iso_check` | `1` | Run `%iso_check_elf` in `%check` when `use_iso_deps=1` |

---

## 6. Security, Isolation & Cross-Release Portability

- **EL8 RPM 4.14 safe:** Zero `%elif`, `%bcond <name> <0|1>`, or `%patchlist`; `%` escaped as `%%` in comments.
- **EL10 `perlcompat.attr` & `libsymlink.attr`:** Automatically excluded under `^%{srcbase}/.*$` via `__perlcompat_exclude_path` and `__libsymlink_exclude_path` (in both `iso-common.inc` and standalone `perl-common.inc`).
- **`DT_RPATH` discipline:** Uses `QA_RPATHS=0x0002` (never disables `check-rpaths` outright) and `pkg-checkiso.sh` for XS modules linking `/opt/lib` C libraries.
- **Deprecated tags removed:** No `Group:`, `BuildRoot:`, `%clean`, `%defattr`, or manual `eval` `perl(:MODULE_COMPAT_...)` shell-outs.

---

## 7. Step-by-Step Packaging & Verification Examples

```bash
# Scaffold a new module spec
cp /usr/src/packages/TEMPLATE/SPECS/pkg-perl-template-xg.spec SPECS/perl-My-Mod-xg.spec
cp /usr/src/packages/TEMPLATE/SOURCES/perl-common.inc SOURCES/

# Build isolated package (perl-cs-My-Mod) and single perl-cs-My-Mod-*.src.rpm
rpmbuild -ba SPECS/perl-My-Mod-xg.spec

# Build with upstream tests enabled
rpmbuild -ba --with tests SPECS/perl-My-Mod-xg.spec

# Inspect generated RPM requirements (confirm zero OS perl(*) leaks)
rpm -qpR RPMS/x86_64/perl-cs-My-Mod-*.rpm

# Verify XS module isolation (when linking /opt/lib C libraries)
eu-readelf -d /opt/lib/perl5/lib64/vendor_perl/auto/My/Mod/Mod.so | grep -E 'NEEDED|RPATH|RUNPATH'
```
