# Crypto Mount Orchestrator

A portable, configuration-driven VeraCrypt volume lifecycle launcher for Windows 10, Windows 11, and Windows Server 2016+ (Desktop Experience).

**Related files:**
* Entrypoint wrapper: [crypto_mount.cmd](./crypto_mount.cmd)
* PowerShell engine: [crypto_mount.ps1](./crypto_mount.ps1)
* Configuration template: [conf/crypto_mount_COMPUTER.json](./conf/crypto_mount_COMPUTER.json)

---

## 1. Application Overview and Objectives

On Windows, NT raw device paths such as `\Device\HarddiskX\Partition0` are assigned dynamically during Plug-and-Play (PnP) enumeration. Windows updates, USB 3.x enclosure resets, and multi-slot card readers routinely shift `HarddiskX` numbers across boots or reconnects, breaking hardcoded mount scripts.

**Core objectives:**
* **Enumeration resilience:** Target physical disks and partitions using VeraCrypt's persistent 64-character `ID:<Volume ID>` instead of volatile `HarddiskX` indices.
* **Separation of code and machine state:** Keep [crypto_mount.cmd](./crypto_mount.cmd) and [crypto_mount.ps1](./crypto_mount.ps1) 100% host-agnostic; isolate drive letters, Volume IDs, keyfiles, and Pageant keys in per-host JSON files under `conf\crypto_mount_<COMPUTERNAME>.json`.
* **Zero-touch onboarding:** Provide `--detect` to inspect currently mounted VeraCrypt volumes and hardware metadata and emit a ready-to-use host configuration automatically.
* **Predictable safety & diagnostics:** Validate configuration, drive letters, and binary paths upfront (`Build-ValidatedPlan`, `--validate`, `--status`), execute idempotently, and clean up temporary clipboard state in a `finally` block.
* **Self-contained time synchronization:** Embed elevated `w32time` clock resynchronization directly (`--timesync`) without relying on external batch scripts.

---

## 2. Architecture and Design Choices

### Architecture Diagram

```mermaid
flowchart TD
    User["User / Task Scheduler / .lnk Shortcut"] --> Cmd["crypto_mount.cmd (Batch Wrapper)"]
    Cmd -->|"PATH: pwsh.exe -> powershell.exe -> SystemRoot"| Ps["crypto_mount.ps1 (v3.6.0xg Engine)"]

    Ps -->|"Read / Write"| Cfg["conf/crypto_mount_<HOST>.json"]
    Ps -->|"--validate / --status / mount check"| Vs["VeraStatus.exe (IOCTL Query)"]
    Ps -->|"--mount / --umount"| Vc["VeraCrypt.exe (GUI Prompt / Driver)"]
    Ps -->|"--detect"| Wmi["Storage Cmdlets (Get-Disk, Get-Partition) & DriveInfo"]
    Ps -->|"Password staging (if needed)"| Clip["System32 clip.exe (Clipboard)"]
    Ps -->|"Post-mount SSH keys"| Pag["PuTTY pageant.exe"]
    Ps -->|"--timesync (UAC if needed)"| W32["w32time Service & w32tm.exe"]

    Vs --> Drv["veracrypt.sys Kernel Driver"]
    Vc --> Drv
```

### Key Design Choices

