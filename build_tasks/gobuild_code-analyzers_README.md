# Go Build Pipeline: Code Analyzers

## Application Overview and Objectives
The **Go Build Pipeline for Code Analyzers** is an automated shell-based build system designed to compile, cross-compile, and package a curated suite of 22 essential Go development and static analysis tools.

### Core Objectives:
*   **Automated Build Management**: Streamline the process of fetching, updating, and compiling multiple disparate tool repositories into a unified distribution.
*   **Cross-Platform Portability**: Generate high-performance, statically linked binaries for both **Windows (AMD64)** and **Linux (AMD64/musl)** using a single command.
*   **Advanced Cross-Compilation**: Utilize the **Zig toolchain** as a drop-in C compiler replacement to enable `CGO_ENABLED=1` builds (necessary for tools like Delve) with zero external library dependencies.
*   **Version Traceability**: Automatically derive semantic versions or commit timestamps to ensure every build is uniquely identifiable and reproducible.
*   **Performance**: Leverage multi-core parallelism to build the entire suite simultaneously, significantly reducing total compilation time.

---

## Architecture and Design Choices

### 1. Modular "Plug-and-Play" Wrappers & Shared Pipeline
15 standard/parameterized tools delegate directly to the shared `buildStandardTool` pipeline (including custom `ldflag_mode` support for `gofumpt` and `golangci-lint`), while tools requiring custom cloning, patching, local-source builds, or multi-binary builds (`build_staticcheck`, `build_gopls`, `build_delve`, `build_gosec`, `build_gosanitize`, `build_nilness`, and `build_goleak`) remain dedicated `build_<tool>` functions dispatched via `build --scope ...`.

### 2. Subshell Isolation
Tool build pipelines execute within subshells `(...)`. This ensures that environment variable modifications (like `PKG_NAME`, `PKG_BIN`, or tool-specific `GO_OPTS`) do not leak between builds, enabling safe parallel execution.

### 3. Zig & CGO Integration
By routing C-compilation through Zig (`zig cc`), the script bypasses traditional cross-compilation headaches. It targets `x86_64-linux-musl` for Linux and `x86_64-windows-gnu` for Windows so CGO binaries (like `dlv`) run cleanly across environments. Note that Linux targets (`linux` in `GOOS_LIST`) are compiled/staged before Windows PE targets so Cygwin/MSYS2 `mv` does not alias extensionless ELF binaries onto `.exe` files.

### 4. Process-Based Parallelism
When `--scope` resolves to more than one tool in `build` mode, the script backgrounds each tool build, tracks their PIDs in `pid_map`, and monitors completion via `wait -n -p` on Bash 5.1+ (with a clean per-PID `wait` fallback for Bash 4.x / 5.0). When `--scope` resolves to a single tool, it runs synchronously with direct console output.

### 5. Absolute Binary Tracking & Fallback Discovery
Each build engine (`codeBuild` and `codeInstall`) exports `PKG_BIN_PATH` (matching the host binary extension `${OS_EXT}`) upon compilation and verifies staged outputs via `finalizeBuiltBinaries`. Downstream helpers (`pkgVersion` and `generateArchive`) resolve the staging directory cleanly through `resolveBuildBinDir` (preferring `PKG_BIN_PATH` with relative `BUILD_HOME` fallback).

### 6. Cross-Platform Environment Detection
All modes (`build`, `deploy`, `diag`, `package`, and standalone maintenance) are compatible with **Cygwin**, **MSYS2/Git-Bash**, **WSL**, and **native Linux**. The script detects the host environment, sets `HOST_PLATFORM` (`windows` or `linux`), `IS_WSL`, and drive prefixing:
- **Cygwin**: Uses `/cygdrive/` (e.g., `/cygdrive/c/`), `HOST_PLATFORM=windows`, `OS_EXT=.exe`.
- **MSYS2**: Uses native POSIX drive roots (e.g., `/c/`), `HOST_PLATFORM=windows`, `OS_EXT=.exe`.
- **WSL**: Detected via `WSL_DISTRO_NAME` / `WSL_INTEROP` / `/proc/version`; uses `/mnt/` (`DEFAULT_INSTALL_BASE=/mnt/f/stage/install` if `/mnt/f` exists, else `$HOME/stage/install`), `HOST_PLATFORM=linux`, `OS_EXT=""`.
- **Native Linux**: Native POSIX paths (`DEFAULT_INSTALL_BASE=$HOME/stage/install`), `HOST_PLATFORM=linux`, `OS_EXT=""`.

This dynamic resolution selects the matching OS archive format automatically during `deploy` and `diag` (`distrib` / `binaries`) modes (`.zip` / `.exe` for Windows, `.tar.xz` / extensionless binaries for Linux) and adapts `codeInstall` paths using `go env GOHOSTOS`.

### 7. Cygwin/WSL-Windows Interoperability
For `go version -m` metadata inspection (`pkgVersion meta` and `queryBinaryVersion` via `toHostToolchainPath`), the script converts POSIX paths via `cygpath -w` (Cygwin/MSYS2) or `wslpath -w` (when invoking Windows `go.exe` from WSL) so Windows Go binaries receive valid paths.

