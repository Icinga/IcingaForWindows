<#
.SYNOPSIS
Check the Windows Firewall profiles and firewall rules against their expected state

.DESCRIPTION
Builds a single IcingaPlugin container named 'Firewall' with one child check per
firewall profile and, when Rule is given, one child container per matching
firewall rule.

Profiles: queries the MSFT_NetFirewallProfile CIM class (namespace
root/StandardCimv2). Every selected profile (Domain, Private, Public) becomes a
check named 'Firewall Profile <name>' that compares the profile state with the
expected state and turns CRITICAL on a mismatch. With Enabled set every profile
must be enabled, without it every profile must be disabled. FirewallProfile
(aliased to Profile) selects the profiles, wildcards allowed; without it all
profiles of the host are checked, unless only Rule is given. Every given profile
name without a match on the host is reported as UNKNOWN.

Rules: queries the MSFT_NetFirewallRule CIM class once. Rule selects rules by
their internal name (for example 'FPS-SpoolSvc-In-TCP-NoScope', identical in
every Windows language) or their localized display name, wildcards allowed.
RuleDirection narrows the match to inbound or outbound rules. Every matching
rule becomes a container 'Firewall Rule "<display name>" (<name>, <direction>)'
with a '<name> State' check (the rule must be enabled) and a '<name> Action'
check (the rule must allow traffic, or block it with RuleAction 'Block';
AllowBypass counts as Allow). A pattern that matches no rule is reported as UNKNOWN. Reading all rules
takes about one to three seconds on a host with several hundred rules, so the
rule query only runs when Rule is given.

Both queries read the ActiveStore policy store, which holds the effective state
merged from the local settings and every applied Group Policy. A second query
against the RSOP store finds the profiles whose state a Group Policy sets; rules
carry their origin themselves. Profiles and rules that come from a Group Policy
get ' (Group Policy)' appended to their check name, so the output shows that
they cannot be changed locally. If the RSOP query fails, the profile checks
continue without that marker.

The profile property is a GpoBoolean (0 False, 1 True, 2 NotConfigured): the
output shows 'Disabled', 'Enabled' or 'NotConfigured', and NotConfigured never
matches the expected state.

This plugin is Windows-only because it relies on the NetSecurity CIM classes.

.PARAMETER FirewallProfile
| Name            | Type         | Description                                                                         | Default |
|-----------------|--------------|-------------------------------------------------------------------------------------|---------|
| FirewallProfile | System.Array | Profiles to check (Domain, Private, Public), wildcards allowed. Empty checks all.   | @()     |

.PARAMETER Enabled
| Name    | Type                                         | Description                                                           | Default |
|---------|----------------------------------------------|-----------------------------------------------------------------------|---------|
| Enabled | System.Management.Automation.SwitchParameter | Expect the profiles to be enabled; without it they must be disabled.  | False   |

.PARAMETER Rule
| Name | Type         | Description                                                                      | Default |
|------|--------------|----------------------------------------------------------------------------------|---------|
| Rule | System.Array | Firewall rules to check by name or display name, wildcards allowed. Empty: none. | @()     |

.PARAMETER RuleDirection
| Name          | Type          | Description                                                   | Default |
|---------------|---------------|---------------------------------------------------------------|---------|
| RuleDirection | System.String | Only match 'Inbound' or 'Outbound' rules; empty matches both. |         |

.PARAMETER RuleAction
| Name       | Type          | Description                                               | Default |
|------------|---------------|-----------------------------------------------------------|---------|
| RuleAction | System.String | Expected action of the matched rules: 'Allow' or 'Block'. | Allow   |

.PARAMETER Verbosity
| Name      | Type         | Description                                                                         | Default |
|-----------|--------------|-------------------------------------------------------------------------------------|---------|
| Verbosity | System.Int32 | Output detail: 0 problems only, 1 plus affected siblings, 2 all, 3 all plus config. | 0       |

.PARAMETER NoPerfData
| Name       | Type                                         | Description                           | Default |
|------------|----------------------------------------------|---------------------------------------|---------|
| NoPerfData | System.Management.Automation.SwitchParameter | Suppress the performance data output. | False   |

.OUTPUTS
System.Int32 -- The Icinga plugin exit code (0 OK, 1 WARNING, 2 CRITICAL, 3 UNKNOWN).

.EXAMPLE
PS> Invoke-IcingaCheckFirewall -Enabled

Goes critical when any firewall profile of the host is not enabled.

.EXAMPLE
PS> Invoke-IcingaCheckFirewall -FirewallProfile 'Domain', 'Private' -Enabled -Verbosity 2

Expects the Domain and Private profiles to be enabled and lists both in the
output.

