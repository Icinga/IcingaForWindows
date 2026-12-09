# Task Checklist -- Icinga Protocol Mutual TLS & ProgramData ACL Hardening (`icinga-protocol-security-hardening`)

## Implementation Tasks

- [x] Create branch `security/security-fix` from `main` without committing changes.
- [x] Draft `docs/Agents/tasks/icinga-protocol-security-hardening/implementation_plan.md`.
- [x] Add return codes `60`-`63` (Security), `1157`-`1161` (TcpStack) and `50026`-`50029` (IcingaProtocol) in `src/Core/ErrorHandling/Private/Set-InternalExitCodes.ps1`.
- [x] Add `src/Core/TCPStack/Private/Test-TlsPeerCertificate.ps1` (pinned-CA chain build, root thumbprint pin, chain length >= 2, CN allow-list, fail closed).
- [x] Extend `src/Core/TCPStack/Private/Open-SSLStream.ps1` with `-RequirePeerCertificate`, `-PeerCACertificate`, `-AllowedPeerNames`, `RemoteCertificateValidationCallback`, `clientCertificateRequired`, fail-closed guards and post-handshake `RemoteCertificate` check.
- [x] Forward the new parameters in `src/Core/TCPStack/Private/Update-TCPConnection.ps1` (REST API call site unchanged).
- [x] Add `src/IcingaProtocol/Private/Get-IcingaProtocolCACertificate.ps1` (`ca.crt` loader).
- [x] Enforce mutual TLS for inbound and outbound connections in `src/IcingaProtocol/Private/Start-IcingaProtocolSocketReader.ps1`.
- [x] Make `src/IcingaProtocol/Public/Import-IcingaCertAuthority.ps1` parse the payload first and write `ca.crt` (ASCII, no BOM) on every OS.
- [x] Add `src/Security/Private/Protect-ModuleDirectory.ps1` and call it from `src/Config/Private/New-ModuleConfigEnvironment.ps1` and `src/IcingaProtocol/Private/New-IcingaAgentEnvironment.ps1`.
- [x] Add `Tests/IcingaProtocolPeerAuthentication.Tests.ps1` (21 tests: validator unit tests, real loopback mTLS handshakes, `ca.crt` lifecycle, ACL hardening).
- [x] Update `docs/General/Installation.md`, `docs/General/Changelog.md`, `docs/General/Roadmap.md`.
- [x] Regenerate `lib/` and `docs/Icinga.*.md` / `docs/index.md`; run all gates.
- [x] Re-scan V1 locally against the real accept path (see `walkthrough.md`).
- [x] Complete `docs/Agents/tasks/icinga-protocol-security-hardening/walkthrough.md`.
- [x] Bound unauthenticated listener connections: `src/IcingaProtocol/Private/Add-IcingaProtocolPendingHandshake.ps1` and `Remove-IcingaProtocolPendingHandshake.ps1` (per-address / global limit with oldest eviction, 10 s deadline), wired into `Start-IcingaProtocolListener.ps1` and `Start-IcingaProtocolSocketReader.ps1` (`-HandshakeId`).
- [x] Register incoming peers in `Connections` only after the mutual TLS handshake (`Start-IcingaProtocolSocketReader.ps1`); make `Test-IcingaProtocolClientStatus.ps1` read-only and `Add-IcingaProtocolClient.ps1` a race-free upsert on a synchronized hashtable (`New-IcingaAgentEnvironment.ps1`).
- [x] Remove the fixed pauses from the listener accept loop (`Test-ThreadRunning -NoSleep`, new opt-in `New-Thread -NoStartDelay` in `src/Core/Threading/Private/New-Thread.ps1`): they capped the listener at ~1.6 accepts per second, so re-connecting attackers starved the parent once stalled handshakes were closed.
- [x] Add return codes `50030`-`50033` and the limit keys `MaxPendingHandshakes`, `MaxPendingHandshakesPerAddress`, `HandshakeTimeout` (`IcingaForWindows.psm1`).
- [x] Add `Tests/IcingaProtocolHandshakeLimit.Tests.ps1` (limits, eviction, timeout, defaults, read-only status check, real socket reader over loopback).
- [x] Flood re-scan of the real listener before and after the change (see `walkthrough.md`).

## Open Follow-Up Tasks

- [ ] **Elevated ACL verification:** Run `Tests/IcingaProtocolPeerAuthentication.Tests.ps1` from an elevated session (the `Protect-ModuleDirectory` test is skipped otherwise) and verify `icacls C:\ProgramData\IcingaForWindows` on a real installation.
- [ ] **Live re-validation of V1:** Deploy the branch to the original test host, re-import the CA with `Import-IcingaCertAuthority` (existing installations only have it in `Cert:\LocalMachine\Root`, not as `ca.crt`), restart the agent and repeat the anonymous handshake / `event::ExecuteCommand` probe.
- [ ] **Remove the `Cert:\LocalMachine\Root` import:** Peer validation no longer needs the Icinga CA in the machine-wide root store; trusting it there lets the CA key holder issue certificates trusted by every TLS client on the host.
- [ ] **Per-execution `Binaries` ACL check:** Refuse to execute external checks when the `Binaries` DACL grants write access to non-administrators (defense in depth if `Protect-ModuleDirectory` failed, e.g. non-elevated service account).
- [x] **Register inbound clients after the handshake:** done together with the pending handshake limits (see above).
- [ ] **CA download pinning:** `Import-IcingaCertAuthority -Path http(s)://...` trusts whatever the URL returns; offer an expected-thumbprint parameter.

## Known Limitations & Technical Debt

- **SChannel handshake ordering:** On Windows, SChannel completes the TLS 1.2 handshake before .NET invokes the validation callback. A rejected client therefore may see a "completed" handshake on its side, followed by TLS alert 46 (`certificate unknown`) and connection close. No application data is ever read or sent by the server for such peers (verified by the re-scan).
- **Revocation:** Not checked (Icinga PKI publishes neither CRL nor OCSP); revoked endpoints must be removed from the configured endpoint list or the CA rotated.
- **SAN:** Only the certificate CN is compared, matching Icinga 2's own endpoint identity semantics.
- **Upgrade note:** Installations created before this change have no `ca.crt` on Windows and will reject all Icinga Protocol connections (`50026`) until `Import-IcingaCertAuthority` is run again.
- **Same-address attackers:** A peer sharing a parent's source address (NAT, or a local user on the parent host) can still evict that parent's pending handshake if it opens new connections faster than the parent completes its handshake (milliseconds). It can no longer hold a slot permanently, block the connector, or occupy the parent's `Connections` entry. Restricting TCP `5665` to the parent addresses remains the primary control.
- **Deadline enforcement is lazy:** Timed out handshakes are closed when the next connection is accepted (no timer thread). Between accepts, at most `MaxPendingHandshakes` stalled handshakes occupy reader threads.

## Next Steps

1. Elevated test run and live re-validation on the test host (see follow-ups above).
2. Open a PR; let `changelog-link` stamp the PR number onto the three Security bullets.
