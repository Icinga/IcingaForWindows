# Icinga for Windows Changelog

**The latest release announcements are available on [https://icinga.com/blog/](https://icinga.com/blog/).**

Please review the [Architecture & Developer Documentation](../Developer/) and [Roadmap](Roadmap.md) for details on subsystem design and upcoming milestones.

Released closed milestones can be found on [GitHub](https://github.com/Icinga/IcingaForWindows/milestones?state=closed).

## 27.0.0 (Unreleased)

[Issues and PRs](https://github.com/Icinga/IcingaForWindows/milestones)

### Enhancements

* [#27](https://github.com/Icinga/IcingaForWindows/pull/27) Ports the legacy `icinga-powershell-plugins` firewall check as `Invoke-IcingaCheckFirewall`, evaluating the effective `MSFT_NetFirewallProfile` state from the `ActiveStore` (local settings merged with Active Directory Group Policies), marking profiles set by Group Policy (`RSOP` store) with `(Group Policy)`, keeping the `-FirewallProfile` (`-Profile`) and `-Enabled` semantics, checking all profiles when none is given, reporting unknown profiles as `UNKNOWN`, and emitting `<profile>::ifw_firewall::enabled` performance data
* [#27](https://github.com/Icinga/IcingaForWindows/pull/27) Adds the optional `-OperationOption` parameter to `Get-IcingaWindowsInformation`, which runs the query as WQL through a disposed local `CimSession` with provider-specific `CimOperationOptions` (for example `@{ 'PolicyStore' = 'ActiveStore'; }`) and maps wrapped `CimException` errors to the existing `WindowsInformation*` return codes
* [#25](https://github.com/Icinga/IcingaForWindows/pull/25) Adds the foundational public `Install-IcingaForWindows` cmdlet (`InstallerHostnameMissing` `7000`, `InstallerCompleted` `7001`) to initialize base directories, register `IcingaForWindows::<Area>` Windows Event Log sources, and provision the initial node TLS certificate via `New-IcingaProtocolCertificate`, along with a step-by-step installation guide (`docs/General/Installation.md`) and expanded Quick Start TLS configuration examples in `README.md`
* [#26](https://github.com/Icinga/IcingaForWindows/pull/26) Adds zero-credential Pull Request changelog auto-linking (`build/Update-ModuleChangelog.ps1`), two-stage pre-merge PR link enforcement in `build/Test-ModuleChangelog.ps1`, and an automated `changelog-link` GitHub Actions workflow job
* [#23](https://github.com/Icinga/IcingaForWindows/pull/23) Enforces zero-exemption PowerShell code-styling compliance, mandatory `.NOTES` sections with Icinga GmbH `GPL-3.0-or-later` SPDX license headers across all source, build, bootstrap, manifest, test, and compiled `lib/` files, automated PR changelog validation (`build/Test-ModuleChangelog.ps1`), `docs/General/Changelog.md` and `docs/General/Roadmap.md` governance, and an updated English `README.md` with Mermaid architecture diagrams
* [#22](https://github.com/Icinga/IcingaForWindows/pull/22) Adds nine core monitoring plugins (`Invoke-IcingaCheckCPU`, `Invoke-IcingaCheckDirectory`, `Invoke-IcingaCheckMemory`, `Invoke-IcingaCheckPartitionSpace`, `Invoke-IcingaCheckPerfCounter`, `Invoke-IcingaCheckProcess`, `Invoke-IcingaCheckScheduledTask`, `Invoke-IcingaCheckService`, `Invoke-IcingaCheckUptime`), promotes `New-IcingaPlugin` to a public Plugin SDK cmdlet, and introduces the modular Icinga 2 `event::ExecuteCommand` PowerShell and external binary execution pipeline
* [#20](https://github.com/Icinga/IcingaForWindows/pull/20) Adds the unified `IcingaPlugin` fluent check and package evaluation framework along with `IcingaCheckResult`, `IcingaError`, and `Test-IcingaError`
* [#19](https://github.com/Icinga/IcingaForWindows/pull/19) Adds the background `IcingaPerformanceCounter` daemon, category snapshot reader, static AST counter discovery, and persistent counter cache
* [#18](https://github.com/Icinga/IcingaForWindows/pull/18) Adds the `IcingaThresholds` evaluation engine supporting Icinga range syntax, units, and percentage thresholds
* [#17](https://github.com/Icinga/IcingaForWindows/pull/17) Adds `IcingaUnit` and `ConvertTo-IcingaUnit` for SI and IEC unit conversion
* [#16](https://github.com/Icinga/IcingaForWindows/pull/16) Enhances `IcingaProtocol` stability, certificate handling, automatic module loading in `Build-ModuleProject.ps1`, and REST API thread inspection endpoints
* [#14](https://github.com/Icinga/IcingaForWindows/pull/14) Adds AST-based daemon endless-loop and `IDisposable` memory-leak detection (`build/Test-ModuleDaemonMemoryLeak.ps1`)
* [#4](https://github.com/Icinga/IcingaForWindows/pull/4) Adds configuration content diffing (`Compare-IcingaTextContent`) and native automation support
* [#3](https://github.com/Icinga/IcingaForWindows/pull/3) Introduces the GitHub Actions CI pipeline for module compilation, strict API documentation generation, `PSScriptAnalyzer`, daemon memory-leak checks, and Pester unit testing
* [#1](https://github.com/Icinga/IcingaForWindows/pull/1) Introduces the synchronized `$Global:IcingaForWindows` runtime architecture, runspace thread pool, structured logging daemon, TLS TCP stack, REST API, WebSocket client layer, and role-based access control

### Bugfixes

* [#25](https://github.com/Icinga/IcingaForWindows/pull/25) Fixes `Write-LoggingEntry` missing the `-Area` parameter expected by `Write-FunctionReturnValue` (using strict-mode-safe `$codeEntry['Area']` indexing in `Write-FunctionReturnValue`, initializing `Set-InternalExitCodes`, and falling back to `EventLogGenericLog` `'Logging'` when omitted or blank), ensures `Install-IcingaForWindows` initializes `Set-InternalExitCodes` before provisioning directories and Windows Event Log sources, deduplicates `IcingaForWindows::<Area>` sources case-insensitively in `Register-LoggingWindowsEventLog` with strict-mode-safe `Area` indexing and registers them in-process via `[System.Diagnostics.EventLog]` across Windows PowerShell 5.1 and PowerShell 7+ while reporting genuine registration errors and disposing `EventLogConfiguration` handles, hardens `Start-LoggingDaemon` with Windows-only Event Log guards, `0..65535` `EventId` bounds, `31839`-character truncation, and `try / finally` loop cleanup, disposes transient self-signed certificate and RSA key handles and creates the local `Certificates` directory in `New-IcingaProtocolCertificate`, and aligns comment-based help across `New-IcingaProtocolCertificate`, `Import-IcingaCertAuthority`, and `New-IcingaProtocolEnvironment`
* [#24](https://github.com/Icinga/IcingaForWindows/pull/24) Fixes `New-IcingaProtocolEnvironment` not creating the `IcingaProtocol` configuration directory before writing `Connection.json`
* [#23](https://github.com/Icinga/IcingaForWindows/pull/23) Fixes Windows PowerShell 5.1 `lib/IcingaForWindows.Kernel.ps1` parser errors and Mojibake when dot-sourcing BOM-less UTF-8 artifacts by enforcing strict 7-bit ASCII across all PowerShell source, build, test, and compiled `lib/` files, deterministic file sorting and SMB-safe reading in `build/Build-ModuleProject.ps1`, and UNC `ProviderPath` normalization across build and test scripts
* Fixes infinite exception loop in `Start-IcingaProtocolSocketWriter` when `WriterQueue` is disposed while the writer thread is still active (`c678e4f`)
* [#15](https://github.com/Icinga/IcingaForWindows/pull/15) [#13](https://github.com/Icinga/IcingaForWindows/pull/13) [#10](https://github.com/Icinga/IcingaForWindows/pull/10) [#7](https://github.com/Icinga/IcingaForWindows/pull/7) [#6](https://github.com/Icinga/IcingaForWindows/pull/6) Fixes memory leaks, file locks, and garbage-collection pressure across logging, worker queues, and compiled module loading
* [#12](https://github.com/Icinga/IcingaForWindows/pull/12) [#9](https://github.com/Icinga/IcingaForWindows/pull/9) Fixes `Start-ThreadHouseKeeper` lifecycle handling so completed and unresponsive threads are cleanly recycled
* [#11](https://github.com/Icinga/IcingaForWindows/pull/11) Fixes TCP client connection status verification and ensures `Open-SSLStream` closes the socket when an endpoint handshake fails
* [#8](https://github.com/Icinga/IcingaForWindows/pull/8) Fixes potential freezes on file locks by bounding secure file read and write retries

### Security

* [#22](https://github.com/Icinga/IcingaForWindows/pull/22) Restricts external check binary and `.ps1` script execution in `Resolve-IcingaProtocolCommand` and `Invoke-IcingaProtocolCheckCommand` strictly to the approved `Get-ModuleBinaryDirectory` path (`$env:ProgramData\IcingaForWindows\Binaries`), rejecting path traversal, Alternate Data Streams, and arbitrary PowerShell cmdlet invocation (`IWKB001003`)
* [#22](https://github.com/Icinga/IcingaForWindows/pull/22) Masks `[securestring]` check arguments as `'********'` in debug telemetry, passes secrets in-memory to PowerShell check plugins, and deterministically disposes temporary `SecureString` instances after execution