.EXAMPLE
PS> Invoke-IcingaCheckFirewall -Rule 'Icinga for Windows*' -RuleDirection 'Inbound'

Expects every inbound rule whose display name starts with 'Icinga for Windows'
to exist, be enabled and allow traffic. No profile is checked.

.EXAMPLE
PS> Invoke-IcingaCheckFirewall -Enabled -Rule 'FPS-SMB-In-TCP' -RuleAction 'Block'

Expects all profiles to be enabled and the inbound SMB rule to block traffic.

.NOTES
Windows-only. Reads the MSFT_NetFirewallProfile and MSFT_NetFirewallRule CIM
classes through Get-IcingaWindowsInformation with the PolicyStore options
'ActiveStore' and 'RSOP'; standard users can read both. A failed ActiveStore
query is reported as UNKNOWN with its reason. Perfdata labels are
'<profile>::ifw_firewall::enabled' with the raw GpoBoolean value (0, 1 or 2) and
'<rule name>::ifw_firewall::enabled' with 1 for an enabled and 0 for a disabled
rule. The integer exit code is the return value; an Icinga command wrapper is
expected to exit with it.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Invoke-IcingaCheckFirewall()
{
    param (
        [Alias('Profile')]
        [array]$FirewallProfile = @(),
        [switch]$Enabled        = $false,
        [array]$Rule            = @(),
        [ValidateSet('', 'Inbound', 'Outbound')]
        [string]$RuleDirection  = '',
        [ValidateSet('Allow', 'Block')]
        [string]$RuleAction     = 'Allow',
        [int]$Verbosity         = 0,
        [switch]$NoPerfData     = $false
    );

    $CheckPackage            = New-IcingaPlugin 'Firewall';
    $CheckPackage.Verbose    = $Verbosity;
    $CheckPackage.NoPerfData = $NoPerfData;

    # Only Rule given means a rule check; the profiles are checked when they are asked
    # for explicitly or when no rule is given at all.
    [bool]$CheckProfiles     = ($Rule.Count -eq 0 -or $FirewallProfile.Count -ne 0);

    if ($CheckProfiles) {
        # MSFT_NetFirewallProfile.Enabled is a GpoBoolean: 0 False, 1 True, 2 NotConfigured.
        [hashtable]$StateText = @{
            0 = 'Disabled';
            1 = 'Enabled';
            2 = 'NotConfigured';
        };
        [int]$ExpectedState   = [int][bool]$Enabled;

        # The ActiveStore holds the effective state, merged from the local settings and
        # every applied Group Policy; the local PersistentStore alone misses GPO values.
        $Profiles             = Get-IcingaWindowsInformation -ClassName 'MSFT_NetFirewallProfile' -Namespace 'root/StandardCimv2' -Property 'Name', 'Enabled' -OperationOption @{ 'PolicyStore' = 'ActiveStore'; };

        if (Test-IcingaError -InputObject $Profiles) {
            return $CheckPackage.SetError($Profiles).Compile();
        }

        # The RSOP store only contains values set by Group Policy. It only marks the
        # output, so a failed query is logged by Get-IcingaWindowsInformation and the
        # check continues without the marker.
        $PolicyProfiles           = Get-IcingaWindowsInformation -ClassName 'MSFT_NetFirewallProfile' -Namespace 'root/StandardCimv2' -Property 'Name', 'Enabled' -OperationOption @{ 'PolicyStore' = 'RSOP'; };
        [hashtable]$PolicyManaged = @{ };

        if ((Test-IcingaError -InputObject $PolicyProfiles) -eq $false) {
            foreach ($PolicyEntry in $PolicyProfiles) {
                # GpoBoolean 2 (NotConfigured) means the policy leaves the profile state to the host.
                if ([int]$PolicyEntry.Enabled -ne 2) {
                    $PolicyManaged[[string]$PolicyEntry.Name] = $true;
                }
            }
        }

        [array]$KnownProfiles = @();

        foreach ($ProfileEntry in (ConvertTo-IcingaSortedArray -InputObject $Profiles -Property 'Name')) {
            [string]$ProfileName = $ProfileEntry.Name;
            $KnownProfiles      += $ProfileName;

            if ($FirewallProfile.Count -ne 0 -and (Test-IcingaArrayFilter -InputObject $ProfileName -Include $FirewallProfile) -eq $false) {
                continue;
            }

            [string]$CheckName = [string]::Format('Firewall Profile {0}', $ProfileName);

            # Tells the admin that the state is enforced centrally and cannot be changed locally.
            if ($PolicyManaged.ContainsKey($ProfileName)) {
                $CheckName = [string]::Format('{0} (Group Policy)', $CheckName);
            }

            $CheckPackage.AddCheck(
                (New-IcingaPlugin $CheckName ([int]$ProfileEntry.Enabled)).
                    Translate($StateText).
                    MetricIndex($ProfileName).
                    MetricLabel('enabled').
                    Critical($ExpectedState).
                    CheckNotEqual()
            ).Commit();
        }

        $CheckPackage.AddMissingChecks($FirewallProfile, $KnownProfiles, 'Firewall Profile {0}', 'Firewall profile not found', 'Unknown').Commit();
    }

    if ($Rule.Count -ne 0) {
        # MSFT_NetFirewallRule: Enabled 1 True / 2 False, Direction 1 Inbound / 2 Outbound,
        # Action 2 Allow / 3 AllowBypass / 4 Block, PolicyStoreSourceType 2 GroupPolicy.
        [hashtable]$DirectionCode = @{
            'Inbound'  = 1;
            'Outbound' = 2;
        };
        [hashtable]$DirectionText = @{
            1 = 'Inbound';
            2 = 'Outbound';
        };
        [hashtable]$ActionText    = @{
            2 = 'Allow';
            3 = 'AllowBypass';
            4 = 'Block';
        };
        [array]$ExpectedActions   = @( 2, 3 );
        [int]$DirectionFilter     = 0;

        if ($RuleAction -eq 'Block') {
            $ExpectedActions = @( 4 );
        }

        if ([string]::IsNullOrEmpty($RuleDirection) -eq $false) {
            $DirectionFilter = $DirectionCode[$RuleDirection];
        }

        $Rules = Get-IcingaWindowsInformation -ClassName 'MSFT_NetFirewallRule' -Namespace 'root/StandardCimv2' -Property 'InstanceID', 'DisplayName', 'Enabled', 'Direction', 'Action', 'PolicyStoreSourceType' -OperationOption @{ 'PolicyStore' = 'ActiveStore'; };

        if (Test-IcingaError -InputObject $Rules) {
            return $CheckPackage.SetError($Rules).Compile();
        }

        [array]$KnownRules = @();

        foreach ($RuleEntry in (ConvertTo-IcingaSortedArray -InputObject $Rules -Property 'DisplayName', 'InstanceID')) {
            [string]$RuleName    = $RuleEntry.InstanceID;
            [string]$DisplayName = $RuleEntry.DisplayName;
            [int]$Direction      = [int]$RuleEntry.Direction;

            if ($DirectionFilter -ne 0 -and $Direction -ne $DirectionFilter) {
                continue;
            }

            $KnownRules += $RuleName;
            $KnownRules += $DisplayName;

            if ((Test-IcingaArrayFilter -InputObject $RuleName -Include $Rule) -eq $false -and (Test-IcingaArrayFilter -InputObject $DisplayName -Include $Rule) -eq $false) {
                continue;
            }

            # Display names repeat (TCP/UDP, inbound/outbound variants), so the unique
            # rule name and the direction are part of the check name.
            [string]$RuleCheckName = [string]::Format('Firewall Rule "{0}" ({1}, {2})', $DisplayName, $RuleName, $DirectionText[$Direction]);

            if ([int]$RuleEntry.PolicyStoreSourceType -eq 2) {
                $RuleCheckName = [string]::Format('{0} (Group Policy)', $RuleCheckName);
            }

            $RulePackage = New-IcingaPlugin $RuleCheckName;

            # The summary header lists failing leaf checks by name only, so the leaves
            # carry the rule name to stay identifiable there.
            $RulePackage.AddCheck(
                (New-IcingaPlugin ([string]::Format('{0} State', $RuleName)) ([int]([int]$RuleEntry.Enabled -eq 1))).
                    Translate(@{ 0 = 'Disabled'; 1 = 'Enabled'; }).
                    MetricIndex($RuleName).
                    MetricLabel('enabled').
                    Critical(1).
                    CheckNotEqual()
            ).Commit();

            $RulePackage.AddCheck(
                (New-IcingaPlugin ([string]::Format('{0} Action', $RuleName)) ([int]$RuleEntry.Action)).
                    Translate($ActionText).
                    SetNoPerfData().
                    Critical($ExpectedActions).
                    CheckNotIn()
            ).Commit();

            $CheckPackage.AddCheck($RulePackage).Commit();
        }

        $CheckPackage.AddMissingChecks($Rule, $KnownRules, 'Firewall Rule {0}', 'Firewall rule not found', 'Unknown').Commit();
    }

    if ($CheckPackage.HasChecks() -eq $false) {
        return $CheckPackage.SetError('No firewall profile matches the given filter').Compile();
    }

    return $CheckPackage.Compile();
}
