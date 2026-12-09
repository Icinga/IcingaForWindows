# Implementation Plan -- Icinga Protocol Mutual TLS & ProgramData ACL Hardening (`icinga-protocol-security-hardening`)

Branch: `security/security-fix` (from `main`). The task folder is named after the scope rather than the generic branch slug.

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

### 2.3 Pending handshake limits (pre-authentication DoS)

A follow-up review of the listener found that unauthenticated peers still controlled two resources before the TLS handshake:

| Weakness | Impact |
|----------|--------|
| `Start-IcingaProtocolListener` started one socket reader thread from the shared runspace pool (`MaxThreads = 200`, also used by workers, REST API and housekeeping) per accepted TCP connection, without any bound. A peer trickling one byte every few seconds keeps `AuthenticateAsServer()` alive indefinitely (the 5 s timeout applies per read). | Connections from many source addresses exhaust the thread pool and memory (every pool runspace imports the module). |
| The listener registered every peer in `Connections` (keyed by IP) *before* the handshake (`Test-IcingaProtocolClientStatus` even inserted `$null` entries). The duplicate check rejects new connections from an address with a live entry, and the connector skips endpoints whose address has a live entry. | One unauthenticated, trickling connection from a parent's address (shared NAT, or any local user on the parent host) locks that parent out of the listener *and* stops the connector from dialing out. Entries are never removed (unbounded growth with many addresses). |

Design:

* **Pending handshake registry.** `Public.IcingaProtocol.PendingHandshakes` is a `ConcurrentDictionary[string, object]` (handshake id -> `@{ Address; Client; Started }`). Only the listener thread adds entries (`Add-IcingaProtocolPendingHandshake`); socket readers remove their own entry after the handshake (`Remove-IcingaProtocolPendingHandshake`). Because there is a single writer, the limits can never be exceeded.
* **Limits.** `MaxPendingHandshakesPerAddress = 2`, `MaxPendingHandshakes = 16`, `HandshakeTimeout = 10` seconds (new keys in `Public.IcingaProtocol.Config`, with in-function defaults for configuration objects which lack them).
* **Evict oldest, never reject the newcomer.** On every accepted connection, timed out entries are closed first; then, if the per-address or global limit is reached, the *oldest* pending handshake of that scope is closed. Rejecting newcomers would let an attacker lock out legitimate parents by merely holding slots (eight addresses re-opening every 10 s would suffice for the global limit -- a regression compared to the unbounded pool). With eviction, the attacker has to open new connections faster than a legitimate handshake completes (milliseconds), while resource usage stays bounded.
* **Aborting a blocked handshake.** Evicting closes the `TcpClient` from the listener thread, which aborts the blocking `AuthenticateAsServer()` on the reader thread (`TlsHandshakeAsServerFailed`). `TryRemove` makes release and eviction mutually exclusive: a reader which already released its entry is never closed by the listener.
* **Registration after authentication.** `Test-IcingaProtocolClientStatus` no longer mutates `Connections`; the listener no longer calls `Add-IcingaProtocolClient`. `Start-IcingaProtocolSocketReader` registers incoming peers after `TlsHandshakeSuccessful`; the connector keeps registering outgoing connections (trusted direction, dialed address). `Connections` becomes a synchronized hashtable and `Add-IcingaProtocolClient` upserts via the indexer, because readers and the connector now write concurrently.
* **Threading.** Only BCL types (`ConcurrentDictionary`, synchronized `Hashtable`, `TcpClient`) cross threads; both shared objects live in `Public` (shared by reference through `Set-ThreadData`). No timers or callbacks: deadlines are enforced lazily on the next accepted connection, which is exactly when a slot is needed.
* **Accept rate.** The first flood re-scan showed a regression with the limits alone: the listener paused 100 ms per loop (`Test-ThreadRunning` without `-NoSleep`) and `New-Thread` paused another 500 ms after every thread start, capping the listener at ~1.6 accepted connections per second. Once stalled handshakes are closed, re-connecting attackers keep the kernel backlog full and the parent's connection waits longer than its own handshake timeout. `AcceptTcpClient()` blocks anyway, so the listener now uses `Test-ThreadRunning -NoSleep` and starts reader threads with the new opt-in `New-Thread -NoStartDelay` (every other caller keeps the 500 ms pause, which has been in place since the initial commit). Per-connection cost is now dominated by the reader thread itself, while concurrency stays bounded by the pending handshake limits.