| Decision | Rationale |
|---|---|
| **Two-file `.cmd` + `.ps1` split** | Allows double-clicking `.lnk` shortcuts and running from `cmd.exe` without ExecutionPolicy prompts, while avoiding `cmd.exe` parser traps (`(...)` blocks, GNU `find.exe` `PATH` collisions). |
| **Built-in `%%~$PATH:P` lookup in wrapper** | Discovers `pwsh.exe`, then `powershell.exe`, then `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe` natively inside `cmd.exe` with zero external process spawns. |
| **Declarative JSON per host** | Uses `ConvertFrom-Json` (no dot-sourced `.ps1` config execution on removable media). Supports `*RelPath` (portable USB root) and `*Path` (installed paths), plus `"disabled": true` and `_notes`. |
| **Strict explicit binary paths at runtime** | `--mount`, `--umount`, `--validate`, and `--status` never guess binary locations on `PATH`; they strictly resolve paths from JSON and abort if missing. Discovery is isolated to `--detect`. |
| **VeraCrypt `ID:` over `\\?\Volume{...}\`** | Whole-disk (`Partition0`) volumes without MBR/GPT tables do not receive Windows Volume GUIDs; VeraCrypt's `ID:` works uniformly for `Partition0`, logical partitions, and nested containers. |
| **Keyfile + `/tryemptypass` support** | Supports unlocking downstream volumes with VeraCrypt binary keyfiles (`veraKeyfile*`, `volumeKeyfile*`) stored inside an encrypted `keyVolume`, eliminating clipboard exposure and extra prompts. |

### Assumptions, Edge Cases, Performance & Efficiency

* **Assumptions:**
  * Target OS is Windows 10, Windows 11, or Windows Server 2016+ with Desktop Experience (`clip.exe` and VeraCrypt GUI prompts require an interactive desktop session).
  * In `--detect`, a mounted container containing `replicate\secure\crypto_keypass.txt` or `secure\crypto_keypass.txt` (or the custom path passed via `--key-rel-path <rel>`) is automatically classified as `keyVolume` (recording the matched path in `keyFileRelPath`).
* **Handled Edge Cases:**
  * **PowerShell `-?` hijacking:** Uses `#` header comments and manual `$args` parsing instead of `param()` / `<# .SYNOPSIS #>`, ensuring all flags behave uniformly across PowerShell 5.1 and 7.x.
  * **Case-insensitive `PSObject.Properties`:** Uses `veraKeyfile*` / `volumeKeyfile*` distinct from legacy `keyFileRelPath` so PowerShell property lookup never confuses a clipboard password file with a binary keyfile.
  * **Nested containers & safe unmount:** `Sort-VolumesTopologically` handles arbitrary container nesting depth during `--detect`; `--umount` terminates `pageant.exe` in the current session first, reverses the enabled volume list (`keyVolume` last), and uses `/silent` without `/force` so locked volumes skip GUI prompts and remain safely mounted.
  * **Stderr under `$ErrorActionPreference = 'Stop'`:** `Invoke-VeraStatus` temporarily scopes `ErrorActionPreference = 'Continue'` around `2>&1` so native stderr lines do not raise terminating `RemoteException` errors in PowerShell 5.1.
  * **STA vs. MTA clipboard clearing:** `Clear-SystemClipboard` calls `cmd.exe /c "echo . | ...\clip.exe"`, overwriting any staged passphrase safely in both STA and MTA threads without `clip.exe < nul` usage output or WinForms `ThreadStateException`.
  * **Rooted `*RelPath` / empty keyfiles / directory `--config`:** Rejected upfront before any volume is mounted or `.bak` backup is touched.
* **Performance & Efficiency:**
  * `Test-VolumeMounted` checks `VeraStatus.exe` before invoking `VeraCrypt.exe`, making re-runs near-instant when drives are already mounted (post-mount sleeps run only after an actual mount).
  * `ID:` scanning adds a small fraction of a second per disk compared to `\Device\HarddiskX`, which is negligible for typical 2–8 drive setups.
  * Passing `/hash` (e.g. `sha512`) avoids VeraCrypt having to trial multiple PRFs during header decryption.

---

## 3. Data Flow and Control Logic

### Operational Flow

