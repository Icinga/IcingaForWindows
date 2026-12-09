<#
.SYNOPSIS
Restrict the Icinga for Windows ProgramData tree to SYSTEM and administrators

.DESCRIPTION
Protect-ModuleDirectory hardens the Icinga for Windows ProgramData root
($env:ProgramData\IcingaForWindows) against local privilege escalation.

By default, C:\ProgramData grants BUILTIN\Users the right to create files and
folders in every subdirectory, which is inherited by the Icinga for Windows
tree. Any local user could therefore place an executable into the Binaries
directory, replace ca.crt or alter configuration files which are later
consumed by the Icinga for Windows service account.

The function performs the following steps:

1. Creates the root directory if it does not exist yet.
2. Replaces the root DACL with a protected (non-inherited) DACL granting
   FullControl only to LocalSystem, BUILTIN\Administrators and the executing
   account, inherited by all child folders and files. BUILTIN\Users and
   CREATOR OWNER lose all access. The owner is set to BUILTIN\Administrators.
3. Walks the existing tree without following links. Reparse points (symbolic
   links, junctions) are removed (the link only, never its target) because
   they could redirect the agent outside the protected tree. Every other item
   gets BUILTIN\Administrators as owner, loses all explicit ACEs and inherits
   the protected root DACL, so files planted earlier by unprivileged users
   cannot be modified by them anymore.

On non-Windows hosts the function does nothing and returns
ModuleDirectoryProtectSkipped.

.PARAMETER Path
| Name | Type          | Description                                                  | Default                             |
|------|---------------|--------------------------------------------------------------|-------------------------------------|
| Path | System.String | Root directory to protect. Defaults to the ProgramData root. | $env:ProgramData\IcingaForWindows   |

.OUTPUTS
System.Int32 -- ModuleDirectoryProtected (60) on success,
ModuleDirectoryProtectFailed (61) if the root or any child item could not be
secured, or ModuleDirectoryProtectSkipped (62) on non-Windows hosts.

.EXAMPLE
PS> Protect-ModuleDirectory

Protects C:\ProgramData\IcingaForWindows and every item below it.

.NOTES
Requires an elevated session (administrator or LocalSystem) to change the owner
and DACL. Called by New-ModuleConfigEnvironment (installation) and
New-IcingaAgentEnvironment (every agent start). Never throws: failures are
reported via Write-FunctionReturnValue so the caller keeps running.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Protect-ModuleDirectory()
{
    param (
        [string]$Path = $null
    );

    $GlobalVariable = Get-GlobalRuntimeVariable;

    if ($GlobalVariable.Protected.OSType -ne 'Windows') {
        return (Write-FunctionReturnValue -ReturnValue 'ModuleDirectoryProtectSkipped' -Data @{ 'Path' = $Path; 'OSType' = $GlobalVariable.Protected.OSType; });
    }

    if ([string]::IsNullOrEmpty($Path)) {
        # Resolve like Get-ModuleConfigDirectory and Get-ModuleBinaryDirectory do
        $Path = Join-Path -Path $env:ProgramData -ChildPath (Get-ModuleProjectName);
    }

    [System.Security.Principal.SecurityIdentifier]$SystemSid  = New-Object System.Security.Principal.SecurityIdentifier -ArgumentList ([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null);
    [System.Security.Principal.SecurityIdentifier]$AdminSid   = New-Object System.Security.Principal.SecurityIdentifier -ArgumentList ([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null);
    [System.Security.Principal.SecurityIdentifier]$CurrentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User;
    [array]$FailedItems                                       = @();

    # 1. + 2. Create the root and apply the protected DACL
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
            New-Item -Path $Path -ItemType Directory -Force -ErrorAction Stop | Out-Null;
        }

        $RootAcl = New-Object System.Security.AccessControl.DirectorySecurity;
        # Disable inheritance from C:\ProgramData and do not copy the inherited (Users: create files) ACEs
        $RootAcl.SetAccessRuleProtection($true, $false);
        $RootAcl.SetOwner($AdminSid);

        foreach ($Sid in @($SystemSid, $AdminSid, $CurrentSid)) {
            $RootAcl.AddAccessRule(
                (New-Object System.Security.AccessControl.FileSystemAccessRule -ArgumentList @(
                    $Sid,
                    [System.Security.AccessControl.FileSystemRights]::FullControl,
                    ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit),
                    [System.Security.AccessControl.PropagationFlags]::None,
                    [System.Security.AccessControl.AccessControlType]::Allow
                ))
            );
        }

        Set-Acl -LiteralPath $Path -AclObject $RootAcl -ErrorAction Stop;
    } catch {
        return (Write-FunctionReturnValue -ReturnValue 'ModuleDirectoryProtectFailed' -Data @{ 'Path' = $Path; 'ExceptionMessage' = $_.Exception.Message; });
    }

    # 3. Reset every existing child item. Iterative walk which never descends into reparse points.
    $PendingDirectories = New-Object System.Collections.Generic.Stack[string];
    $PendingDirectories.Push($Path);

    while ($PendingDirectories.Count -gt 0) {
        [string]$CurrentDirectory = $PendingDirectories.Pop();
        [array]$ChildItems        = @();

        try {
            $ChildItems = @((New-Object System.IO.DirectoryInfo -ArgumentList $CurrentDirectory).GetFileSystemInfos());
        } catch {
            $FailedItems += $CurrentDirectory;
            continue;
        }

        foreach ($ChildItem in $ChildItems) {
            [bool]$IsDirectory    = (($ChildItem.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0);
            [bool]$IsReparsePoint = (($ChildItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0);

            try {
                if ($IsReparsePoint) {
                    # Directory.Delete(path, $false) / File.Delete remove the link itself and never touch the target
                    if ($IsDirectory) {
                        [System.IO.Directory]::Delete($ChildItem.FullName, $false);
                    } else {
                        [System.IO.File]::Delete($ChildItem.FullName);
                    }
                    Write-FunctionReturnValue -ReturnValue 'ModuleDirectoryReparsePointRemoved' -Data @{ 'Path' = $ChildItem.FullName; } | Out-Null;
                    continue;
                }

                $ItemAcl = Get-Acl -LiteralPath $ChildItem.FullName -ErrorAction Stop;
                $ItemAcl.SetAccessRuleProtection($false, $false);
                $ItemAcl.SetOwner($AdminSid);

                foreach ($ExplicitRule in @($ItemAcl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]))) {
                    [void]$ItemAcl.RemoveAccessRuleSpecific($ExplicitRule);
                }

                Set-Acl -LiteralPath $ChildItem.FullName -AclObject $ItemAcl -ErrorAction Stop;

                if ($IsDirectory) {
                    $PendingDirectories.Push($ChildItem.FullName);
                }
            } catch {
                $FailedItems += $ChildItem.FullName;
            } finally {
                $ItemAcl = $null;
            }
        }
    }

    if ($FailedItems.Count -gt 0) {
        return (Write-FunctionReturnValue -ReturnValue 'ModuleDirectoryProtectFailed' -Data @{ 'Path' = $Path; 'FailedItems' = ($FailedItems -join ', '); });
    }

    return (Write-FunctionReturnValue -ReturnValue 'ModuleDirectoryProtected' -Data @{ 'Path' = $Path; 'Owner' = $AdminSid.Value; 'AllowedSids' = ((@($SystemSid, $AdminSid, $CurrentSid) | ForEach-Object { $_.Value; }) -join ', '); });
}
