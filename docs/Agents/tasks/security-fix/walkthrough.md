# Walkthrough -- Icinga Protocol Mutual TLS & ProgramData ACL Hardening (`security-fix`)

## Executive Summary

Two security weaknesses were fixed:

* **V1 -- unauthenticated Icinga Protocol listener.** Any peer able to reach TCP `5665` could complete an anonymous TLS handshake and send `event::ExecuteCommand` (or `pki::UpdateCertificate`). Every Icinga Protocol connection is now mutually authenticated: the remote certificate must chain up to the pinned Icinga CA (`ca.crt`) and carry a Common Name of a configured endpoint (inbound) or of the dialed endpoint (outbound). Unauthorized peers are rejected inside the TLS handshake and never reach the JSON-RPC layer.
* **V2 -- world-writable `Binaries` directory.** The `ProgramData\IcingaForWindows` tree inherited the default `C:\ProgramData` ACL (`BUILTIN\Users` may create files). `Protect-ModuleDirectory` now applies a protected DACL (`SYSTEM`, `BUILTIN\Administrators`, executing account), resets owner and explicit ACEs on every existing child and removes planted links -- on install and on every agent start.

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

## Runtime Flow

1. `Start-IcingaAgent` -> `New-IcingaAgentEnvironment` -> `Protect-ModuleDirectory` (`60` / `61`).
2. Listener accepts a TCP client -> `Start-IcingaProtocolSocketReader` thread.
3. Reader loads `ca.crt`, computes allowed endpoint names, calls `Update-TCPConnection -RequirePeerCertificate`.
4. `Open-SSLStream` -> `AuthenticateAsServer($Cert, $true, Tls12, $false)` -> callback -> `Test-TlsPeerCertificate`.
5. Rejected: TLS alert 46 (`certificate unknown`), connection closed, `1155` logged together with `1157` / `1158` / `1159`; nothing is read from the socket.
6. Accepted: `1160` + `1156`, heartbeat/writer threads start, `icinga::Hello` and `pki::RequestCertificate` are sent, JSON-RPC is dispatched to the workers.

## Verification Results

All commands executed on Windows 11 (PowerShell 7 and Windows PowerShell 5.1 / .NET Framework 4.8, Pester 6.2.0), non-elevated session.

| Command | Result |
|---------|--------|
| `.\build\Build-ModuleProject.ps1 -SkipTests -TestDaemonMemoryLeaks` | Built, `No Daemon memory leaks detected` |
| `.\build\Build-ModuleDocs.ps1 -Strict $true` | Exit code `0` |
| `.\build\Test-ModuleCodeStyling.ps1` | `All Code Styling & SPDX License checks passed` (0 violations) |
| `.\build\Test-ModuleChangelog.ps1` | `Changelog & Roadmap governance checks passed` |
| `.\build\Invoke-ScriptAnalysis.ps1 -FailOn 'Warning'` | `Build-breaking: 0` (24 pre-existing advisory `TypeNotFound` in class files) |
| `.\build\Invoke-ModuleTests.ps1` (PowerShell 7) | **555 passed, 0 failed, 1 skipped** |
| `.\build\Invoke-ModuleTests.ps1` (Windows PowerShell 5.1) | 553 passed, **2 failed**, 1 skipped -- both failures (`Changelog.Tests.ps1` fork PR discovery, `Install-IcingaForWindows.Tests.ps1` `-DryRun` diff) fail identically on an untouched `main` worktree under 5.1 and are unrelated to this change |
| `Tests/IcingaProtocolPeerAuthentication.Tests.ps1` (both shells) | 20 passed, 1 skipped (elevated-only ACL test) |

### Local re-scan of V1

Server: the real `Start-IcingaProtocolSocketReader` -> `Update-TCPConnection` -> `Open-SSLStream` path in a separate runspace with an isolated `ProgramData` and a test PKI; only the node certificate loader was replaced (the real one reads `Cert:\CurrentUser\My`). Client: .NET `SslStream` replaying the original probe (`icinga::Hello` + `event::ExecuteCommand` for `Invoke-IcingaCheckUptime`).

| Probe | Bytes from server | RPC methods from server | Check executed |
|-------|-------------------|-------------------------|----------------|
| Anonymous, no client certificate (original V1 probe) | 0 | -- | no |
| Client certificate from a foreign CA, `CN=icinga-master` | 0 | -- | no |
| Icinga CA certificate, CN not a configured endpoint | 0 | -- | no |
| Icinga CA certificate of configured endpoint `icinga-master` | 350 | `icinga::Hello`, `pki::RequestCertificate`, `event::Heartbeat` | n/a (no worker threads in the harness) |

`openssl s_client -connect 127.0.0.1:<port> -tls1_2` without a client certificate now shows `Client Certificate Types: RSA sign, DSA sign, ECDSA sign` (the server requests a certificate) and ends with `ssl/tls alert certificate unknown ... SSL alert number 46`.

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
