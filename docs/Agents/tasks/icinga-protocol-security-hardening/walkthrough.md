# Walkthrough -- Icinga Protocol Mutual TLS & ProgramData ACL Hardening (`icinga-protocol-security-hardening`)

## Executive Summary

Two security weaknesses were fixed, plus a pre-authentication denial of service found in a follow-up review:

* **V1 -- unauthenticated Icinga Protocol listener.** Any peer able to reach TCP `5665` could complete an anonymous TLS handshake and send `event::ExecuteCommand` (or `pki::UpdateCertificate`). Every Icinga Protocol connection is now mutually authenticated: the remote certificate must chain up to the pinned Icinga CA (`ca.crt`) and carry a Common Name of a configured endpoint (inbound) or of the dialed endpoint (outbound). Unauthorized peers are rejected inside the TLS handshake and never reach the JSON-RPC layer.
* **V2 -- world-writable `Binaries` directory.** The `ProgramData\IcingaForWindows` tree inherited the default `C:\ProgramData` ACL (`BUILTIN\Users` may create files). `Protect-ModuleDirectory` now applies a protected DACL (`SYSTEM`, `BUILTIN\Administrators`, executing account), resets owner and explicit ACEs on every existing child and removes planted links -- on install and on every agent start.
* **Pre-authentication DoS on the listener.** Every accepted TCP connection got its own reader thread from the shared runspace pool before the TLS handshake, without any bound, and was registered in `Connections` by IP before authentication. A single trickling connection from a parent's address locked that parent out (listener *and* connector), and connections from many addresses consumed hundreds of MB and the thread pool. Unauthenticated peers are now tracked as pending handshakes (2 per address, 16 in total, 10 s deadline, oldest evicted) and registered in `Connections` only after the mutual TLS handshake.

## Under-the-Hood Deep Dive

### Peer validation (`Test-TlsPeerCertificate`)

1. `$null` certificate -> `1157`, `$false`.
2. `X509Chain` with `ExtraStore = { CA }`, `AllowUnknownCertificateAuthority`, `RevocationMode = NoCheck`. `Chain.Build()` enforces signatures and validity periods (`NotTimeValid` is not suppressed by the flag).
3. `AllowUnknownCertificateAuthority` would also accept a foreign self-signed root, so the last chain element must have the CA thumbprint, and the chain must have at least two elements (a peer presenting the CA itself or any self-signed certificate is rejected) -> otherwise `1158`.
4. CN (`GetNameInfo(SimpleName)`) compared ordinal case-insensitive against the allowed names; empty list rejects -> `1159`.
5. `X509Chain` and the copied `X509Certificate2` are disposed in `finally`; exceptions return `$false` (fail closed).

### Handshake integration (`Open-SSLStream`)

* `-RequirePeerCertificate` without CA -> `1161`, without names -> `1159`, both before touching the socket.
* The `SslStream` gets a `RemoteCertificateValidationCallback` scriptblock calling `Test-TlsPeerCertificate`. It runs synchronously on the socket reader thread inside `AuthenticateAs*()` and resolves `$PeerCACertificate` / `$AllowedPeerNames` from the function scope.
* Server mode passes `clientCertificateRequired = $true`, so a `CertificateRequest` is sent.
* After the handshake, a missing `RemoteCertificate` closes the connection (`1157`) as defense in depth.
* Without `-RequirePeerCertificate` (REST API) the behavior is unchanged -- covered by a dedicated test.

### Icinga Protocol wiring (`Start-IcingaProtocolSocketReader`)

* Loads `ca.crt` via `Get-IcingaProtocolCACertificate` (`50026` missing, `50027` invalid).
* Allowed names: inbound = keys of `Public.IcingaProtocol.Config.Endpoints` (`IDictionary` or `PSCustomObject`), outbound = `@($Endpoint)`.
* Missing CA or names -> socket closed, thread stopped. The CA object is disposed right after the handshake.

### ACL hardening (`Protect-ModuleDirectory`)

* Root: `SetAccessRuleProtection($true, $false)`, owner `S-1-5-32-544`, `FullControl` `(OI)(CI)` for `S-1-5-18`, `S-1-5-32-544` and the current SID; applied via `Set-Acl -LiteralPath`.
* Children: stack-based walk over `DirectoryInfo.GetFileSystemInfos()`, never following reparse points. Reparse points are deleted as links only (`Directory.Delete(path, $false)` / `File.Delete`). Every other item: owner -> Administrators, explicit ACEs removed, inheritance on.
* Any failure -> `61` with the list of failed items; never throws. Non-Windows -> `62`.

### Pending handshake limits (`Add-IcingaProtocolPendingHandshake`, `Remove-IcingaProtocolPendingHandshake`)

