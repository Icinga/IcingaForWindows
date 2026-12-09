<#
.SYNOPSIS
Load the Icinga CA certificate used to authenticate Icinga peers

.DESCRIPTION
Get-IcingaProtocolCACertificate loads the Icinga CA certificate which is the
trust anchor for mutual TLS authentication of the Icinga Protocol: every peer
connecting to the listener and every parent endpoint the connector dials must
present a certificate signed by exactly this CA.

1. Windows: the primary source is the certificate store Cert:\LocalMachine\Root,
   into which Import-IcingaCertAuthority imports the CA. Icinga 2 always creates
   its CA with the subject CN=Icinga CA, so only certificates with exactly this
   subject are considered. When several match (for example after a CA renewal),
   a currently valid certificate is preferred, and among those the one with the
   latest NotBefore date.
2. Fallback on Windows and the only source on Linux and macOS: ca.crt inside
   Get-ModuleCertificateDirectory (PEM or DER, a leading UTF-8 byte order mark
   is ignored).

When no CA is found or it cannot be parsed the function returns $null, and
callers must reject the connection (fail closed).

.PARAMETER StoreName
| Name      | Type          | Description                                          | Default |
|-----------|---------------|------------------------------------------------------|---------|
| StoreName | System.String | Windows certificate store searched for the Icinga CA | 'Root'  |

.PARAMETER StoreLocation
| Name          | Type          | Description                                         | Default        |
|---------------|---------------|-----------------------------------------------------|----------------|
| StoreLocation | System.String | Location of the store (LocalMachine or CurrentUser) | 'LocalMachine' |

.OUTPUTS
System.Security.Cryptography.X509Certificates.X509Certificate2 -- A copy of the
CA certificate without private key, or $null when no CA was found
(IcingaCACertificateNotFound 50026) or ca.crt could not be parsed
(IcingaCACertificateLoadFailed 50027). The caller owns the returned object and
must dispose it.

.EXAMPLE
PS> $IcingaCA = Get-IcingaProtocolCACertificate

Loads the Icinga CA from Cert:\LocalMachine\Root on Windows (falling back to
ca.crt), or from ca.crt inside the certificate directory on Linux and macOS.

.NOTES
Called by Start-IcingaProtocolSocketReader for every connection, so a CA
imported or replaced with Import-IcingaCertAuthority takes effect without an
agent restart. StoreName and StoreLocation only apply on Windows and exist for
tests; the agent always uses the default LocalMachine Root store, which only
administrators can modify. An unreadable store is not fatal and falls back to
ca.crt.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Get-IcingaProtocolCACertificate()
{
    param (
        [string]$StoreName     = 'Root',
        [string]$StoreLocation = 'LocalMachine'
    );

    $GlobalVariable     = Get-GlobalRuntimeVariable;
    [string]$StorePath  = [string]::Format('Cert:\{0}\{1}', $StoreLocation, $StoreName);
    [string]$CAPath     = Join-Path -Path (Get-ModuleCertificateDirectory) -ChildPath 'ca.crt';
    [string]$StoreError = '';
    $CACertificate      = $null;

    # 1. Windows: the primary source is the certificate store Import-IcingaCertAuthority imports the CA into
    if ($GlobalVariable.Protected.OSType -eq 'Windows') {
        $Store               = $null;
        $StoreCertificates   = $null;
        $Selected            = $null;
        [bool]$SelectedValid = $false;
        [int]$CandidateCount = 0;
        [datetime]$Now       = [datetime]::Now;

        try {
            $Store             = New-Object System.Security.Cryptography.X509Certificates.X509Store -ArgumentList @(
                $StoreName,
                [System.Security.Cryptography.X509Certificates.StoreLocation]$StoreLocation
            );
            $Store.Open(
                [System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly -bor [System.Security.Cryptography.X509Certificates.OpenFlags]::OpenExistingOnly
            );
            $StoreCertificates = $Store.Certificates;

            foreach ($Certificate in $StoreCertificates) {
                # The Icinga 2 CA always carries the fixed subject CN=Icinga CA
                if (-not [string]::Equals($Certificate.Subject, 'CN=Icinga CA', [System.StringComparison]::OrdinalIgnoreCase)) {
                    continue;
                }

                $CandidateCount++;
                [bool]$IsValid = ($Certificate.NotBefore -le $Now -and $Certificate.NotAfter -ge $Now);

                # Prefer currently valid certificates, then the most recently issued one
                if ($null -eq $Selected -or ($IsValid -and -not $SelectedValid) -or ($IsValid -eq $SelectedValid -and $Certificate.NotBefore -gt $Selected.NotBefore)) {
                    $Selected      = $Certificate;
                    $SelectedValid = $IsValid;
                }
            }

            if ($null -ne $Selected) {
                # Hand out an independent copy without private key, so the store objects can be released here
                # [IcingaIgnoreDisposeCheck]
                $CACertificate = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, [byte[]]$Selected.RawData);
            }
        } catch {
            # An unreadable store is not fatal: fall back to ca.crt below
            $StoreError = $_.Exception.Message;
        } finally {
            if ($null -ne $StoreCertificates) {
                foreach ($Certificate in $StoreCertificates) {
                    $Certificate.Dispose();
                }
            }
            if ($null -ne $Store) {
                $Store.Close();
                $Store.Dispose();
            }
        }

        if ($null -ne $CACertificate) {
            return (Write-FunctionReturnValue -ReturnValue 'IcingaCACertificateLoaded' -Data @{ 'Path' = $StorePath; 'Subject' = $CACertificate.Subject; 'Thumbprint' = $CACertificate.Thumbprint; 'Candidates' = $CandidateCount; } -OverrideReturn $CACertificate);
        }
    }

    # 2. Fallback on Windows and the only source on Linux and macOS: ca.crt inside the certificate directory
    if (-not (Test-Path -LiteralPath $CAPath -PathType Leaf)) {
        [hashtable]$LogData = @{ 'Path' = $CAPath; };

        if ($GlobalVariable.Protected.OSType -eq 'Windows') {
            $LogData['Store']      = $StorePath;
            $LogData['StoreError'] = $StoreError;
        }

        return (Write-FunctionReturnValue -ReturnValue 'IcingaCACertificateNotFound' -Data $LogData -OverrideReturn $null);
    }

    try {
        # Read the bytes ourselves: the X509Certificate2 constructor accepts both PEM (Base64) and DER content
        [byte[]]$CABytes = [System.IO.File]::ReadAllBytes($CAPath);

        # Import-IcingaCertAuthority writes the PEM as UTF-8 with byte order mark, which is not part of the certificate
        if ($CABytes.Length -gt 3 -and $CABytes[0] -eq 0xEF -and $CABytes[1] -eq 0xBB -and $CABytes[2] -eq 0xBF) {
            $CABytes = $CABytes[3..($CABytes.Length - 1)];
        }

        # Ownership is transferred to the caller, which disposes the certificate after the TLS handshake
        # [IcingaIgnoreDisposeCheck]
        $CACertificate = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, $CABytes);
    } catch {
        return (Write-FunctionReturnValue -ReturnValue 'IcingaCACertificateLoadFailed' -Data @{ 'Path' = $CAPath; 'ExceptionMessage' = $_.Exception.Message; } -OverrideReturn $null);
    }

    return (Write-FunctionReturnValue -ReturnValue 'IcingaCACertificateLoaded' -Data @{ 'Path' = $CAPath; 'Subject' = $CACertificate.Subject; 'Thumbprint' = $CACertificate.Thumbprint; } -OverrideReturn $CACertificate);
}