1. **Wrapper ([crypto_mount.cmd](./crypto_mount.cmd)):** Verifies sibling `crypto_mount.ps1`, resolves `PS_EXE`, invokes PowerShell with `-NoProfile -ExecutionPolicy Bypass -File`, and forwards `%ERRORLEVEL%`.
2. **CLI & Mode Dispatch (`SECTION 1` of [crypto_mount.ps1](./crypto_mount.ps1)):** Parses long flags (`--mount` default, `--umount`, `--detect`, `--validate`, `--status`, `--help`), enforces mode exclusivity, and restricts `--timesync` to `--mount` and `--force` to `--detect`.
3. **Config Generation (`--detect`, `SECTION 3`):** Queries `VeraStatus.exe /list` and `VeraStatus.exe <DRV>:`, enriches with `Get-Disk` / `Get-Partition` / `[System.IO.DriveInfo]`, locates binaries (`VeraCrypt.exe`, `VeraStatus.exe`, `pageant.exe`), topologically orders nested containers, backs up any existing JSON to `.bak` (with `--force`), and writes UTF-8 JSON.
4. **Validation & Plan Construction (`Build-ValidatedPlan`, `SECTION 4`):** Reads JSON, checks host mismatch warning, normalizes `A–Z` drive letters, detects duplicate letters, validates binary files, resolves keyfiles and `tryEmptyPassword` inheritance, and checks numeric bounds (`pim >= 0`, delays `>= 0`).
5. **Execution (`SECTION 5`):**
   * `--validate`: Reports plan details and checks mounted keyfiles/containers; exits without modifying mounts or clipboard.
   * `--status`: Queries `VeraStatus.exe` for each configured drive and prints a status table.
   * `--umount`: Terminates running `pageant.exe` in the current Windows session first, then dismounts `volumes` in reverse order and `keyVolume` last via `/silent` (without `/force`), logging `[WARN]` with a possible cause when a volume is in use rather than prompting or forcing.
   * `--mount`: Preloads `VeraCrypt.exe` if not running → mounts `keyVolume` → checks `keyFile` and loads clipboard only if an unmounted mountable volume still needs a password prompt → mounts `volumes[]` in order → loads existing `.ppk` files into `pageant.exe` → runs `Invoke-TimeSync` if `--timesync` was requested → clears clipboard in `finally`.

### Sequence Diagram (`--mount` Flow)

```mermaid
sequenceDiagram
    actor User
    participant CMD as "crypto_mount.cmd"
    participant PS as "crypto_mount.ps1"
    participant VS as "VeraStatus.exe"
    participant VC as "VeraCrypt.exe"
    participant Clip as "clip.exe"
    participant Pag as "pageant.exe"
    participant W32 as "w32time (Elevated)"

    User->>CMD: "Run --mount [--timesync]"
    CMD->>PS: "Resolve pwsh/powershell & forward args"
    PS->>PS: "Load JSON & Build-ValidatedPlan"
    PS->>VC: "Preload /quit background (if not running)"
    PS->>VS: "Check keyVolume [K:] status"
    alt "KeyVolume unmounted"
        PS->>VC: "Mount keyVolume [K:]"
        VC-->>User: "Password prompt"
        User-->>VC: "Unlock [K:]"
    end
    opt "Clipboard password needed for unmounted volumes"
        PS->>Clip: "Redirect keyFile into clipboard"
    end
    loop "For each enabled volume in volumes[]"
        PS->>VS: "Check [DRV:] status"
        alt "Unmounted & container/ID ready"
            PS->>VC: "Mount /volume ID:... [/keyfile /tryemptypass]"
            opt "Password required"
                VC-->>User: "Prompt (paste or enter)"
            end
        end
    end
    opt "pageant.keys configured"
        PS->>Pag: "Launch with existing .ppk paths"
    end
    opt "--timesync requested"
        PS->>W32: "Start w32time & w32tm /resync /force"
    end
    PS->>Clip: "finally: echo . | clip.exe (overwrite clipboard)"
    PS-->>CMD: "Exit code"
```

---

## 4. Performance and Scalability

* **Concurrency Model:** Strictly **single-threaded, sequential orchestration**. Each external step (`VeraCrypt.exe`, `VeraStatus.exe`, `clip.exe`, `Invoke-TimeSync`) executes synchronously via `Start-Process -Wait -PassThru` or `&` so mount dependencies (`usb_host` → `keyVolume` → `Data Volume` → `Nested Container` → `Pageant`) and interactive VeraCrypt GUI prompts never race each other.
* **IPC / Channel Structures:**
  * **Process exit codes & stdout/stderr:** `VeraStatus.exe` communicates with `veracrypt.sys` over Windows driver IOCTLs and returns status via stdout + process exit code (`0` = mounted, `3` = unmounted).
  * **Standard input redirection:** `clip.exe` receives the keyfile directly via OS pipe (`-RedirectStandardInput`) rather than shell redirection or temporary files.
  * **Encoded UAC IPC:** `Invoke-TimeSync` passes its minimal resync command via Base64 `-EncodedCommand` to an elevated PowerShell child process, eliminating temporary script files and `cmd.exe` escaping.