* Registry: `Public.IcingaProtocol.PendingHandshakes` (`ConcurrentDictionary[string, object]`, id -> `@{ Address; Client; Started }`). The listener is the only thread that adds entries, so the limits hold without locks; readers only remove their own entry.
* On every accepted connection: (1) entries older than `HandshakeTimeout` are evicted (`50032`); (2) if the address already has `MaxPendingHandshakesPerAddress` entries, its oldest is evicted (`50033`); (3) if `MaxPendingHandshakes` entries exist, the oldest overall is evicted (`50033`); (4) the new connection is registered (`50030`).
* Evicting closes the `TcpClient`, which aborts the blocking `AuthenticateAsServer()` on the reader thread. Release (`50031`, reader, socket untouched) and eviction (listener, socket closed) both go through `TryRemove`, so exactly one of them wins.
* Missing or non-positive configuration values fall back to 16 / 2 / 10 (older or test-provided `Config` objects).
* Accept loop: `Test-ThreadRunning -NoSleep` (the loop blocks in `AcceptTcpClient()` anyway) and `New-Thread -NoStartDelay` for reader threads, so no fixed pause caps the accept rate.
* Why eviction instead of rejection: rejecting newcomers lets an attacker hold all slots with a few slow connections (8 addresses re-opening every 10 s would fill the global limit). With eviction, the attacker must open connections faster than a legitimate handshake completes; resource usage stays bounded either way.

### Registration after authentication

* `Test-IcingaProtocolClientStatus` is read-only (it used to insert `$null` entries for unknown addresses).
* The listener no longer calls `Add-IcingaProtocolClient`; `Start-IcingaProtocolSocketReader` registers incoming peers after `TlsHandshakeSuccessful` using the remote address captured before the handshake. The connector keeps registering outgoing connections.
* `Connections` is a synchronized hashtable (`New-IcingaAgentEnvironment`) and `Add-IcingaProtocolClient` upserts through the indexer, because reader threads and the connector now write concurrently.

## Runtime Flow

1. `Start-IcingaAgent` -> `New-IcingaAgentEnvironment` -> `Protect-ModuleDirectory` (`60` / `61`).
2. Listener accepts a TCP client -> duplicate check (`Test-IcingaProtocolClientStatus`, read-only) -> `Add-IcingaProtocolPendingHandshake` (timeouts / evictions) -> `Start-IcingaProtocolSocketReader` thread with `-HandshakeId`.
3. Reader loads `ca.crt`, computes allowed endpoint names, calls `Update-TCPConnection -RequirePeerCertificate`.
4. `Open-SSLStream` -> `AuthenticateAsServer($Cert, $true, Tls12, $false)` -> callback -> `Test-TlsPeerCertificate`.
5. Reader releases the pending handshake (`Remove-IcingaProtocolPendingHandshake`), successful or not.
6. Rejected: TLS alert 46 (`certificate unknown`), connection closed, `1155` logged together with `1157` / `1158` / `1159`; nothing is read from the socket, nothing is registered.
7. Accepted: `1160` + `1156`, peer registered in `Connections` (`Add-IcingaProtocolClient`), heartbeat/writer threads start, `icinga::Hello` and `pki::RequestCertificate` are sent, JSON-RPC is dispatched to the workers.

## Verification Results

All commands executed on Windows 11 (PowerShell 7 and Windows PowerShell 5.1 / .NET Framework 4.8, Pester 6.2.0), non-elevated session.

| Command | Result |
|---------|--------|
| `.\build\Build-ModuleProject.ps1 -SkipTests -TestDaemonMemoryLeaks` | Built, `No Daemon memory leaks detected` |
| `.\build\Build-ModuleDocs.ps1 -Strict $true` | Exit code `0` |
| `.\build\Test-ModuleCodeStyling.ps1` | `All Code Styling & SPDX License checks passed` (0 violations) |
| `.\build\Test-ModuleChangelog.ps1` | `Changelog & Roadmap governance checks passed` |
| `.\build\Invoke-ScriptAnalysis.ps1 -FailOn 'Warning'` | `Build-breaking: 0` (24 pre-existing advisory `TypeNotFound` in class files) |
| `.\build\Invoke-ModuleTests.ps1` (PowerShell 7) | **567 passed, 0 failed, 1 skipped** |
| `.\build\Invoke-ModuleTests.ps1` (Windows PowerShell 5.1) | 565 passed, **2 failed**, 1 skipped -- both failures (`Changelog.Tests.ps1` fork PR discovery, `Install-IcingaForWindows.Tests.ps1` `-DryRun` diff) fail identically on an untouched `main` worktree under 5.1 and are unrelated to this change |
| `Tests/IcingaProtocolPeerAuthentication.Tests.ps1` (both shells) | 20 passed, 1 skipped (elevated-only ACL test) |
| `Tests/IcingaProtocolHandshakeLimit.Tests.ps1` (both shells) | 12 passed |

