# Check Crypto Symbols

## Application Overview and Objectives

`check_crypto_symbols.py` is a diagnostic utility designed to verify exported TLS/crypto symbols within a custom `libcrypto` shared library and confirm that Python's `hashlib.blake2b()` API works in the active runtime.

The tool addresses environments built against custom **AWS-LC**, **OpenSSL 3.x**, or **OpenSSL 4.x** libraries (for example under `/opt/lib/aws-lc` or `/opt/lib/openssl`) and confirms:
1.  Which core and backend-distinguishing C symbols are exported by `libcrypto` (`EVP_blake2b`, `EVP_blake2b512`, `EVP_PBE_scrypt`, `EVP_sha512`, `OSSL_PROVIDER_load`, `SSL_verify_client_post_handshake`).
2.  The detected backend family (`aws-lc`, `openssl-3+`, `openssl-4+`, or `unknown`).
3.  Whether Python's `hashlib.blake2b()` call succeeds in the current interpreter.

## Architecture and Design Choices

*   **Low-Level Introspection via `ctypes`**: Loads the target `.so` directly with `ctypes.CDLL` to inspect exported symbols independently of Python's own linkage.
*   **Safe Version Retrieval**: Queries `OpenSSL_version(0)` (falling back to `SSLeay_version(0)`) with explicit `NULL`-pointer handling (`"Unknown (NULL)"`).
*   **Dual-Layer Verification**:
    *   *Layer 1 (Symbol Level)*: Probes the 6 symbols in `COMPAT_SYMBOLS`:
        *   `EVP_sha512` — core SHA-512 (required; `[FAIL]` if missing).
        *   `EVP_PBE_scrypt` — scrypt KDF (required by CPython `hashlib`; `[FAIL]` if missing).
        *   `EVP_blake2b` — optional on AWS-LC (`[INFO]` if absent; Python uses HACL*/libb2).
        *   `EVP_blake2b512` — optional on AWS-LC (`[INFO]` if absent; Python uses HACL*/libb2).
        *   `OSSL_PROVIDER_load` — OpenSSL 3+/4+ provider API (`[INFO]` if absent on AWS-LC).
        *   `SSL_verify_client_post_handshake` — TLS 1.3 post-handshake auth (`[INFO]` if absent on AWS-LC).
    *   *Layer 2 (Application Level)*: Runs `hashlib.blake2b(b"test")` to validate high-level `hashlib` behavior.
*   **Backend-Aware Pass Criteria**:
    *   `library_check.success` is `True` when both core symbols (`EVP_sha512` and `EVP_PBE_scrypt`) are present **and** either a BLAKE2b symbol is exported **or** the detected backend is `aws-lc` (`awslc_blake2_omitted_expected: true`).
    *   `overall_success` requires both `library_check.success` and `hashlib_check.success`.
*   **Strict Environment Enforcement**: Enforces Python **3.10+** and exits `0` on overall success or `1` on failure.

## Command Line Arguments

| Argument | Type | Required | Default | Description |
| :--- | :--- | :--- | :--- | :--- |
| `libcrypto_path` | String | Yes | N/A | Full path to the custom `libcrypto` shared library (e.g., `/opt/lib/aws-lc/lib64/libcrypto.so` or `/opt/lib/openssl/lib64/libcrypto.so`). |
| `--json` | Flag | No | `False` | Output structured JSON instead of plain text. |

## Examples on How to Use

### Isolated AWS-LC Verification
```bash
/opt/lib/python314/bin/python3.14 check_crypto_symbols.py /opt/lib/aws-lc/lib64/libcrypto.so
```

Sample output (AWS-LC intentionally omits `EVP_blake2b*`, `OSSL_PROVIDER_load`, and optionally `SSL_verify_client_post_handshake`):
```text
Python Linked OpenSSL: OpenSSL 1.1.1 (compatible; AWS-LC)

--- Checking for OpenSSL symbols ---
Attempting to load library: /opt/lib/aws-lc/lib64/libcrypto.so
Library loaded successfully.
Detected Library Version: AWS-LC ...
Detected Backend Family:  aws-lc
[INFO] Symbol 'EVP_blake2b' not present — blake2b (optional on AWS-LC; Python uses HACL*/libb2).
[INFO] Symbol 'EVP_blake2b512' not present — blake2b512 (optional on AWS-LC; Python uses HACL*/libb2).
[PASS] Symbol 'EVP_PBE_scrypt' found in the library — scrypt KDF (required by CPython hashlib).
[PASS] Symbol 'EVP_sha512' found in the library — SHA-512 (core hashlib).
[INFO] Symbol 'OSSL_PROVIDER_load' not present — OpenSSL 3+/4+ provider API (absent on AWS-LC).
[INFO] Symbol 'SSL_verify_client_post_handshake' not present — TLS 1.3 post-handshake auth (optional on AWS-LC).

--- Checking hashlib behavior ---
hashlib module loaded successfully.
[PASS] hashlib.blake2b() call succeeded.

All checks PASSED.
```

### Isolated OpenSSL 3.x / 4.x Verification
```bash
python3 check_crypto_symbols.py /opt/lib/openssl/lib64/libcrypto.so
```

### JSON Output for Automation
```bash
python3 check_crypto_symbols.py /opt/lib/openssl/lib64/libcrypto.so --json
```
The JSON output includes `python_linked_openssl`, `library_check` (`loaded`, `version`, `backend_family`, `awslc_blake2_omitted_expected`, `symbols`, `symbol_notes`, `success`, `error`), `hashlib_check`, and `overall_success`.

### Getting Help
```bash
python3 check_crypto_symbols.py --help
```