* **Scalability Characteristics:** Linear `O(N)` in the number of configured volumes (`N`). When all volumes are already mounted, re-running completes rapidly because `Mount-VeraVolume` skips `Start-Sleep` and `VeraCrypt.exe` on already-mounted drives.

---

## 5. Dependencies

### Package Dependency Chart

```mermaid
flowchart LR
    Wrapper["crypto_mount.cmd"] -->|"invokes"| Engine["crypto_mount.ps1"]
    Engine -->|"reads"| Config["conf/crypto_mount_<HOST>.json"]
    Engine -->|"built-in PS / .NET"| Runtime["PowerShell 5.1+ or 7.x, Storage Module, System.IO.DriveInfo, WindowsPrincipal"]
    Engine -->|"Windows System32"| SysBins["cmd.exe, clip.exe, w32tm.exe, w32time service"]
    Engine -->|"required VeraCrypt tools"| VC["VeraCrypt.exe & VeraStatus.exe"]
    Engine -->|"optional SSH agent"| PuTTY["PuTTY pageant.exe"]
    VC -->|"driver IOCTLs"| VDrv["veracrypt.sys"]
```

### Dependency Inventory

| Component | Type | Required | Purpose |
|---|---|---|---|
| **Windows 10 / 11 / Server 2016+** | OS | Yes | Desktop Experience (`clip.exe`, GUI password prompts, UAC). |
| **PowerShell 5.1+ or 7.x** | Runtime | Yes | Built-in `powershell.exe` 5.1 or `pwsh.exe` 7+. |
| **Storage PowerShell module** | Built-in module | `--detect` only | `Get-Disk` and `Get-Partition` hardware metadata (gracefully degrades via `try/catch`). |
| **`cmd.exe`, `clip.exe`, `w32tm.exe`** | OS System32 | Yes | Wrapper, STA/MTA clipboard load/clear, and NTP clock resync (`--timesync`). |
| **`VeraCrypt.exe` & `veracrypt.sys`** | External tool | Yes | Volume encryption/mount/unmount engine (tested on v1.26.31). |
| **`VeraStatus.exe`** | External tool | Yes | Official IDRIX CLI status & Volume ID inspector (tested on v1.5). |
| **`pageant.exe`** | External tool | Optional | PuTTY SSH agent for loading `.ppk` private keys post-mount. |

---

## 6. Security Architecture

### Security Architecture Diagram

```mermaid
flowchart TD
    subgraph "Unprivileged User Session"
        Wrap["crypto_mount.cmd & crypto_mount.ps1"]
        Cfg["JSON Config (Non-secret IDs & paths)"]
        Clip["Clipboard Boundary (Temporary, cleared in finally)"]
        Pag["Pageant Process (User SSH Keys)"]
    end

    subgraph "Encrypted Storage Boundary (VeraCrypt)"
        KV["keyVolume [K:] (Unlocked by User Password)"]
        Secrets["Secret Material: keyFile or veraKeyfile (.key)"]
        Vols["Target Volumes [V:, W:, X:] (AES / HMAC-SHA-512 / PIM)"]
    end

    subgraph "Elevated Boundary (UAC / Admin)"
        VCDrv["veracrypt.sys Kernel Driver"]
        W32["w32time Service & w32tm /resync /force"]
    end

    Wrap -->|"Reads non-secret config"| Cfg
    Wrap -->|"Interactive password"| KV
    KV -->|"Decrypts in RAM"| Secrets
    Secrets -->|"Legacy: clip.exe"| Clip
    Secrets -->|"Recommended: /keyfile + /tryemptypass"| Vols
    Clip -.->|"Manual paste (cleared in finally)"| Vols
    Vols -->|"Loads .ppk"| Pag
    Wrap -->|"VeraCrypt CLI -> IOCTL"| VCDrv
    Wrap -->|"UAC -Verb RunAs (only if --timesync)"| W32
```

### Authentication Layers, Supported Methods & Access Control (RBAC)

* **Authentication Layer 1 — `keyVolume` Unlock:** Interactive user passphrase (plus optional PIM / PRF) or external VeraCrypt keyfile (`veraKeyfile*`). Nothing unencrypted is stored in JSON or on the USB host drive.
* **Authentication Layer 2 — Target Volume Unlock:**
  * *Legacy mode:* Plaintext password file inside `keyVolume` copied temporarily to the Windows Clipboard (`clip.exe`) and overwritten on exit (`echo . | clip.exe`).
  * *Recommended mode:* VeraCrypt binary keyfile(s) stored inside `keyVolume` passed via `/keyfile` + `/tryemptypass` (zero clipboard exposure, zero passwords in process command lines).