### 8. Bash Strict Mode, Instance Locking, & Hardening
The script runs under `set -euo pipefail`, cleans up orphaned background jobs and lock directories via `EXIT`/`INT`/`TERM` traps, and acquires an atomic directory lock (`LOCK_DIR`) before any mutating operation (`build`, `deploy`, `package`, `--clean-cache`, or `--purge-distrib`; read-only `diag` does not require locking).

### 9. Defensive Variable & Path Management
*   **Immutability**: Critical configuration constants (platform, `IS_WSL`, `DEFAULT_INSTALL_BASE`, `DEFAULT_DEPLOY_DIR_WINDOWS="d:/dev/ci-tools"`, `DEFAULT_DEPLOY_DIR_LINUX="/u01/tools"`, `DEFAULT_PACKAGE_BASE`, `DEFAULT_ZIG_BIN`, Zig compiler strings) and resolved runtime directories (`INSTALL_BASE`, `COMPILE_BASE`, `DISTRIB_BASE`, `DEPLOY_DIR`, `PACKAGE_BASE`, `DO_FLATTEN`, `DO_DEPLOY_MANIFEST`, `DO_PKG_PURGE`) are declared `readonly` before execution.
*   **Validation**: Paths canonicalize via `cygpath -u` (Cygwin/MSYS2), `wslpath -u` (Windows drive paths in WSL), and `realpath -m`, reject traversal (`..`) and filesystem/system/drive roots (`/`, `/cygdrive/<x>`, `/mnt/<x>`, `/<x>` via `validateBasePath`), and enforce non-overlapping workspaces (`assertDisjointPaths`) for mutating `build`, maintenance, `deploy`, and `package` runs (read-only `diag` validates roots via `validateBasePath` without rejecting nested inspection paths). In `deploy` mode, archive member paths are validated to be flat and free of `..` or path separators before extraction.
*   **Safe Expansion**: Variable accesses use defensive parameter expansion (e.g., `${VAR:-}`) to remain safe under `set -u`.

---

## Data Flow and Control Logic

### Operational Flow Diagram
```mermaid
flowchart TD
    Start(["Execute Script"]) --> ParseArgs["Parse CLI Arguments (--flag=val normalized)"]
    ParseArgs --> CliErr{"Invalid CLI arg?"}
    CliErr -- Yes --> ExitErr["Print Error/Hint & Exit 1"]
    CliErr -- No --> HelpReq{"--help or -h?"}
    HelpReq -- Yes --> ShowHelp0["Display Help & Exit 0"]
    HelpReq -- No --> ValidatePaths["Normalize Paths, Assert Disjoint/Safe, Validate Modes & --report-type"]

    ValidatePaths --> ModeBranch{"Selected Mode?"}
    ModeBranch -- None + No Maint Flags --> ShowHelp1["Display Help & Exit 1"]
    ModeBranch -- Maintenance Only --> MaintExec["Acquire Lock -> cleanCache / purgeDistrib -> Exit 0"]
    ModeBranch -- diag --> DiagExec["reportDistrib / reportBinaries / reportPackages (--report-type, --scope) -> Exit 0"]
    ModeBranch -- deploy --> DeployExec["Acquire Lock -> deployDistrib (Windows .zip / Linux .tar.xz) -> Exit"]
    ModeBranch -- package --> PackageExec["Acquire Lock -> packageDistrib (<tool>-<ver>-win-lnx.zip) -> Exit"]
    ModeBranch -- build --> ScopeResolve["Resolve --scope Tools & Acquire Lock -> Optional cleanCache / purgeDistrib"]

    ScopeResolve --> BuildGuards["Verify Build Tools (go, git, tar, zip), GOPATH & Zig"]
    BuildGuards --> ToolCount{"Resolved tools > 1?"}

    ToolCount -- "Yes (Parallel)" --> LaunchPar["Launch build_<tool> Subshells -> wait -n -p Loop"]
    ToolCount -- "No (Single)" --> LaunchSync["Run Single build_<tool> Synchronously"]

    LaunchSync --> PipeSteps["repoPrep -> goUpdateModules -> codeAnalysis -> codeBuild / codeInstall -> generateArchive (.zip & .tar.xz)"]
    PipeSteps --> Summary["Print Timing/Pass Summary"]
    LaunchPar --> Summary
    Summary --> End(["Exit with FAILURE_COUNT"])
```

