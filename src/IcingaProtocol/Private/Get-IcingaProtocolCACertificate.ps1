<#
.SYNOPSIS
Load the pinned Icinga CA certificate used to authenticate Icinga peers

.DESCRIPTION
Get-IcingaProtocolCACertificate loads the Icinga CA certificate from
ca.crt inside Get-ModuleCertificateDirectory. Import-IcingaCertAuthority writes
this file on every operating system. The returned certificate is the trust
anchor for mutual TLS authentication of the Icinga Protocol: every peer
connecting to the listener and every parent endpoint the connector dials must
present a certificate signed by exactly this CA.

When the file is missing or cannot be parsed the function returns $null, and
callers must reject the connection (fail closed).

.OUTPUTS
System.Security.Cryptography.X509Certificates.X509Certificate2 -- The loaded
CA certificate, or $null when ca.crt is missing (IcingaCACertificateNotFound
50026) or invalid (IcingaCACertificateLoadFailed 50027). The caller owns the
returned object and must dispose it.

.EXAMPLE
PS> $IcingaCA = Get-IcingaProtocolCACertificate

Loads C:\ProgramData\IcingaForWindows\Certificates\ca.crt.

.NOTES
The Certificates directory is protected by Protect-ModuleDirectory, so only
LocalSystem and administrators can replace the trust anchor.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Get-IcingaProtocolCACertificate()
{
    [string]$CAPath = Join-Path -Path (Get-ModuleCertificateDirectory) -ChildPath 'ca.crt';

    if (-not (Test-Path -LiteralPath $CAPath -PathType Leaf)) {
        return (Write-FunctionReturnValue -ReturnValue 'IcingaCACertificateNotFound' -Data @{ 'Path' = $CAPath; } -OverrideReturn $null);
    }

    $CACertificate = $null;

    try {
        # Read the bytes ourselves: the X509Certificate2 constructor accepts both PEM (Base64) and DER content
        [byte[]]$CABytes = [System.IO.File]::ReadAllBytes($CAPath);
        # Ownership is transferred to the caller, which disposes the certificate after the TLS handshake
        # [IcingaIgnoreDisposeCheck]
        $CACertificate   = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, $CABytes);
    } catch {
        return (Write-FunctionReturnValue -ReturnValue 'IcingaCACertificateLoadFailed' -Data @{ 'Path' = $CAPath; 'ExceptionMessage' = $_.Exception.Message; } -OverrideReturn $null);
    }

    return (Write-FunctionReturnValue -ReturnValue 'IcingaCACertificateLoaded' -Data @{ 'Path' = $CAPath; 'Subject' = $CACertificate.Subject; 'Thumbprint' = $CACertificate.Thumbprint; } -OverrideReturn $CACertificate);
}