* **Authentication Layer 3 — SSH Key Agent (Optional):** PuTTY Pageant prompts independently if a `.ppk` key is passphrase-protected.
* **Access Control / RBAC Boundaries:**
  * **Standard User (Least Privilege):** Runs `--mount`, `--umount`, `--validate`, `--status`, `--detect`, and `pageant.exe` without Administrator rights (assuming `veracrypt.sys` service is installed).
  * **Administrator (Scoped Elevation):** Required *only* when `--timesync` is specified. If the caller is not elevated, only `Invoke-TimeSync` triggers a UAC prompt (`-Verb RunAs`), isolating privilege escalation from VeraCrypt and clipboard handling.

> [!NOTE]
> **Volume Unlock Modes:**
> * **Interactive mode (clipboard for passphrase):** You unlock `keyVolume` interactively once, and `keyVolume.keyFileRelPath` (e.g., `secure\example_keypass.txt`) is staged in the Windows Clipboard via `clip.exe` so you can paste the passphrase (`Ctrl+V`) into each volume prompt; the `finally` block overwrites the clipboard slot (`echo . | clip.exe`) on exit.
> * **Pre-generated key mode (headless):** Volumes configured with VeraCrypt binary keyfile(s) (`veraKeyfilePath` / `veraKeyfileRelPath` / `veraKeyfiles` or `keyVolume.volumeKeyfileRelPath`) and `tryEmptyPassword: true` mount via `/keyfile ... /tryemptypass` with **zero password prompts** and **zero clipboard usage**. Unlocking `keyVolume` once handles all downstream volumes silently—or, if `keyVolume` itself also uses a pre-generated keyfile (e.g., on a BitLocker-encrypted OS drive), the entire mount sequence runs completely headless.

---

## 7. Security Assessment

| Control Area | Assessment & Posture |
|---|---|
| **Encryption at Rest & in Transit** | All protected data resides inside VeraCrypt volumes (`AES` / `HMAC-SHA-512` / custom PIM) decrypted on the fly in kernel memory by `veracrypt.sys`. No network transport is used by the launcher; `--timesync` delegates strictly to Windows `w32time` NTP. |
| **Secret Management** | JSON configs store **only** public metadata (`ID:<Volume ID>`, drive letters, device models/serials, file paths)—never passwords or key material. Keyfiles/password files reside inside an encrypted `keyVolume`. |
| **Authentication Configuration** | Never passes VeraCrypt `/password` on the command line (avoiding `Win32_Process` / Task Manager / Sysmon leakage). Supports transitioning from clipboard passwords to `/keyfile` + `/tryemptypass`. |
| **Clipboard Caveat** | If Windows Clipboard History (`Win+V`) or Cloud Clipboard is enabled, `clip.exe` entries persist in history even after `echo . | clip.exe` overwrites the active slot. Migrating target volumes to `veraKeyfile*` + `tryEmptyPassword` eliminates clipboard usage entirely. |
| **Injection & Path Hardening** | Uses `-LiteralPath -PathType Leaf` (preventing wildcard/directory spoofing), checks `0`-byte keyfiles, validates `A–Z` drive letters, rejects rooted `*RelPath` values, and uses `-EncodedCommand` (with zero string interpolation) for elevated `Invoke-TimeSync`. |
| **Libraries & Dependencies** | Zero third-party PowerShell gallery modules or NuGet packages; relies exclusively on built-in Windows/.NET APIs and official IDRIX binaries (`VeraCrypt.exe` v1.26.31, `VeraStatus.exe` v1.5). |
| **Unprivileged Context** | Designed to execute in a standard non-elevated user context (`--mount`, `--umount`, `--validate`, `--status`, `--detect`), requesting UAC elevation solely for `--timesync`. |

---

## 8. Code Quality Assessment and Best Practices