### Data Sequence
1.  **Ingress**: `build` mode clones tool repositories into `COMPILE_BASE` (default: `<INSTALL_BASE>/compile`), copies local tool sources (`gosanitize` from `build_tasks/gosanitize`), or queries remote module metadata (`NOCLONE` for `nilness`).
2.  **Metadata generation**: Git tags and short commit hashes are combined into a `PKG_VER` identifier, with bare date/numeric versions (`YYYYMMDD`) normalized with a leading `v` (`normalizeVersionTag`, e.g., `v20261117-7ff1400`).
3.  **Transformation**: Modules are updated (`go get -u ./...`) and tidied, then cross-compiled for `linux` and `windows` (`amd64`), routing CGO through Zig when needed.
4.  **Egress**: Binaries are packaged as `.zip` (`zip -9 -q`) for Windows and `.tar.xz` (`tar -Jcf`) for Linux in `DISTRIB_BASE` (default: `<INSTALL_BASE>/distrib`, flat layout by default or per-tool subdirectories with `--no-flatten`).
5.  **Deployment (`deploy` mode)**: Auto-detects `HOST_PLATFORM` (`windows` -> `.zip`, `linux` -> `.tar.xz`), reads the newest matching archives per scoped tool from `DISTRIB_BASE` (default: `<DRIVE_PREFIX>/f/stage/install/distrib`), validates archive members, extracts binaries into `DEPLOY_DIR` (via `--install-base`, defaulting to `d:/dev/ci-tools` on Windows or `/u01/tools` on Linux), and optionally records SHA-256 digests in `.gobuild_deployed.tsv` when `--deploy-manifest` is passed (disabled by default).
6.  **Diagnostics (`diag` mode)**: Inspects archive versions in `DISTRIB_BASE` (`--report-type distrib`), installed binary versions sorted ascending in `DEPLOY_DIR` (`--report-type binaries`, aligning binaries to matching `DISTRIB_BASE` archives—or `.gobuild_deployed.tsv` if present—via SHA-256 with native version fallback), combined repository bundles in `PACKAGE_BASE` (`--report-type package`, summarizing inner platform archives and defaulting to `DEFAULT_PACKAGE_BASE` unless overridden by `--package-base` or `--install-base` when `--report-type package`), or all three (`--report-type all`, default) filtered by `--scope`.
7.  **Combined Repository Packaging (`package` mode)**: Indexes the newest Linux (`.tar.xz`) and Windows (`.zip`) archives per scoped tool from `DISTRIB_BASE`, strips any leading `v` and trailing `-<githash>` from the archive version, writes a store-mode outer bundle `<tool>-<ver>-<win-lnx|win|lnx>.zip` containing `bin/<archive>` into `PACKAGE_BASE` (via `--install-base`, defaulting to `n:/softlib/software/public/devel/go/go-citools` on Windows), overwriting any pre-existing target `.zip`, and by default (`--purge`) removes older `.zip` bundles for each packaged tool so only the most recent remains (disable with `--no-purge`).

---

## Go Utilities Details
The following table provides a high-level summary of the tools included in this pipeline:

| Tool (22) | Repo URL | Short Description | Recommended Command |
| :--- | :--- | :--- | :--- |
| **TYPE: FORMATTING & STYLE (4)** | | | |
| **gofumpt** | github.com/mvdan/gofumpt | Stricter, more opinionated Go formatter | `gofumpt -w -extra .` |
| **gocritic** | github.com/go-critic/go-critic | Finds stylistic and performance micro-bugs | `gocritic check ./...` |
| **goconst** | github.com/jgautheron/goconst | Finds repeated strings to make constants | `goconst -min-occurrences 3 ./...` |
| **go-mnd** (`--scope gomnd`) | github.com/tommy-muehle/go-mnd | Detects magic numbers (unnamed constants) | `mnd ./...` |
| **TYPE: STATIC ANALYSIS & LINTING (7)** | | | |
| **golangci-lint** | github.com/golangci/golangci-lint | Fast, parallel runner for dozens of linters | `golangci-lint run ./...` |
| **staticcheck** | github.com/dominikh/go-tools | Advanced static analysis with all checks | `staticcheck ./...` |
| **nilaway** | github.com/uber-go/nilaway | Advanced static nil-panic detector | `nilaway ./...` |
| **nilness** | golang.org/x/tools | Detects potential nil-pointer dereferences | `nilness ./...` |
| **gocyclo** | github.com/fzipp/gocyclo | Measures cyclomatic complexity of functions | `gocyclo -over 15 .` |
| **interfacebloat** | github.com/sashamelentyev/interfacebloat | Flags interfaces with too many methods | `interfacebloat -max 5 ./...` |
| **copyloopvar** | github.com/karamaru-alpha/copyloopvar | Detects loop variable pointer issues | `copyloopvar ./...` |
| **TYPE: SECURITY & VULNERABILITY (3)** | | | |
| **govulncheck** | github.com/golang/vuln | Official vulnerability scanner for Go code | `govulncheck ./...` |
| **gosec** | github.com/securego/gosec | Inspects source code for security problems | `gosec ./...` |
| **gosanitize** | local ([build_tasks/gosanitize](gosanitize/)) | Strips & inspects ELF/PE Go `buildinfo` metadata | `gosanitize -diag <binary>` |
| **TYPE: TESTING & PERFORMANCE (3)** | | | |
| **mockery** | github.com/vektra/mockery | Generates type-safe mocks for interfaces | `mockery --all` |
| **goleak** (`goleak`) | github.com/uber-go/goleak | Verifies no Goroutines are leaked in tests (library only; skipped on `deploy`) | (Library Use Only) |
| **benchstat** | github.com/golang/perf | Computes statistics about Go benchmarks | `benchstat old.txt new.txt` |
| **TYPE: DEVELOPMENT & VISUALIZATION (4)** | | | |
| **gopls** | go.googlesource.com/tools | Official Go Language Server (IDE logic) | `gopls check ./...` |
| **delve (dlv)** | github.com/go-delve/delve | The standard debugger for the Go language | `dlv debug ./main.go` |
| **go-callvis** (`--scope gocallvis`) | github.com/ondrajz/go-callvis | Interactive graph visualization of Go code | `go-callvis ./...` |
| **impl** | github.com/josharian/impl | Generates method stubs for interfaces | `impl 'r *Receiver' io.Reader` |
| **TYPE: ASSET MANAGEMENT (1)** | | | |
| **go.rice** (`--scope gorice`) | github.com/GeertJohan/go.rice | Embeds static assets into Go binaries | `rice embed-go` |

