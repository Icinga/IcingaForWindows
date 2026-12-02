<#
.SYNOPSIS
Pester unit test suite for Invoke-IcingaCheckFirewall in Icinga for Windows

.DESCRIPTION
Validates functional behavior, edge cases, and runtime contracts for
Invoke-IcingaCheckFirewall as part of the Icinga for Windows automated Pester
test suite, using stubbed MSFT_NetFirewallProfile CIM instances.

.NOTES
Executed via build/Invoke-ModuleTests.ps1 using Pester 5.0+.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
$ModulePath = Join-Path -Path $PSScriptRoot -ChildPath '..\IcingaForWindows.psd1';
if (-not (Get-Module -Name 'IcingaForWindows')) {
    Import-Module -Name $ModulePath -Force -Global;
}

Describe 'Invoke-IcingaCheckFirewall' {
    BeforeAll {
        $script:IcingaModule       = Get-Module -Name 'IcingaForWindows' -All |
            Where-Object { $_.ModuleType -eq 'Script' } |
            Select-Object -First 1;

        $script:OriginalDaemonFlag = $Global:IcingaForWindows.Protected.IsBackgroundDaemon;

        # Builds MSFT_NetFirewallProfile-like objects; Enabled is the raw GpoBoolean
        # (0 False, 1 True, 2 NotConfigured).
        function New-TestFirewallProfile()
        {
            param (
                [string]$Name = '',
                [int]$Enabled = 1
            );

            return [PSCustomObject]@{
                'Name'    = $Name;
                'Enabled' = [uint16]$Enabled;
            };
        }

        # Builds MSFT_NetFirewallRule-like objects with the raw CIM codes: Enabled 1 True /
        # 2 False, Direction 1 Inbound / 2 Outbound, Action 2 Allow / 3 AllowBypass /
        # 4 Block, PolicyStoreSourceType 1 Local / 2 GroupPolicy.
        function New-TestFirewallRule()
        {
            param (
                [string]$Name        = '',
                [string]$DisplayName = '',
                [int]$Enabled        = 1,
                [int]$Direction      = 1,
                [int]$Action         = 2,
                [int]$Source         = 1
            );

            return [PSCustomObject]@{
                'InstanceID'            = $Name;
                'DisplayName'           = $DisplayName;
                'Enabled'               = [uint16]$Enabled;
                'Direction'             = [uint16]$Direction;
                'Action'                = [uint16]$Action;
                'PolicyStoreSourceType' = [uint16]$Source;
            };
        }

        # Runs the plugin inside the module scope with Get-IcingaWindowsInformation
        # shadowed by a function. For MSFT_NetFirewallProfile, StubData answers the
        # ActiveStore query and PolicyData the RSOP query; RuleData answers the
        # MSFT_NetFirewallRule ActiveStore query. Any other class or policy store is
        # answered with an IcingaError, so the tests also prove which stores the
        # plugin reads. QueriedClasses records every class the plugin asked for.
        function Invoke-TestFirewallCheck()
        {
            param (
                [array]$StubData      = @(),
                [array]$PolicyData    = @(),
                [array]$RuleData      = @(),
                [hashtable]$Arguments = @{ },
                [switch]$Fail         = $false,
                [switch]$PolicyFail   = $false,
                [switch]$RuleFail     = $false
            );

            $script:QueriedClasses = [System.Collections.ArrayList]::new();

            return (& $script:IcingaModule {
                param ($StubData, $PolicyData, $RuleData, $Arguments, $Fail, $PolicyFail, $RuleFail, $QueriedClasses);

                function Get-IcingaWindowsInformation()
                {
                    param (
                        [string]$ClassName          = '',
                        [string]$Namespace          = '',
                        [string]$Filter             = '',
                        [array]$Property            = @(),
                        [hashtable]$OperationOption = @{ }
                    );

                    [string]$Store = [string]$OperationOption['PolicyStore'];
                    $ErrorType     = 'IcingaError' -as [type];

                    [void]$QueriedClasses.Add([string]::Format('{0}@{1}', $ClassName, $Store));

                    if ($ClassName -eq 'MSFT_NetFirewallRule' -and $Store -eq 'ActiveStore' -and -not $RuleFail) {
                        return ,@($RuleData);
                    }

                    if ($ClassName -eq 'MSFT_NetFirewallProfile' -and $Store -eq 'ActiveStore' -and -not $Fail) {
                        return ,@($StubData);
                    }

                    if ($ClassName -eq 'MSFT_NetFirewallProfile' -and $Store -eq 'RSOP' -and -not $PolicyFail) {
                        return ,@($PolicyData);
                    }

                    return $ErrorType::new('WindowsInformationAccessDenied', ([string]::Format('Access is denied for {0} in policy store "{1}"', $ClassName, $Store)), @{ });
                }

                Invoke-IcingaCheckFirewall @Arguments;
            } $StubData $PolicyData $RuleData $Arguments $Fail $PolicyFail $RuleFail $script:QueriedClasses);
        }

        # Deliberately unsorted to prove the plugin orders the profiles by name.
        $script:AllEnabled = @(
            (New-TestFirewallProfile -Name 'Public'),
            (New-TestFirewallProfile -Name 'Domain'),
            (New-TestFirewallProfile -Name 'Private')
        );

        # Deliberately unsorted; 'Core Networking - DNS' exists inbound and outbound
        # with the same display name, like on a real host.
        $script:Rules      = @(
            (New-TestFirewallRule -Name 'IFW-Api-In-TCP' -DisplayName 'Icinga for Windows API'),
            (New-TestFirewallRule -Name 'CoreNet-DNS-Out-UDP' -DisplayName 'Core Networking - DNS' -Direction 2),
            (New-TestFirewallRule -Name 'CoreNet-DNS-In-UDP' -DisplayName 'Core Networking - DNS'),
            (New-TestFirewallRule -Name 'FPS-SMB-In-TCP' -DisplayName 'File and Printer Sharing (SMB-In)' -Enabled 2 -Action 4),
            (New-TestFirewallRule -Name 'GPO-RDP-In-TCP' -DisplayName 'Remote Desktop (GPO)' -Action 3 -Source 2)
        );
    }

    AfterAll {
        $Global:IcingaForWindows.Protected.IsBackgroundDaemon = $script:OriginalDaemonFlag;
    }

    BeforeEach {
        $Global:IcingaForWindows.Protected.IsBackgroundDaemon = $true;
    }

    Context 'Expected profile state' {
        It 'returns OK and writes sorted perfdata when all profiles are enabled as expected' {
            Invoke-TestFirewallCheck -StubData $script:AllEnabled -Arguments @{ 'Enabled' = $true; 'Verbosity' = 2; } | Should -Be 0;

            $Result       = $Global:IcingaForWindows.Private.Icinga.CheckResult;
            [array]$Lines = $Result.Output -split "`n";
            $Lines[0] | Should -Be '[OK] Firewall: 3 Ok';
            $Lines[1] | Should -Be "\_ [OK] Firewall Profile Domain: 'Enabled' is ok";
            $Lines[2] | Should -Be "\_ [OK] Firewall Profile Private: 'Enabled' is ok";
            $Lines[3] | Should -Be "\_ [OK] Firewall Profile Public: 'Enabled' is ok";

            $Result.PerformanceData | Should -Be @(
                'domain::ifw_firewall::enabled=1;;1;;',
                'private::ifw_firewall::enabled=1;;1;;',
                'public::ifw_firewall::enabled=1;;1;;'
            );
        }

        It 'expects disabled profiles without Enabled, like the legacy plugin' {
            Invoke-TestFirewallCheck -StubData $script:AllEnabled | Should -Be 2;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.Output | Should -Match ([regex]::Escape("[CRITICAL] Firewall Profile Domain: 'Enabled' does not equal pattern 'Disabled'"));

            $Disabled = @( (New-TestFirewallProfile -Name 'Domain' -Enabled 0) );
            Invoke-TestFirewallCheck -StubData $Disabled | Should -Be 0;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.PerformanceData | Should -Be @( 'domain::ifw_firewall::enabled=0;;0;;' );
        }

        It 'raises CRITICAL for a disabled profile when Enabled is set' {
            $Mixed = @( (New-TestFirewallProfile -Name 'Domain'), (New-TestFirewallProfile -Name 'Public' -Enabled 0) );

            Invoke-TestFirewallCheck -StubData $Mixed -Arguments @{ 'Enabled' = $true; } | Should -Be 2;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.Output | Should -Match ([regex]::Escape("[CRITICAL] Firewall Profile Public: 'Disabled' does not equal pattern 'Enabled'"));
        }

        It 'never accepts NotConfigured, regardless of Enabled' {
            $NotConfigured = @( (New-TestFirewallProfile -Name 'Domain' -Enabled 2) );

            Invoke-TestFirewallCheck -StubData $NotConfigured -Arguments @{ 'Enabled' = $true; } | Should -Be 2;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.Output | Should -Match ([regex]::Escape("'NotConfigured' does not equal pattern 'Enabled'"));

            Invoke-TestFirewallCheck -StubData $NotConfigured | Should -Be 2;
        }
    }

    Context 'Profile selection' {
        It 'checks only the given profiles and accepts the legacy Profile alias and wildcards' {
            Invoke-TestFirewallCheck -StubData $script:AllEnabled -Arguments @{ 'FirewallProfile' = @( 'Domain' ); 'Enabled' = $true; } | Should -Be 0;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.PerformanceData | Should -Be @( 'domain::ifw_firewall::enabled=1;;1;;' );

            Invoke-TestFirewallCheck -StubData $script:AllEnabled -Arguments @{ 'Profile' = @( 'P*' ); 'Enabled' = $true; } | Should -Be 0;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.PerformanceData | Should -Be @(
                'private::ifw_firewall::enabled=1;;1;;',
                'public::ifw_firewall::enabled=1;;1;;'
            );

            Invoke-TestFirewallCheck -StubData $script:AllEnabled -Arguments @{ 'FirewallProfile' = @( 'domain' ); 'Enabled' = $true; } | Should -Be 0;
        }

        It 'reports a given profile that does not exist as UNKNOWN' {
            Invoke-TestFirewallCheck -StubData $script:AllEnabled -Arguments @{ 'FirewallProfile' = @( 'Domain', 'Foo' ); 'Enabled' = $true; } | Should -Be 3;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.Output | Should -Match ([regex]::Escape('[UNKNOWN] Firewall Profile Foo: Firewall profile not found'));
        }

        It 'returns UNKNOWN when the host reports no firewall profile' {
            Invoke-TestFirewallCheck -StubData @() -Arguments @{ 'Enabled' = $true; } | Should -Be 3;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.Output | Should -Be '[UNKNOWN] Firewall: No firewall profile matches the given filter';
        }
    }

    Context 'Errors and perfdata switches' {
        It 'suppresses all performance data with NoPerfData' {
            Invoke-TestFirewallCheck -StubData $script:AllEnabled -Arguments @{ 'Enabled' = $true; 'NoPerfData' = $true; } | Should -Be 0;
            @($Global:IcingaForWindows.Private.Icinga.CheckResult.PerformanceData).Count | Should -Be 0;
        }

        It 'returns UNKNOWN when the firewall profile query fails' {
            Invoke-TestFirewallCheck -Fail -Arguments @{ 'Enabled' = $true; } | Should -Be 3;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.Output | Should -Be '[UNKNOWN] Firewall: Access is denied for MSFT_NetFirewallProfile in policy store "ActiveStore"';
        }
    }

    Context 'Group Policy' {
        It 'evaluates the effective ActiveStore state, also when it differs from the policy value' {
            # The RSOP value is only used for the marker; the ActiveStore decides the state.
            $Disabled = @( (New-TestFirewallProfile -Name 'Domain' -Enabled 0) );
            $Policy   = @( (New-TestFirewallProfile -Name 'Domain' -Enabled 1) );

            Invoke-TestFirewallCheck -StubData $Disabled -PolicyData $Policy -Arguments @{ 'Enabled' = $true; } | Should -Be 2;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.Output | Should -Match ([regex]::Escape("[CRITICAL] Firewall Profile Domain (Group Policy): 'Disabled' does not equal pattern 'Enabled'"));
        }

        It 'marks profiles set by Group Policy and keeps the perfdata labels' {
            $Policy = @(
                (New-TestFirewallProfile -Name 'Domain' -Enabled 1),
                (New-TestFirewallProfile -Name 'Public' -Enabled 2)
            );

            Invoke-TestFirewallCheck -StubData $script:AllEnabled -PolicyData $Policy -Arguments @{ 'Enabled' = $true; 'Verbosity' = 2; } | Should -Be 0;

            $Result       = $Global:IcingaForWindows.Private.Icinga.CheckResult;
            [array]$Lines = $Result.Output -split "`n";
            $Lines[1] | Should -Be "\_ [OK] Firewall Profile Domain (Group Policy): 'Enabled' is ok";
            $Lines[2] | Should -Be "\_ [OK] Firewall Profile Private: 'Enabled' is ok";
            $Lines[3] | Should -Be "\_ [OK] Firewall Profile Public: 'Enabled' is ok";

            $Result.PerformanceData | Should -Contain 'domain::ifw_firewall::enabled=1;;1;;';
        }

        It 'continues without the marker when the RSOP query fails' {
            Invoke-TestFirewallCheck -StubData $script:AllEnabled -PolicyFail -Arguments @{ 'Enabled' = $true; 'Verbosity' = 2; } | Should -Be 0;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.Output | Should -Not -Match 'Group Policy';
        }
    }

    Context 'Firewall rules' {
        It 'matches rules by name and display name with wildcards and checks no profile when only Rule is given' {
            Invoke-TestFirewallCheck -StubData $script:AllEnabled -RuleData $script:Rules -Arguments @{ 'Rule' = @( 'IFW-Api-In-TCP', 'Core Networking*' ); 'Verbosity' = 2; } | Should -Be 0;

            $Result       = $Global:IcingaForWindows.Private.Icinga.CheckResult;
            [array]$Lines = $Result.Output -split "`n";
            $Lines[0] | Should -Be '[OK] Firewall: 6 Ok';
            $Lines[1] | Should -Be '\_ [OK] Firewall Rule "Core Networking - DNS" (CoreNet-DNS-In-UDP, Inbound)';
            $Lines[2] | Should -Be "   \_ [OK] CoreNet-DNS-In-UDP State: 'Enabled' is ok";
            $Lines[3] | Should -Be "   \_ [OK] CoreNet-DNS-In-UDP Action: 'Allow' is ok";
            $Lines[4] | Should -Be '\_ [OK] Firewall Rule "Core Networking - DNS" (CoreNet-DNS-Out-UDP, Outbound)';
            $Lines[7] | Should -Be '\_ [OK] Firewall Rule "Icinga for Windows API" (IFW-Api-In-TCP, Inbound)';

            $Result.PerformanceData | Should -Be @(
                'corenetdnsinudp::ifw_firewall::enabled=1;;1;;',
                'corenetdnsoutudp::ifw_firewall::enabled=1;;1;;',
                'ifwapiintcp::ifw_firewall::enabled=1;;1;;'
            );

            $script:QueriedClasses | Should -Be @( 'MSFT_NetFirewallRule@ActiveStore' );
        }

        It 'narrows the match with RuleDirection' {
            Invoke-TestFirewallCheck -RuleData $script:Rules -Arguments @{ 'Rule' = @( 'Core Networking*' ); 'RuleDirection' = 'Outbound'; } | Should -Be 0;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.PerformanceData | Should -Be @( 'corenetdnsoutudp::ifw_firewall::enabled=1;;1;;' );

            # An outbound rule asked for with RuleDirection 'Inbound' counts as missing.
            Invoke-TestFirewallCheck -RuleData $script:Rules -Arguments @{ 'Rule' = @( 'CoreNet-DNS-Out-UDP' ); 'RuleDirection' = 'Inbound'; } | Should -Be 3;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.Output | Should -Match ([regex]::Escape('[UNKNOWN] Firewall Rule CoreNet-DNS-Out-UDP: Firewall rule not found'));
        }

        It 'raises CRITICAL for a disabled or blocking rule and names the rule in the summary' {
            Invoke-TestFirewallCheck -RuleData $script:Rules -Arguments @{ 'Rule' = @( 'FPS-SMB-In-TCP' ); } | Should -Be 2;

            $Output = $Global:IcingaForWindows.Private.Icinga.CheckResult.Output;
            $Output | Should -Match ([regex]::Escape('[CRITICAL] Firewall: 2 Critical [CRITICAL] FPS-SMB-In-TCP State, FPS-SMB-In-TCP Action'));
            $Output | Should -Match ([regex]::Escape("[CRITICAL] FPS-SMB-In-TCP State: 'Disabled' does not equal pattern 'Enabled'"));
            $Output | Should -Match ([regex]::Escape("[CRITICAL] FPS-SMB-In-TCP Action: 'Block' does not equal pattern 'Allow, AllowBypass'"));
            $Global:IcingaForWindows.Private.Icinga.CheckResult.PerformanceData | Should -Be @( 'fpssmbintcp::ifw_firewall::enabled=0;;1;;' );
        }

        It 'expects a blocking rule with RuleAction Block' {
            Invoke-TestFirewallCheck -RuleData $script:Rules -Arguments @{ 'Rule' = @( 'FPS-SMB-In-TCP' ); 'RuleAction' = 'Block'; 'Verbosity' = 2; } | Should -Be 2;

            $Output = $Global:IcingaForWindows.Private.Icinga.CheckResult.Output;
            $Output | Should -Match ([regex]::Escape("[OK] FPS-SMB-In-TCP Action: 'Block' is ok"));
            $Output | Should -Match ([regex]::Escape('[CRITICAL] Firewall: 1 Critical 1 Ok [CRITICAL] FPS-SMB-In-TCP State'));

            Invoke-TestFirewallCheck -RuleData $script:Rules -Arguments @{ 'Rule' = @( 'IFW-Api-In-TCP' ); 'RuleAction' = 'Block'; } | Should -Be 2;
        }

        It 'accepts AllowBypass as Allow and marks rules from Group Policy' {
            Invoke-TestFirewallCheck -RuleData $script:Rules -Arguments @{ 'Rule' = @( 'Remote Desktop*' ); 'Verbosity' = 2; } | Should -Be 0;

            $Output = $Global:IcingaForWindows.Private.Icinga.CheckResult.Output;
            $Output | Should -Match ([regex]::Escape('\_ [OK] Firewall Rule "Remote Desktop (GPO)" (GPO-RDP-In-TCP, Inbound) (Group Policy)'));
            $Output | Should -Match ([regex]::Escape("[OK] GPO-RDP-In-TCP Action: 'AllowBypass' is ok"));
        }

        It 'checks profiles and rules together when both are given' {
            Invoke-TestFirewallCheck -StubData $script:AllEnabled -RuleData $script:Rules -Arguments @{ 'FirewallProfile' = @( 'Domain' ); 'Enabled' = $true; 'Rule' = @( 'IFW-Api-In-TCP' ); } | Should -Be 0;

            $Global:IcingaForWindows.Private.Icinga.CheckResult.PerformanceData | Should -Be @(
                'domain::ifw_firewall::enabled=1;;1;;',
                'ifwapiintcp::ifw_firewall::enabled=1;;1;;'
            );
            $script:QueriedClasses | Should -Contain 'MSFT_NetFirewallProfile@ActiveStore';
            $script:QueriedClasses | Should -Contain 'MSFT_NetFirewallRule@ActiveStore';
        }

        It 'does not query any rule without Rule' {
            Invoke-TestFirewallCheck -StubData $script:AllEnabled -RuleData $script:Rules -Arguments @{ 'Enabled' = $true; } | Should -Be 0;
            $script:QueriedClasses | Should -Not -Contain 'MSFT_NetFirewallRule@ActiveStore';
        }

        It 'returns UNKNOWN when the rule query fails' {
            Invoke-TestFirewallCheck -RuleFail -Arguments @{ 'Rule' = @( 'IFW-Api-In-TCP' ); } | Should -Be 3;
            $Global:IcingaForWindows.Private.Icinga.CheckResult.Output | Should -Be '[UNKNOWN] Firewall: Access is denied for MSFT_NetFirewallRule in policy store "ActiveStore"';
        }
    }
}
