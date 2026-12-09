# Implementation Plan -- Icinga Protocol Mutual TLS & ProgramData ACL Hardening (`security-fix`)

Branch: `security/security-fix` (from `main`)

## 1. Problem Statement & Objectives

A security review of the Icinga Protocol stack identified two exploitable weaknesses:

| ID | Weakness | Impact |
|----|----------|--------|
| V1 | The Icinga Protocol listener (`Start-IcingaProtocolListener`, default `0.0.0.0:5665`) called `SslStream.AuthenticateAsServer($Cert, $false, ...)` without requesting a client certificate and without a `RemoteCertificateValidationCallback`. `Start-IcingaProtocolWorker` dispatches `event::ExecuteCommand` and `pki::UpdateCertificate` without any sender check. | Any host able to reach the port completes the TLS handshake anonymously and can execute `Invoke-IcingaCheck*` plugins or approved `Binaries` as the agent account, receiving the output; it can also replace the node certificate. |
| V2 | `$env:ProgramData\IcingaForWindows` (including `Binaries`) inherits the default `C:\ProgramData` ACL, which allows `BUILTIN\Users` to create files and folders in every subdirectory (`CREATOR OWNER` gains full control over them). | Any local user can place an executable or `.ps1` into `Binaries`, which the agent executes with its own (typically `SYSTEM`) privileges: local privilege escalation. The same applies to `ca.crt` and configuration files. |

Objectives:

1. Reject every Icinga Protocol peer which does not present a certificate signed by the Icinga CA whose Common Name is a configured endpoint -- **during the TLS handshake**, before any JSON-RPC byte is parsed.
2. Validate the parent certificate on outgoing connections with the same rules (CA + CN = dialed endpoint) without relying on the Windows trust store.
3. Fail closed when no CA or no endpoint is configured.
4. Keep the REST API behavior unchanged (anonymous TLS, access control on HTTP level).
5. Restrict the ProgramData tree to `SYSTEM`, `BUILTIN\Administrators` and the executing account, and neutralize items planted before hardening.

## 2. Architecture & Design Decisions

### 2.1 Peer authentication (V1)

* **Opt-in on the generic TCP stack.** `Open-SSLStream` / `Update-TCPConnection` are shared with the REST API (`Start-RestApiWorker`). Mutual TLS is therefore enabled through new parameters (`-RequirePeerCertificate`, `-PeerCACertificate`, `-AllowedPeerNames`) which only `Start-IcingaProtocolSocketReader` passes. The REST API call site is unchanged.
* **Validation inside the handshake.** With `-RequirePeerCertificate`, `Open-SSLStream` constructs the `SslStream` with a `RemoteCertificateValidationCallback` and calls `AuthenticateAsServer($Cert, $true, ...)`. The callback invokes `Test-TlsPeerCertificate`; returning `$false` makes `AuthenticateAs*()` throw, the connection is closed and `TlsHandshakeAsServerFailed` / `TlsHandshakeAsClientFailed` is returned. A post-handshake `RemoteCertificate -ne $null` check adds defense in depth.
* **Callback runspace semantics.** The callback runs synchronously on the thread calling `AuthenticateAs*()` (the socket reader runspace), so it has a `DefaultRunspace` and resolves `$PeerCACertificate` / `$AllowedPeerNames` from the `Open-SSLStream` scope. This is proven by the loopback handshake tests on PowerShell 5.1 and 7. If the callback ever threw, the handshake would fail -- the design fails closed.
* **Chain validation without the system trust store (`Test-TlsPeerCertificate`).** `X509Chain` with `ExtraStore = { Icinga CA }`, `AllowUnknownCertificateAuthority`, `RevocationMode = NoCheck` (Icinga PKI has no CRL/OCSP). Because `AllowUnknownCertificateAuthority` accepts *any* self-signed root (and partial chains), the root element of the built chain is pinned to the CA thumbprint and the chain must contain at least two elements (the peer may not present the CA itself or a self-signed certificate). Validity periods are enforced by `Chain.Build`.
* **Identity check.** The certificate CN (`GetNameInfo(SimpleName)`) must equal (ordinal, case-insensitive) one of the allowed names. Inbound: all keys of `Public.IcingaProtocol.Config.Endpoints` (hashtable in memory, PSCustomObject after `Connection.json`); outbound: exactly the dialed endpoint name. An empty list rejects everyone.
* **Trust anchor.** `Get-IcingaProtocolCACertificate` loads `Certificates\ca.crt`. `Import-IcingaCertAuthority` now parses the payload first (invalid input throws before anything is written) and writes `ca.crt` as BOM-less ASCII PEM on every OS; the existing `Cert:\LocalMachine\Root` import on Windows is kept for compatibility (follow-up: remove it).
* **Fail closed.** No `ca.crt` -> `50026` and the socket is closed; no endpoints -> `50029`; `-RequirePeerCertificate` without CA -> `1161`; without allowed names -> `1159`.
* **Classes & threads.** Only .NET BCL types are used (`X509Chain`, `X509Certificate2`), no PowerShell class literals. The CA certificate is loaded per connection inside the socket reader thread and disposed right after the handshake.

### 2.2 ProgramData ACL (V2)