---

## Detailed Tool Breakdown

### 1. gofumpt
*   **Objectives**: Enforce a rigid coding style that is a strict superset of `gofmt`.
*   **Core Components**: `gofumpt` binary.
*   **Functionality**: Automates formatting with stricter rules, such as prohibiting empty lines at the start/end of functions and ensuring consistent block formatting. It is designed to minimize small stylistic diffs in large codebases.
*   **How to use**: Run `gofumpt -w -extra .` to format all files in the current directory recursively.

### 2. govulncheck
*   **Objectives**: Identify known security vulnerabilities in project dependencies.
*   **Core Components**: `govulncheck` binary.
*   **Functionality**: Queries the official Go Vulnerability Database to find vulnerabilities matching your project's imported packages and versions. Unlike simple 'audit' tools, it performs static analysis to see if your code actually *calls* the vulnerable functions.
*   **How to use**: Run `govulncheck ./...` in your project root to scan source code and dependencies.

### 3. golangci-lint
*   **Objectives**: Provide a unified, high-performance interface for dozens of Go linters.
*   **Core Components**: `golangci-lint` binary, optional `.golangci.yml` configuration file.
*   **Functionality**: Orchestrates multiple analysis tools (staticcheck, govet, errcheck, etc.) in parallel. It uses clever caching to remain extremely fast even for large repositories.
*   **How to use**: Run `golangci-lint run ./...` to execute all enabled linters across the codebase.

### 4. staticcheck
*   **Objectives**: Detect bugs, performance issues, and offer sophisticated code simplifications.
*   **Core Components**: `staticcheck` binary along with specialized layout tools: `structlayout`, `structlayout-optimize`, and `structlayout-pretty`.
*   **Functionality**: Applies hundreds of advanced checks focusing on correctness and maintainability. It is widely considered the best-in-class static analyzer for identifying logic flaws that other tools miss.
*   **How to use**: Run `staticcheck ./...` for a comprehensive codebase analysis. Use `structlayout` to analyze the memory layout of Go structs.

### 5. gopls
*   **Objectives**: Power modern IDE features including autocompletion, navigation, and refactoring.
*   **Core Components**: `gopls` binary (implements the Language Server Protocol).
*   **Functionality**: Acts as the backend for editors like VS Code, Vim, and GoLand, providing real-time code intelligence (hover docs, find-references, etc.) by analyzing your workspace index.
*   **How to use**: Typically managed by your editor, but can be manually invoked via `gopls check ./...` to verify local workspace health.

### 6. delve (dlv)
*   **Objectives**: Provide a world-class interactive debugging experience for Go.
*   **Core Components**: `dlv` binary.
*   **Functionality**: Allows developers to pause execution, inspect variables, evaluate expressions, and step through goroutines. It understands Go's specific runtime complexities better than generic debuggers like GDB.
*   **How to use**: Use `dlv debug ./main.go` to begin a local debugging session or `dlv test` to debug unit tests.

### 7. gocyclo
*   **Objectives**: Quantify and control the cyclomatic complexity of Go functions.
*   **Core Components**: `gocyclo` binary.
*   **Functionality**: Measures the number of independent paths through your code's control flow. Functions with high complexity are harder to test, understand, and maintain.
*   **How to use**: Run `gocyclo -over 15 .` to find all functions with a complexity score higher than 15.

### 8. goconst
*   **Objectives**: Eliminate "magic strings" and improve the maintainability of literal constants.
*   **Core Components**: `goconst` binary.
*   **Functionality**: Scans source code for string literals that appear multiple times. It recommends replacing these with a single package-level or local constant to prevent typos and ease future refactoring.
*   **How to use**: Run `goconst -min-occurrences 3 ./...` to identify strings repeated at least 3 times.

### 9. interfacebloat
*   **Objectives**: Enforce the Interface Segregation Principle by limiting interface size.
*   **Core Components**: `interfacebloat` binary.
*   **Functionality**: Flags interfaces that grow too large (contain too many methods). Small interfaces are more flexible and easier for others to implement.
*   **How to use**: Run `interfacebloat -max 5 ./...` to detect any interfaces defining more than 5 methods.