* **Strict Runtime Semantics:** `Set-StrictMode -Version Latest` and `$ErrorActionPreference = 'Stop'` enforced globally, paired with `Get-JsonProp` to avoid `PropertyNotFoundException` on optional JSON fields.
* **Clean Modularity:** [crypto_mount.ps1](./crypto_mount.ps1) is organized into 5 cohesive sections with single-purpose helpers (`Invoke-VeraStatus`, `Resolve-ConfigPath`, `Resolve-KeyfileList`, `Build-ValidatedPlan`, `Sort-VolumesTopologically`, `Invoke-TimeSync`), avoiding duplicated boilerplate.
* **Fail-Fast Validation:** All schema, path, drive-letter, duplicate-drive, and numeric bounds checks run upfront in `Build-ValidatedPlan` before mounting any volume or modifying the clipboard.
* **Idempotency & Safe Defaults:** Already-mounted drives are skipped without failing or sleeping; `--umount` stops Pageant first (if running) and silently dismounts in reverse dependency order without forcing locked drives; `--detect` refuses to overwrite existing configs without `--force` and creates a `.bak` backup only after detection succeeds.
* **Cross-Engine Compatibility:** Tested cleanly under both Windows PowerShell 5.1 and PowerShell 7.7 (`pwsh.exe`).

---

## 9. Command Line Arguments

Invoke via [crypto_mount.cmd](./crypto_mount.cmd) (`crypto_mount.cmd [flags]`) or directly via PowerShell (`crypto_mount.ps1 [flags]`). Single-dash long names (e.g., `-mount`, `-detect`) are also accepted; single-letter short flags are intentionally disallowed.

| Argument | Description | Type | Default |
|---|---|---|---|
| `--mount` | Mount configured `keyVolume` and enabled `volumes[]` in order. | Switch (`bool`) | Default mode when no mode flag is passed |
| `--umount` | Stop running Pageant (current session), then silently dismount enabled `volumes[]` in reverse order and `keyVolume` last (never forces locked drives). | Switch (`bool`) | `$false` |
| `--detect` | Inspect mounted VeraCrypt volumes and hardware to generate host JSON config. | Switch (`bool`) | `$false` |
| `--validate` | Strictly validate JSON schema, paths, and mounted keyfiles without mounting. | Switch (`bool`) | `$false` |
| `--status` | Print `VeraCrypt` process status and live mount table for configured drives. | Switch (`bool`) | `$false` |
| `--force` | With `--detect`, overwrite an existing JSON config (creates `<file>.bak` first). | Switch (`bool`) | `$false` |
| `--key-rel-path <rel>` | With `--detect`, relative passphrase/keyfile path inside the key volume identifying `keyVolume`. | String (`relPath`) | `replicate\secure\crypto_keypass.txt`, `secure\crypto_keypass.txt` |
| `--timesync` | With `--mount`, start `w32time` and force `w32tm /resync /force` (elevates via UAC if needed). | Switch (`bool`) | `$false` |
| `--config <path>` | Override config file path (used by all modes, including `--detect` output path). | String (`path`) | `conf\crypto_mount_<COMPUTERNAME>.json` |
| `--help` | Display usage instructions and exit `0`. | Switch (`bool`) | `$false` |

---

## 10. Usage and Deployment Examples

Reference template: [conf/crypto_mount_COMPUTER.json](./conf/crypto_mount_COMPUTER.json)

### Initial Onboarding Workflow (New Machine)

1. **Copy the portable toolset:** Ensure the host folder contains [crypto_mount.cmd](./crypto_mount.cmd), [crypto_mount.ps1](./crypto_mount.ps1), and `veracrypt\VeraCrypt.exe` + `veracrypt\VeraStatus.exe` (or ensure VeraCrypt and `VeraStatus.exe` are installed in `Program Files` / on `PATH`).
2. **Mount all VeraCrypt volumes first:** Unlock and mount **every** VeraCrypt volume you want managed on this host manually in the VeraCrypt GUI—both `.hc` file containers (including nested containers and any key volume) and raw disks/partitions (`Partition0` / logical partitions). `--detect` inspects currently mounted drives only; unmounted targets will not be included in the generated config.
3. **Verify your key volume `secure` directory (if using one):** Make sure the mounted key volume `.hc` container already holds its passphrase file at one of the default relative paths so `--detect` separates it into `"keyVolume"` (mounted first at `[1]`, dismounted last) rather than `"volumes[]"`:
   * `<KeyDrive>:\replicate\secure\crypto_keypass.txt`, or
   * `<KeyDrive>:\secure\crypto_keypass.txt`
   *(If stored under another relative path inside the key volume, pass `--key-rel-path <rel>` to `--detect`. If you use pre-generated binary keyfiles `*.key` instead of clipboard passphrases, ensure the key volume is mounted too and add `veraKeyfileRelPath` / `volumeKeyfileRelPath` + `tryEmptyPassword: true` after generation.)*