### 2.4 Return codes (`Set-InternalExitCodes`)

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
| 50030 | `IcingaProtocolHandshakeRegistered` | IcingaProtocol | Debug |
| 50031 | `IcingaProtocolHandshakeReleased` | IcingaProtocol | Debug |
| 50032 | `IcingaProtocolHandshakeTimedOut` | IcingaProtocol | Warning |
| 50033 | `IcingaProtocolHandshakeEvicted` | IcingaProtocol | Warning |

## 3. Proposed Changes

### TCP stack
* `[NEW]` `src/Core/TCPStack/Private/Test-TlsPeerCertificate.ps1`
* `[MODIFY]` `src/Core/TCPStack/Private/Open-SSLStream.ps1` -- peer validation callback, `clientCertificateRequired`, fail-closed guards
* `[MODIFY]` `src/Core/TCPStack/Private/Update-TCPConnection.ps1` -- parameter pass-through

### Icinga Protocol
* `[NEW]` `src/IcingaProtocol/Private/Get-IcingaProtocolCACertificate.ps1`
* `[MODIFY]` `src/IcingaProtocol/Private/Start-IcingaProtocolSocketReader.ps1` -- CA + peer names, mutual TLS for both directions
* `[MODIFY]` `src/IcingaProtocol/Public/Import-IcingaCertAuthority.ps1` -- parse first, `ca.crt` on all OSes
* `[MODIFY]` `src/IcingaProtocol/Private/New-IcingaAgentEnvironment.ps1` -- `Protect-ModuleDirectory` on start, synchronized `Connections`, fresh `PendingHandshakes`
* `[NEW]` `src/IcingaProtocol/Private/Add-IcingaProtocolPendingHandshake.ps1` -- timeout sweep, per-address / global limit with oldest eviction
* `[NEW]` `src/IcingaProtocol/Private/Remove-IcingaProtocolPendingHandshake.ps1` -- release (reader) or evict and close (listener)
* `[MODIFY]` `src/IcingaProtocol/Private/Start-IcingaProtocolListener.ps1` -- pending handshake instead of pre-authentication registration, no fixed pauses in the accept loop
* `[MODIFY]` `src/Core/Threading/Private/New-Thread.ps1` -- opt-in `-NoStartDelay`
* `[MODIFY]` `src/IcingaProtocol/Private/Start-IcingaProtocolSocketReader.ps1` -- `-HandshakeId`, release after the handshake, register incoming peers after authentication
* `[MODIFY]` `src/IcingaProtocol/Private/Test-IcingaProtocolClientStatus.ps1` -- read-only, no more `$null` inserts
* `[MODIFY]` `src/IcingaProtocol/Private/Add-IcingaProtocolClient.ps1` -- race-free upsert
* `[MODIFY]` `IcingaForWindows.psm1` -- `PendingHandshakes` and the three limit keys in `Public.IcingaProtocol`

### Security / Config
* `[NEW]` `src/Security/Private/Protect-ModuleDirectory.ps1`
* `[MODIFY]` `src/Config/Private/New-ModuleConfigEnvironment.ps1`
* `[MODIFY]` `src/Core/ErrorHandling/Private/Set-InternalExitCodes.ps1`

### Tests & docs
* `[NEW]` `Tests/IcingaProtocolPeerAuthentication.Tests.ps1`
* `[NEW]` `Tests/IcingaProtocolHandshakeLimit.Tests.ps1`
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
    L->>L: Add-IcingaProtocolPendingHandshake (close timed out / evict oldest per address and in total)
    L->>R: New-Thread (TcpClient, HandshakeId)
    R->>R: Get-IcingaProtocolCACertificate (ca.crt) + endpoint names
    alt no ca.crt or no endpoints
        R-->>P: close (50026 / 50029)
    end
    R->>S: Update-TCPConnection -RequirePeerCertificate
    S->>P: ServerHello + CertificateRequest
    P->>S: Client certificate (or none)
    S->>V: RemoteCertificateValidationCallback
    V-->>S: chain -> pinned CA? CN in endpoints?
    R->>R: Remove-IcingaProtocolPendingHandshake (release slot, successful or not)
    alt rejected (1157 / 1158 / 1159)
        S-->>P: TLS alert 46, close (1155)
    else accepted (1160)
        S-->>R: TlsHandshakeSuccessful (1156)
        R->>R: Add-IcingaProtocolClient (Connections, authenticated peers only)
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
8. Pre-authentication flood re-scan of the real listener (separate agent process, slowloris peers from many loopback source addresses) before and after the pending handshake limits: parent lock-out, thread pool, memory, `Connections` growth
9. Live re-validation against the original test host after deployment