* **`Protect-ModuleDirectory` (`src/Security/Private`).** Creates the root if missing, applies a new `DirectorySecurity` with `SetAccessRuleProtection($true, $false)` (no inherited ACEs from `C:\ProgramData`), owner `BUILTIN\Administrators`, and `FullControl` (`ContainerInherit, ObjectInherit`) for `S-1-5-18`, `S-1-5-32-544` and the executing account SID.
* **Existing children.** Iterative stack walk via `DirectoryInfo.GetFileSystemInfos()` that never descends into reparse points. Reparse points are deleted (`Directory.Delete(path, $false)` / `File.Delete` remove only the link, never the target) because they could redirect `Binaries` outside the protected tree. All other items get owner `BUILTIN\Administrators`, all explicit ACEs removed and inheritance enabled -- so a file planted earlier by a user loses both its `CREATOR OWNER` rights and its owner's implicit `WRITE_DAC`.
* **Call sites.** `New-ModuleConfigEnvironment` (installer) before creating `Binaries` / `Config`, and `New-IcingaAgentEnvironment` on every agent start. Failures (non-elevated) are reported as `61` and never throw.
* **Default path.** Resolved from `$env:ProgramData` at call time (like `Get-ModuleConfigDirectory`), not from the load-time `Public.Config.Root`.
* **Non-Windows.** Skipped (`62`); the Linux/macOS fallback lives in `$HOME`.

### 2.3 Return codes (`Set-InternalExitCodes`)

| Code | Key | Area | Severity |
|------|-----|------|----------|
| 60 | `ModuleDirectoryProtected` | Security | Info |
| 61 | `ModuleDirectoryProtectFailed` | Security | Error |
| 62 | `ModuleDirectoryProtectSkipped` | Security | Debug |
| 63 | `ModuleDirectoryReparsePointRemoved` | Security | Warning |
| 1157 | `TlsPeerCertificateMissing` | TcpStack | Warning |
| 1158 | `TlsPeerCertificateUntrusted` | TcpStack | Warning |
| 1159 | `TlsPeerCertificateNameMismatch` | TcpStack | Warning |
| 1160 | `TlsPeerCertificateValid` | TcpStack | Debug |
| 1161 | `TlsPeerCACertificateMissing` | TcpStack | Error |
| 50026 | `IcingaCACertificateNotFound` | IcingaProtocol | Error |
| 50027 | `IcingaCACertificateLoadFailed` | IcingaProtocol | Error |
| 50028 | `IcingaCACertificateLoaded` | IcingaProtocol | Debug |
| 50029 | `IcingaProtocolPeerNamesEmpty` | IcingaProtocol | Error |

## 3. Proposed Changes

### TCP stack
* `[NEW]` `src/Core/TCPStack/Private/Test-TlsPeerCertificate.ps1`
* `[MODIFY]` `src/Core/TCPStack/Private/Open-SSLStream.ps1` -- peer validation callback, `clientCertificateRequired`, fail-closed guards
* `[MODIFY]` `src/Core/TCPStack/Private/Update-TCPConnection.ps1` -- parameter pass-through

### Icinga Protocol
* `[NEW]` `src/IcingaProtocol/Private/Get-IcingaProtocolCACertificate.ps1`
* `[MODIFY]` `src/IcingaProtocol/Private/Start-IcingaProtocolSocketReader.ps1` -- CA + peer names, mutual TLS for both directions
* `[MODIFY]` `src/IcingaProtocol/Public/Import-IcingaCertAuthority.ps1` -- parse first, `ca.crt` on all OSes
* `[MODIFY]` `src/IcingaProtocol/Private/New-IcingaAgentEnvironment.ps1` -- `Protect-ModuleDirectory` on start

### Security / Config
* `[NEW]` `src/Security/Private/Protect-ModuleDirectory.ps1`
* `[MODIFY]` `src/Config/Private/New-ModuleConfigEnvironment.ps1`
* `[MODIFY]` `src/Core/ErrorHandling/Private/Set-InternalExitCodes.ps1`

### Tests & docs
* `[NEW]` `Tests/IcingaProtocolPeerAuthentication.Tests.ps1`
* `[MODIFY]` `docs/General/Installation.md`, `docs/General/Changelog.md`, `docs/General/Roadmap.md`

## 4. Data Flow

```mermaid
sequenceDiagram
    participant P as Remote peer
    participant L as Start-IcingaProtocolListener
    participant R as Start-IcingaProtocolSocketReader
    participant S as Open-SSLStream
    participant V as Test-TlsPeerCertificate
    participant W as Start-IcingaProtocolWorker

    P->>L: TCP connect :5665
    L->>R: New-Thread (TcpClient)
    R->>R: Get-IcingaProtocolCACertificate (ca.crt) + endpoint names
    alt no ca.crt or no endpoints
        R-->>P: close (50026 / 50029)
    end
    R->>S: Update-TCPConnection -RequirePeerCertificate
    S->>P: ServerHello + CertificateRequest
    P->>S: Client certificate (or none)
    S->>V: RemoteCertificateValidationCallback
    V-->>S: chain -> pinned CA? CN in endpoints?
    alt rejected (1157 / 1158 / 1159)
        S-->>P: TLS alert 46, close (1155)
    else accepted (1160)
        S-->>R: TlsHandshakeSuccessful (1156)
        R->>W: JSON-RPC (event::ExecuteCommand, ...)
    end
```

## 5. Verification Plan

1. `.\build\Build-ModuleProject.ps1 -SkipTests -TestDaemonMemoryLeaks`
2. `.\build\Build-ModuleDocs.ps1 -Strict $true`
3. `.\build\Test-ModuleCodeStyling.ps1` (0 violations), `.\build\Test-ModuleChangelog.ps1`
4. `.\build\Invoke-ScriptAnalysis.ps1 -FailOn 'Warning'`
5. `.\build\Invoke-ModuleTests.ps1` on PowerShell 7 and Windows PowerShell 5.1
6. Local re-scan of V1 against the real accept path (`Start-IcingaProtocolSocketReader`) with anonymous, foreign-CA, wrong-CN and valid-endpoint clients, plus an `openssl s_client` probe without client certificate
7. Elevated run of the `Protect-ModuleDirectory` Pester test (skipped when not elevated)
8. Live re-validation against the original test host after deployment
