# Python Build Helper (`python_build.sh`)

> [!NOTE]
> The live script resides at [`/usr/src/redhat/SOURCES/python_build.sh`](file:///usr/src/redhat/SOURCES/python_build.sh) and serves the unified dual-mode [`python-xg.spec`](file:///usr/src/redhat/SPECS/python-xg.spec). The former standalone monolith (`CONF`, `wget`, `dnf`/`apt-get`, inline patching, 13-PyPI bundle, `cleanup_mt_delta`) has been retired.

## 1. Overview and Objectives

`python_build.sh` is a **slim, flag-driven execution helper** for building Python **3.13+ / 3.14+ / 3.15+** in both dual-mode RPM layouts:
*   **Isolated (`--isolated 1`)**: Installs under versioned `/opt/lib/python3XX` (`python3XX-cs`, optional `-mt`) with `$ORIGIN`-first immutable `DT_RPATH`.
*   **Non-isolated alt-python (`--isolated 0`)**: Installs under `/usr` (`python3XX`, optional `-mt`) while still linking isolated `/opt/lib/*` C dependencies (`aws-lc` default or `openssl`/`openssl-cs`, `expat`, `sqlite`, `zlib-ng`, `bzip2`, `xz`, `libffi`, `libzstd`, `libb2`).

**Division of responsibilities:**
*   `python_build.sh` owns **execution only** (`configure`, `build`, `install`, `verify`, `archive`, `all`).
*   `python-xg.spec` + `TEMPLATE/SOURCES/{iso-common.inc,crypto-common.inc}` own **policy, versions, `PatchN:`, `BuildRequires`, subpackages, and ELF stripping / `pkg-checkiso.sh` gating**.

## 2. Lifecycle Steps (`--step`)

| Step | Action |
| :--- | :--- |
| `configure` | Runs `setup_iso_env()`, regenerates `configure` only if missing or older than `configure.ac` (downgrading `AC_PREREQ([2.7x])` to `[2.69]` when host `autoconf < 2.71`), runs `./configure`, and optionally installs prebuilt JIT stencils (`--jit-stencils-src` / `--jit-stencils-dst`). |
| `build` | Unsets caller `PYTHONPATH`, `PYTHONHOME`, `LD_PRELOAD`, `LIBS`, `CFLAGS`, `CXXFLAGS`, `CPPFLAGS`, `LDFLAGS`, and `LDFLAGS_NODIST` so `make` uses only the `CONFIGURE_*` flags baked into `Makefile` (preventing doubled RPATH entries), then runs `make -C "$BUILD_DIR" -j"${JOBS}"`. |
| `install` | Runs `make install DESTDIR="$BUILDROOT"`, creates `purelib`/`platlib` `site-packages`, writes multilib `pyconfig.h` wrapper (`pyconfig-64.h`/`pyconfig-32.h`), optionally runs offline `ensurepip` (`--ensurepip 1`), installs versioned `pygettext`/`msgfmt`/`pathfix` scripts, byte-compiles stdlib with `-s "$BUILDROOT" -p /` (failures are fatal), scrubs `BUILDROOT` from metadata targets, and performs `ISOLATED=0` / `EXTRAS=0` / `MT=1` cleanup. |
| `verify` | Optionally runs `check-pyc-timestamps.py` via `py_staged_exec`, executes an inline runtime smoke test (stdlib C extensions, Expat, SQLite, SHA-256, SSL context, PEP 784 `zstd` on 3.14+, `sysconfig` leak check), scans `METADATA_TARGETS` for `BUILDROOT` leaks, verifies `_curses` does not link narrow `libncurses.so`, and optionally runs `inspect_python.py --core-only`. |
| `archive` | Creates a relocatable `.tar.xz` atomically (`tmp.$$` → `mv -f`, mode `0644`) using `${SRCBASE}/xz/bin/xz` when present (`XZ_OPT="-T0"`). |
| `all` | Runs `configure` → `build` → `install` → `verify`. |

## 3. Key Architecture & Hygiene Details

### 3.1 `LDFLAGS` vs `LDFLAGS_NODIST`
*   **User-facing `LDFLAGS`** stays clean for `sysconfig` and downstream C extensions (no `-Wl,-Bsymbolic`, no literal `$$ORIGIN`, no blanket `/opt/lib` RPATHs): only `-Wl,--disable-new-dtags -Wl,--as-needed -Wl,-z,relro -Wl,-z,now` plus non-isolated caller flags.
*   **Build-only `LDFLAGS_NODIST`** holds `-Wl,-rpath,'$$ORIGIN' -Wl,-rpath,${PREFIX}/${PLATLIBDIR} -Wl,-z,origin` (when `--isolated 1`), all isolated dep `-Wl,-rpath` / `-Wl,-rpath-link` entries, and `-Wl,-Bsymbolic`.
*   **`CFLAGS`** strips RPM `-O2`, `-flto=auto`, and `-ffat-lto-objects` so CPython's `-O3` / `--with-lto` (or `-O0 -Wno-cpp` for `--pydebug 1`) applies cleanly without polluting downstream extensions.
*   **Per-module env vars**: Exports `LIBEXPAT_CFLAGS`/`LIBEXPAT_LDFLAGS`, `LIBSQLITE3_CFLAGS`/`LIBSQLITE3_LIBS` (with explicit dep RPATHs), and `OPENSSL_INCLUDES`/`OPENSSL_LDFLAGS`/`OPENSSL_LIBS`.

### 3.2 Staged Interpreter Execution (`py_staged_exec`)
Runs the newly staged `${BUILDROOT}${PREFIX}/bin/python${PYBASEVT}` with explicit `PYTHONHOME`, `LD_LIBRARY_PATH`, and `LD_PRELOAD` pointing to the staged `libpython${PYBASEVT}.so.1.0` so `DT_RPATH` never resolves a previously installed host `libpython` under `/opt/lib`.

### 3.3 Shared Metadata Targets (`collect_metadata_targets`)
Both `step_install` (scrubbing `BUILDROOT` strings) and `step_verify` (leak scanning) call `collect_metadata_targets()` covering `bin/`, `<platlibdir>/pkgconfig/`, `config-*`, and `_sysconfigdata*.py` in both `platlib` and `pylib`.

### 3.4 Isolation & Side-by-Side Safety
*   **Offline `ensurepip` (`--ensurepip 1`, non-debug)**: Runs `py_staged_exec -I -m ensurepip --default-pip`. When `--mt 1`, deletes non-`t` `pip`, `pip3`, and `pip${PYVER}` emitted by `ensurepip`; when `--mt 0`, links `pip3` and `pip` to `pip${PYBASEVT}`. Recompiles `site-packages` bytecode with the final `${PREFIX}` path.
*   **Non-isolated cleanup (`--isolated 0`)**: Unconditionally removes unversioned OS-conflicting files (`python`, `python3`, `python-config`, `python3-config`, `pydoc`, `pydoc3`, `idle`, `idle3`, `pip`, `pip3`, `pygettext*.py`, `msgfmt*.py`, `pathfix*.py`, `libpython3.so`, `python.pc`, `python3.pc`, `python-embed.pc`, `python3-embed.pc`, `python.1*`, `python3.1*`).
*   **Generic `python` symlink**: Created only when `--isolated 1 --mt 0 --pydebug 0`.
*   **Prebuilt JIT stencils**: When `--jit-stencils-src` is supplied, validates the source file exists and auto-detects the target filename from `${BUILD_DIR}/Makefile` (`JIT_STENCILS_H` on 3.15 or `REGEN_JIT_COMMAND` triple on 3.14) when `--jit-stencils-dst` is omitted or `auto`.

## 4. Command Line Arguments

| Argument | Default | Description |
| :--- | :--- | :--- |
| `--step <phase>` | `all` | `configure`, `build`, `install`, `verify`, `archive`, or `all`. |
| `--pyver <ver>` | **REQUIRED** | Target Python version (e.g., `3.13.18`, `3.14.11`, `3.15.3`). |
| `--pyshortver <s>` | `${PYVER//./}` | Short version override (e.g., `314`). |
| `--prefix <dir>` | **REQUIRED** | Install prefix (e.g., `/opt/lib/python314` or `/usr`). |
| `--platlibdir <dir>` | `lib64` | Platform library directory name. |
| `--src-dir <dir>` | `.` | Unpacked CPython source directory. |
| `--build-dir <dir>` | `<src>/build/<variant>` | Out-of-tree build directory (`optimized`, `debug`, `freethreading`, `freethreading-debug`). |
| `--buildroot <dir>` | `""` | Staging `DESTDIR` (required for `install`, `verify`, `archive`). |
| `--isolated <0\|1>` | `0` | `1` for isolated `/opt/lib/python3XX` layout (`$ORIGIN` RPATH, `python` symlink); `0` for `/usr` alt-python cleanup. |
| `--mt <0\|1>` | `0` | `1` enables `--disable-gil` and `t` ABI suffix. |
| `--optimizations <0\|1>` | `1` | `1` enables `--enable-optimizations` (PGO) on non-debug builds. |
| `--computed-gotos <0\|1>` | `1` | Controls `--with-computed-gotos=yes/no`. |
| `--extras <0\|1>` | `0` | `0` passes `--disable-test-modules` and strips `idle*`. |
| `--pydebug <0\|1>` | `0` | `1` enables `--with-pydebug`, `-O0 -Wno-cpp`, and `d` ABI suffix (skips LTO/PGO/`ensurepip`/`compileall`). |
| `--ensurepip <0\|1>` | `0` | `1` bootstraps offline `pip` from the bundled `ensurepip` wheel. |
| `--crypto-base <dir>` | `/opt/lib/aws-lc` | Isolated crypto prefix (used for `--with-openssl-rpath`). |
| `--crypto-pc <name>` | `aws-lc` | `pkg-config` profile name for the TLS backend (e.g., `aws-lc`, `openssl`). |
| `--crypto-is-iso <0\|1>` | `1` | `1` adds `--crypto-base` to `PKG_CONFIG_PATH`, dep RPATHs, and `--with-openssl-rpath`. |
| `--srcbase <dir>` | `/opt/lib` | Root directory for isolated C dependencies. |
| `--iso-deps <list>` | `""` | Space-separated isolated dependency directory names under `--srcbase`. |
| `--iso-stems <list>` | `""` | Space-separated extra library stems passed to `inspect_python.py --stems`. |
| `--pathfix <path>` | `""` | Path to `pathfix.py` (streamed from `%{_user_scripts_dir}`). |
| `--inspector <path>` | `""` | Path to `inspect_python.py` (streamed from `%{_user_scripts_dir}`). |
| `--run-inspector <0\|1>` | `0` | `1` runs `--inspector --verbose --core-only` during `verify`. |
| `--pyc-check <path>` | `""` | Path to `check-pyc-timestamps.py`. |
| `--archive-out <path>` | `""` | Output `.tar.xz` path (required for `archive`). |
| `--archive-subdir <dir>` | `--prefix` | Relative directory inside `--buildroot` to archive. |
| `--extra-config <str>` | `""` | Extra arguments appended to `./configure`. |
| `--extra-cflags <str>` | `""` | Extra tokens appended to `CFLAGS`. |
| `--jobs <n>` | `$(nproc)` | Parallel build and `compileall` job count. |
| `--jit-stencils-src <path>` | `""` | Prebuilt JIT stencil header to copy into `--build-dir`. |
| `--jit-stencils-dst <name>` | `""` | Target stencil filename in `--build-dir` (`auto` detects from `Makefile`). |
| `-h`, `--help` | — | Print script header usage and exit `0`. |

## 5. RPM Usage Examples (`python-xg.spec`)

```bash
# Default: Python 3.14.11 alt-python under /usr consuming /opt/lib C libs
rpmbuild -ba /usr/src/redhat/SPECS/python-xg.spec

# Isolated /opt/lib/python314 (python314-cs)
rpmbuild -bb --with isolated /usr/src/redhat/SPECS/python-xg.spec

# Isolated 3.15.3 Free-Threading with OpenSSL backend and external inspector
rpmbuild -bb --with isolated --with mt --with inspect \
  --define 'py_version 3.15.3' \
  --define 'crypto_lib openssl-cs' \
  /usr/src/redhat/SPECS/python-xg.spec

# Isolated 3.14.11 with experimental JIT (prebuilt stencils, GIL only)
rpmbuild -bb --with isolated --with jit \
  --define 'py_version 3.14.11' \
  /usr/src/redhat/SPECS/python-xg.spec
```