### 10. nilaway
*   **Objectives**: Statically guarantee nil-safety and prevent the dreaded "nil pointer dereference" panic.
*   **Core Components**: `nilaway` binary.
*   **Functionality**: Leverages sophisticated data flow and escape analysis to determine if a pointer can ever be nil at a specific call site across package boundaries.
*   **How to use**: Run `nilaway ./...` to perform a comprehensive nil-safety audit.

### 11. nilness
*   **Objectives**: Statically detect potential nil-pointer dereferences in Go code.
*   **Core Components**: `nilness` analyzer (part of `golang.org/x/tools`).
*   **Functionality**: Inspects code paths to find instances where a nil value is unconditionally dereferenced. It is a precise, low-noise analyzer that is part of the standard Go analysis suite.
*   **How to use**: Run `nilness ./...` to check for nil dereferences.

### 12. gosec
*   **Objectives**: Automate security-focused code audits to catch common vulnerabilities early.
*   **Core Components**: `gosec` binary.
*   **Functionality**: Scans for specific security anti-patterns such as hardcoded credentials, weak TLS configurations, SQL injection points, and unsafe permission settings.
*   **How to use**: Run `gosec ./...` to generate a security finding report.

### 13. go.rice (rice)
*   **Objectives**: Simplify application deployment by embedding static assets into the final binary.
*   **Core Components**: `rice` binary.
*   **Functionality**: Packs folders containing HTML, CSS, JavaScript, or templates into a specialized Go file that is compiled into your application, allowing for true single-binary distribution.
*   **How to use**: Run `rice embed-go` in your project's asset directory before running `go build`.

### 14. go-mnd (mnd)
*   **Objectives**: Eliminate "magic numbers" to improve code self-documentation.
*   **Core Components**: `mnd` binary.
*   **Functionality**: Detects raw numerical constants (e.g., `86400`) and encourages developers to give them descriptive names (e.g., `SecondsPerDay`) to improve readability.
*   **How to use**: Run `mnd ./...` to find unnamed numerical literals.

### 15. gocritic
*   **Objectives**: Provide highly detailed suggestions for stylistic, performance, and correctness micro-improvements.
*   **Core Components**: `gocritic` binary.
*   **Functionality**: Offers a collection of "critics" that look for subtle issues not covered by standard linters, such as inefficient loop patterns or redundant type conversions.
*   **How to use**: Run `gocritic check ./...` to receive a list of actionable advice.

### 16. impl
*   **Objectives**: Speed up development by automating interface implementation boilerplate.
*   **Core Components**: `impl` binary.
*   **Functionality**: Given a receiver name and an interface name (e.g., `io.Reader`), it generates the correct method signatures directly into your code or stdout.
*   **How to use**: Run `impl 'r *MyType' io.ReadWriteCloser` to instantly generate all three required method stubs.

### 17. go-callvis
*   **Objectives**: Visualize the internal structure and call graphs of Go programs.
*   **Core Components**: `go-callvis` binary.
*   **Functionality**: Analyzes call relationships and generates a graphical representation (using Graphviz) that helps developers understand package coupling and deep function chains.
*   **How to use**: Run `go-callvis ./...` to generate a live visualization or a static image file.

### 18. benchstat
*   **Objectives**: Perform statistically sound comparisons of Go benchmarks.
*   **Core Components**: `benchstat` binary.
*   **Functionality**: Compares the output of `go test -bench` from two different runs (e.g., master vs. feature branch) and determines if a performance delta is statistically significant or just noise.
*   **How to use**: Run `benchstat old_bench.txt new_bench.txt` to see the performance percentage change.

### 19. mockery
*   **Objectives**: Automate the generation of type-safe mocks for Go interfaces.
*   **Core Components**: `mockery` binary.
*   **Functionality**: Scans your Go source code and generates implementations of your interfaces that can be used in unit tests to simulate external dependencies.
*   **How to use**: Run `mockery --all` to generate mocks for all interfaces in the current directory.

### 20. copyloopvar
*   **Objectives**: Prevent common concurrency bugs by detecting loop variable capture issues.
*   **Core Components**: `copyloopvar` binary.
*   **Functionality**: Identifies places in your code where a reference to a loop variable is taken (e.g., in a goroutine or closure), which often leads to unexpected behavior in older Go versions or complex logic.
*   **How to use**: Run `copyloopvar ./...` to scan your project.

### 21. gosanitize
*   **Objectives**: Strip Go `buildinfo` metadata from ELF/PE binaries and inspect binary hardening/linkage cleanly without `objcopy`, `readelf`, or `ldd`.
*   **Core Components**: `gosanitize` binary (built from local [build_tasks/gosanitize](gosanitize/)).
*   **Functionality**: Uses Go standard library ELF/PE parsers (`debug/elf`, `debug/pe`) for in-place buildinfo zeroing (`-remove-buildinfo`) and binary diagnostics (`-diag`, `-json`), stamped with `main.version` (`-version`).
*   **How to use**: Run `gosanitize -diag <binary>` to inspect binary hardening/metadata or `gosanitize -remove-buildinfo <binary>` to strip buildinfo.