4. **Run `--detect` to generate `conf\crypto_mount_<COMPUTERNAME>.json`:**
   ```cmd
   crypto_mount.cmd --detect
   ```
   *(Use `--detect --force` if regenerating over an existing config; a `.bak` backup is created automatically. Pass `--key-rel-path <rel>` if your keyfile uses a non-default relative path.)*
   **Sample output:**
   ```text
   [OK] Generated configuration for WORKSTATION01 at "H:\misc\conf\crypto_mount_WORKSTATION01.json" (3 volume(s)).
   ```
5. **Review and run `--validate`:** Inspect the generated `conf\crypto_mount_WORKSTATION01.json` (trim any extra `.ppk` files, or adjust `postMountDelaySec`, `disabled`, or `veraKeyfile*`), then verify every path, ID, and keyfile resolves cleanly:
   ```cmd
   crypto_mount.cmd --validate
   ```
   **Sample output:**
   ```text
   [OK] Configuration valid: "H:\misc\conf\crypto_mount_WORKSTATION01.json"
        VeraCrypt  : H:\veracrypt\VeraCrypt.exe
        VeraStatus : H:\veracrypt\VeraStatus.exe
        KeyVolume  : K: (Key Vault, mounted) -> H:\volume\example_keyvault_001.hc
        KeyFile    : K:\secure\example_keypass.txt (64 bytes)
        Volumes    : 3 enabled
          - V: (Partition Volume Example) -> ID:0000000000000000000000000000000000000000000000000000000000000001 [device/ID]
          - W: (Whole Disk Keyfile Example) -> ID:0000000000000000000000000000000000000000000000000000000000000002 [device/ID; keyfile: K:\secure\example_part1.key, K:\secure\example_part2.key; tryemptypass]
          - X: (Nested Container Example) -> V:\volumes\example_nested.hc [container present]
        Pageant    : C:\Program Files\PuTTY\pageant.exe (1 key(s))
        TimeSync   : Built-in (w32time service + w32tm /resync /force)
   ```
6. **Run `--mount` (live test):** Dismount volumes first if testing cold unlock, then run:
   ```cmd
   crypto_mount.cmd --mount
   ```

### Checking Volume Status (`--status`)

```cmd
crypto_mount.cmd --status
```

**Sample output:**
```text
Config           : H:\misc\conf\crypto_mount_COMPUTER.json
VeraCrypt process: Running

Role   Drive Name                       Status  Details
----   ----- ----                       ------  -------
Key    K:    Key Vault                  MOUNTED keyvault [AES, PIM 45] (\??\H:\volume\example_keyvault_001.hc)
Volume V:    Partition Volume Example   MOUNTED vol_data [AES, PIM 45] (\Device\Harddisk1\Partition5)
Volume W:    Whole Disk Keyfile Example MOUNTED vol_ext [AES, PIM 45] (\Device\Harddisk8\Partition0)
Volume X:    Nested Container Example   MOUNTED vol_nested [AES, PIM 45] (\??\V:\volumes\example_nested.hc)

Summary: 4 / 4 configured volume(s) mounted.
```

### Daily Mount, Time Sync, and Unmount

```cmd
:: Mount all configured volumes (default mode)
crypto_mount.cmd --mount

:: Mount all volumes and resynchronize Windows system clock
crypto_mount.cmd --mount --timesync

:: Stop Pageant (if running) and silently dismount volumes in reverse dependency order (X: -> W: -> V: -> K:)
crypto_mount.cmd --umount

:: Validate a custom or template config file without mounting
crypto_mount.cmd --validate --config conf\crypto_mount_COMPUTER.json
```