### Local re-scan of V1

Server: the real `Start-IcingaProtocolSocketReader` -> `Update-TCPConnection` -> `Open-SSLStream` path in a separate runspace with an isolated `ProgramData` and a test PKI; only the node certificate loader was replaced (the real one reads `Cert:\CurrentUser\My`). Client: .NET `SslStream` replaying the original probe (`icinga::Hello` + `event::ExecuteCommand` for `Invoke-IcingaCheckUptime`).

| Probe | Bytes from server | RPC methods from server | Check executed |
|-------|-------------------|-------------------------|----------------|
| Anonymous, no client certificate (original V1 probe) | 0 | -- | no |
| Client certificate from a foreign CA, `CN=icinga-master` | 0 | -- | no |
| Icinga CA certificate, CN not a configured endpoint | 0 | -- | no |
| Icinga CA certificate of configured endpoint `icinga-master` | 350 | `icinga::Hello`, `pki::RequestCertificate`, `event::Heartbeat` | n/a (no worker threads in the harness) |

`openssl s_client -connect 127.0.0.1:<port> -tls1_2` without a client certificate now shows `Client Certificate Types: RSA sign, DSA sign, ECDSA sign` (the server requests a certificate) and ends with `ssl/tls alert certificate unknown ... SSL alert number 46`.

### Pre-authentication flood re-scan of the listener

Agent under test: the real `Start-IcingaProtocolListener` -> `New-Thread` -> `Start-IcingaProtocolSocketReader` path in its own `pwsh` process (isolated `ProgramData`, test PKI, node certificate in `Cert:\CurrentUser\My`), listening on `127.0.0.1`. Attackers: unauthenticated "slowloris" peers (TLS record header announcing 16 KB, then one byte per interval, which keeps every 5 s socket read alive) bound to distinct loopback source addresses. Parent: CA-signed `CN=icinga-master` from `127.0.0.1`, retrying every second until it receives `icinga::Hello`. Each scenario uses a fresh agent process.

| Scenario | Before (`317b4c4`) | Limits only (accept loop unchanged) | Limits + accept loop without pauses |
|----------|--------------------|-------------------------------------|-------------------------------------|
| S1: 1 slowloris connection from the parent's own address | **no Hello within 40 s** (40 attempts, duplicate check hit the attacker's entry) | Hello after 1.4 s | Hello after 1.4 s |
| S2: 150 addresses, one connection each | **no Hello within 45 s**; 104 reader threads, 60 -> 319 MB, 127 attacker addresses left in `Connections` | no Hello within 45 s (accept backlog); 16 threads, 134 MB, 0 entries | Hello after 1.2 s; 16 threads, 161 MB, `Connections` = parent only |
| S3: 40 addresses re-opening every 2 s when closed | Hello after 14.5 s; 41 threads, 190 MB | **no Hello within 45 s** (regression, see below) | Hello after 1.3 s; 16 threads, 160 MB |
| S4: 100 addresses re-opening every 250 ms (~28 connections/s, 1740 in total) | -- | -- | Hello after 3.8 s (2nd attempt); 17 threads, 220 MB |

The middle column is why the accept loop is part of this change: with the limits alone, stalled handshakes are closed, re-connecting attackers keep refilling the kernel backlog, and at ~1.6 accepts per second (100 ms loop pause + 500 ms `New-Thread` pause) the parent's connection waited longer than its own handshake timeout. Measured cost of `New-Thread` before the change: 513 ms per call with idle runspaces, of which 500 ms is the fixed pause (a plain `PowerShell.BeginInvoke()` on the pool takes 1.9 ms).

## Practical Examples

```powershell
# Trust anchor (required, otherwise every Icinga Protocol connection is rejected with 50026)
Import-IcingaCertAuthority -Path 'C:\Temp\ca.crt';

# Endpoint names must equal the CN of the Icinga 2 parent certificates
New-IcingaProtocolEnvironment `
    -Endpoints @(
        (New-IcingaProtocolEndpoint -Name 'icinga-master01.example.com' -Address '192.0.2.10' -Port 5665)
    ) `
    -Zone 'master' `
    -Hostname '$fqdn' `
    -TlsCertConfig (New-IcingaTlsCertConfig -CertCN '$fqdn' -CertIssuer @('Icinga CA', '$fqdn') -CertStore 'My' -CertStoreLocation 'CurrentUser');

# Verify the ProgramData ACL after installation (elevated)
icacls "$env:ProgramData\IcingaForWindows";
```