### 22. goleak
*   **Objectives**: Verify that no Goroutines are leaked during test execution.
*   **Core Components**: Integration reference (Library only).
*   **Functionality**: Unlike the other tools, `goleak` is not a standalone binary but a library you import into your `_test.go` files to check for leaked goroutines after tests finish.
*   **How to use**: Add `defer goleak.VerifyNone(t)` to your test functions or use it in `TestMain`.

---

## Dependencies

| Category | Component | Purpose |
| :--- | :--- | :--- |
| **Runtime** | `bash` | Script execution environment (Bash 5.1+ uses `wait -n -p`; Bash 4.x / 5.0 uses per-PID `wait` fallback). |
| **Compiler** | `go` | Primary Go toolchain (1.21+ recommended). |
| **Workspace** | `GOPATH` | Automatically falls back to `go env GOPATH` in `build` mode when `GOPATH` is unset. |
| **Cross-Compiler** | `zig` | C compiler for statically linked CGO builds. |
| **Version Control**| `git` | Repository cloning and version metadata. |
| **Utilities** | `zip`, `unzip` | Packaging (`.zip`, `zip -9 -q`), combined repository bundling (`package`, `zip -0 -r -q`), archive inspection (`diag`, `unzip -Z1`), and extracting Windows archives (`deploy`). |
| **Utilities** | `tar`, `xz` | Packaging (`.tar.xz`, `tar -Jcf`) and extracting Linux archives. |
| **Utilities** | `nproc` / `getconf` | CPU core detection for `GO_JOBS` parallelism calculation. |
| **Utilities** | `cygpath`, `wslpath`, `realpath`, `sha256sum` | Cross-platform path conversion, canonicalization, and binary version alignment (`coreutils`). |
| **Environment** | `Cygwin`, `MSYS2/Git-Bash`, `WSL`, or `Linux` | All modes (`build`, `deploy`, `diag`, `package`, and maintenance) are supported across Cygwin, MSYS2, WSL, and native Linux. |

---

## Command Line Arguments & Modes

### Modes (Mutually Exclusive)

| Mode | Description |
| :--- | :--- |
| `build` | Compiles, cross-compiles (`linux` & `windows`), and archives tools selected by `--scope` (default: `all`). Cannot be combined with `deploy`, `diag`, or `package`. |
| `deploy` | Standalone OS-aware deployment mode. Detects `HOST_PLATFORM` (`windows` `.zip` / `linux` `.tar.xz`), reads the newest matching archives from `--distrib-base`, and extracts binaries selected by `--scope` into `--install-base` (default: `d:/dev/ci-tools` on Windows, `/u01/tools` on Linux). Cannot be combined with `build`, `diag`, `package`, `--clean-cache`, or `--purge-distrib`. |
| `diag` | Standalone diagnostics and reporting mode. Uses `--report-type` (`distrib`, `binaries`, `package`, or `all`) and `--scope` to report archive versions in `--distrib-base`, installed binary versions in `--install-base`, and/or combined bundle archives in `--package-base`. Cannot be combined with `build`, `deploy`, `package`, `--clean-cache`, or `--purge-distrib`. |
| `package` | Standalone combined repository packaging mode. Reads the newest Linux (`.tar.xz`) and Windows (`.zip`) archives for each tool selected by `--scope` from `--distrib-base`, strips leading `v` and trailing git commit hashes from the version, and writes `<tool>-<ver>-win-lnx.zip` (or `-win.zip` / `-lnx.zip` if only one platform archive exists) with inner archives under `bin/` into `--install-base` (default: `n:/softlib/software/public/devel/go/go-citools` on Windows, `${DRIVE_PREFIX}/n/softlib/software/public/devel/go/go-citools` on WSL if mounted, else `$HOME/stage/package`). By default (`--purge`), older bundles for each packaged tool are deleted after creating the new one (pass `--no-purge` to retain them). Cannot be combined with `build`, `deploy`, `diag`, `--clean-cache`, or `--purge-distrib`. |

### Options

| Argument | Description | Type | Default |
| :--- | :--- | :--- | :--- |
| `--help`, `-h` | Displays usage help and available `--scope` tools, then exits `0`. | Flag | N/A |
| `--scope <all\|pkg1,pkg2>` | Filters tools for `build`, `deploy`, `diag`, `package`, or `--purge-distrib` (`--scope <val>` or `--scope=<val>`). Supports comma-separated names and quoted shell wildcards (e.g., `"go*,staticcheck"`). | Option | `all` |
| `--report-type <type>` | Selects diagnostic output in `diag` mode (`--report-type <val>` or `--report-type=<val>`): `distrib` (archive versions), `binaries` (installed binary versions), `package` (combined bundle versions), or `all` (all three). | Option | `all` |
| `--clean-cache` | Clears the Zig cache directory and Go build cache (`build` or standalone maintenance only). | Flag | N/A |
| `--purge-distrib` | Deletes distribution artifacts (both `<DISTRIB_BASE>/<tool>/` subdirs and flat `.zip` / `.tar.xz` archives) for scoped tools (`build` or standalone maintenance only). | Flag | N/A |
| `--flatten` | Places all generated archives directly inside `DISTRIB_BASE`. | Flag | `true` |
| `--no-flatten` | Groups generated archives into `<DISTRIB_BASE>/<tool>/` subdirectories. | Flag | `false` |
| `--deploy-manifest` | Opt-in for `deploy` mode: writes/updates `.gobuild_deployed.tsv` with deployed binary SHA-256 digests in `DEPLOY_DIR`. | Flag | `false` |
| `--purge` | Removes older `.zip` bundles for each tool successfully packaged in `package` mode, keeping only the newest bundle. | Flag | `true` (`package`) |
| `--no-purge` | Keeps existing older `.zip` bundles alongside newly created ones in `package` mode. | Flag | `false` |
| `--install-base <dir>` | In `build`/maintenance: overrides base staging directory (re-rooting default `COMPILE_BASE` and `DISTRIB_BASE`). In `deploy`/`diag` modes: sets installed binaries directory `DEPLOY_DIR` (or `PACKAGE_BASE` when `diag --report-type package`). In `package` mode: sets combined `.zip` bundle destination directory `PACKAGE_BASE`. | Option | Build: `<DRIVE_PREFIX>/f/stage/install` (`$HOME/stage/install` on native Linux); Deploy/Diag: `d:/dev/ci-tools` (Win) / `/u01/tools` (Linux/WSL); Package: `n:/softlib/software/public/devel/go/go-citools` (Win) / `${DRIVE_PREFIX}/n/softlib/...` (WSL) / `$HOME/stage/package` (Linux) |
| `--compile-base <dir>` | Overrides temporary clone and build workspace (unused in `deploy`, `diag`, and `package` modes). | Option | `<INSTALL_BASE>/compile` |
| `--distrib-base <dir>` | Output archive folder in `build` mode; input archive folder in `deploy`, `diag`, and `package` modes (independent of `--install-base` override). | Option | `<DEFAULT_INSTALL_BASE>/distrib` (`deploy`/`diag`/`package`) or `<INSTALL_BASE>/distrib` (`build`) |
| `--package-base <dir>` | Overrides combined bundles inspection directory `PACKAGE_BASE` in `diag` mode (usable standalone or alongside `--install-base` in `diag --report-type all`; rejected outside `diag`). | Option | `n:/softlib/software/public/devel/go/go-citools` (Win) / `${DRIVE_PREFIX}/n/softlib/...` (WSL) / `$HOME/stage/package` (Linux) |
| `--zig-bin <file>` | Overrides Zig binary path for CGO builds. | Option | `zig` in `PATH`, else `d:/dev/zig/zig` (Win), `/mnt/d/dev/zig/zig` (WSL if present), or `zig` (Linux) |

> [!NOTE]
> Legacy targets (`build_all`, `build_<name>`), `--deploy`, and `--report-distrib` have been removed. Passing them fails with a CLI hint pointing to `build --scope ...` or `diag --report-type distrib`.

---

## Usage Examples

### 1. Build the entire suite in parallel
```bash
./gobuild_code-analyzers.sh build
# or explicitly:
./gobuild_code-analyzers.sh build --scope all
```

### 2. Build a single tool synchronously (e.g., Staticcheck)
```bash
./gobuild_code-analyzers.sh build --scope staticcheck
```

### 3. Fresh build with cache cleanup
```bash
./gobuild_code-analyzers.sh --clean-cache build --scope all
```

### 4. Purge distribution and rebuild selected tools in parallel
```bash
./gobuild_code-analyzers.sh --purge-distrib build --scope "gosec,golangci-lint,staticcheck"
```

### 5. Diagnostics Reporting (`diag` mode)
Inspect archive versions, installed binary versions, combined repository bundles, or all three (defaults to `--report-type all` and `--scope all`):
```bash
# Report archive versions (--distrib-base), installed binary versions (--install-base), and packaged bundles (--package-base)
./gobuild_code-analyzers.sh diag --report-type all

# Report only compiled archive versions for wildcard scope
./gobuild_code-analyzers.sh diag --report-type distrib --scope="go*,nil*"

# Report only installed binary versions in a custom directory
./gobuild_code-analyzers.sh diag --report-type binaries --install-base=d:/dev/ci-tools --scope="gosec,nilness"

# Report combined repository bundles (defaults to n:/softlib/software/public/devel/go/go-citools, overridable via --package-base or --install-base)
./gobuild_code-analyzers.sh diag --report-type package --package-base=n:/softlib/software/public/devel/go/go-citools --scope="gosec,benchstat"
```

### 6. Targeted Cache/Distrib Cleanup using `--scope` (Wildcard Support)
The `--scope` flag targets a subset of tools for `--purge-distrib` without triggering a build. Standard shell wildcards (`*`) are supported.

> [!NOTE]
> When using wildcards, quote the scope string (e.g., `--scope="go*"`) so your shell does not expand patterns against local files.

*   **Purge specific tool distribution**:
    ```bash
    ./gobuild_code-analyzers.sh --purge-distrib --scope=staticcheck
    ```
*   **Purge multiple scoped tools and clean build caches**:
    ```bash
    ./gobuild_code-analyzers.sh --clean-cache --purge-distrib --scope="gopls,mockery"
    ```

### 7. Custom Portable Directories and Output Layout
Stage compiled archives flatly (default) into a custom release folder while using a fast scratch drive for cloning and compiling:
```bash
./gobuild_code-analyzers.sh --compile-base=d:/scratch/compile --distrib-base=f:/stage/upload/pending build --scope all
```
Or re-root the entire staging hierarchy using `--install-base` and opt into per-tool subdirectories with `--no-flatten`:
```bash
./gobuild_code-analyzers.sh --no-flatten --install-base=/d/dev/go-analyzers-stage build --scope staticcheck
```

### 8. Standalone OS-Aware Deployment (`deploy` mode)
Extract the newest archives matching the detected OS (`windows-amd64` `.zip` on Cygwin/MSYS2, `linux-amd64` `.tar.xz` on Linux):
```bash
# Windows (Cygwin / MSYS2) -> defaults to d:/dev/ci-tools using default distrib
./gobuild_code-analyzers.sh deploy

# Windows -> deploy a scoped subset to default d:/dev/ci-tools
./gobuild_code-analyzers.sh deploy --scope="go*,staticcheck"

# Linux -> override input archives and deploy destination
./gobuild_code-analyzers.sh deploy --distrib-base=/stage/distrib --install-base=/u01/tools --scope="gosec,golangci-lint"
```
*(Note: `goleak` is a test-only Go library package; when building `--scope goleak` it prints integration notes, and during `deploy` or `package` it is skipped.)*

### 9. Combined Repository Packaging (Standalone `package` Mode)
```bash
# Bundle all built Linux & Windows archives from default distrib into default repository folder
# and purge older per-tool bundles by default (keeping only the latest per tool)
./gobuild_code-analyzers.sh package

# Custom distrib source and bundle destination for selected tools, keeping older bundles
./gobuild_code-analyzers.sh package --no-purge --distrib-base=/f/stage/install/distrib --install-base=/tmp/go-citools --scope="benchstat,gosec,gofumpt"
```

---

## Viewing Results
After `build` completion, the script prints a summary:
`All builds finished in Xm Ys. Success: <N>, Failures: <M>, Status: PASS/FAIL`

Generated archives are stored in `DISTRIB_BASE` (default: `<INSTALL_BASE>/distrib`):
*   **Default (Flattened Layout)**:
    *   Windows: `<DISTRIB_BASE>/<package>-<version>_windows-amd64.zip`
    *   Linux: `<DISTRIB_BASE>/<package>-<version>_linux-amd64.tar.xz`
*   **Tree Layout (`--no-flatten`)**:
    *   Windows: `<DISTRIB_BASE>/<package_name>/<package>-<version>_windows-amd64.zip`
    *   Linux: `<DISTRIB_BASE>/<package_name>/<package>-<version>_linux-amd64.tar.xz`

In `package` mode, the script prints `Package summary (<DISTRIB_BASE> -> <PACKAGE_BASE>): <N> bundle(s) created, <P> older bundle(s) purged, <M> error(s).` and stores combined bundles in `PACKAGE_BASE`:
*   **Combined Bundle**: `<PACKAGE_BASE>/<package>-<shortver>-<win-lnx|win|lnx>.zip` containing `bin/<package>-<version>_linux-amd64.tar.xz` and/or `bin/<package>-<version>_windows-amd64.zip`

In `build` mode, the exit code equals the number of failed builds (`0` for total success). Explicit `--help` / `-h` exits `0`; invalid CLI arguments, invalid `--report-type`, `--deploy-manifest` outside `deploy`, `--purge`/`--no-purge` outside `package`, `--package-base` outside `diag` (or combined with `--install-base` under `diag --report-type package`), unmatched `--scope` filters in `build`/`deploy`/`diag`/`package`, mutually exclusive mode conflicts, and failed `deploy` or `package` runs exit `1`.

---

## Logging and Diagnostics
When `--scope` resolves to multiple tools in `build` mode (parallel execution), individual tool logs are redirected to keep console output clean (single-tool builds run synchronously to stdout):

*   **Log Location**: `${TMPDIR:-/tmp}/logs/golang/build_<tool_name>.log`
*   **Real-time Monitoring**: Tail a tool log during a parallel build:
    ```bash
    tail -f /tmp/logs/golang/build_gopls.log
    ```
*   **Failure Analysis**: If a parallel task fails with non-zero status, inspect its log file for compiler errors, network issues during `git clone`, or module update failures.
