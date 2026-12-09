<#
.SYNOPSIS
Import the Icinga 2 CA certificate as trust anchor for Icinga Protocol peer authentication

.DESCRIPTION
Import-IcingaCertAuthority accepts an Icinga 2 CA certificate either as a
direct PEM string (-Certificate) or via a local file or HTTP/HTTPS URL (-Path).
The payload is parsed as X.509 certificate first, then written as ca.crt into
Get-ModuleCertificateDirectory on every operating system. This file is the
pinned trust anchor (Get-IcingaProtocolCACertificate) every Icinga Protocol
peer certificate is validated against. On Windows, the certificate is
additionally imported into Cert:\LocalMachine\Root (StoreName::Root,
StoreLocation::LocalMachine), skipping import if a certificate with the same
thumbprint already exists.

.PARAMETER Certificate
| Name        | Type          | Description                               | Default |
|-------------|---------------|-------------------------------------------|---------|
| Certificate | System.String | The PEM-formatted CA certificate payload. |         |

.PARAMETER Path
| Name | Type          | Description                                       | Default |
|------|---------------|---------------------------------------------------|---------|
| Path | System.String | Local file path or HTTP/HTTPS URL to the CA cert. |         |

.OUTPUTS
System.Object -- Returns nothing ($null) when the CA certificate is imported or
written to disk, or a standardized System.Int32 error code from
Write-FunctionReturnValue (50013 IcingaCAImportPathNotfound when a local -Path
does not exist, or 50014 IcingaCAContentIsEmpty when the certificate payload is
empty or whitespace).

.EXAMPLE
PS> Import-IcingaCertAuthority -Path 'C:\Temp\ca.crt'

Imports the Icinga 2 CA certificate from a local file as ca.crt trust anchor
(and additionally into Cert:\LocalMachine\Root on Windows).

.EXAMPLE
PS> Import-IcingaCertAuthority -Path 'https://icinga-master01.example.com/ca.crt'

Downloads and imports the Icinga 2 CA certificate from an HTTPS endpoint.

.NOTES
Requires administrative privileges on Windows to open Cert:\LocalMachine\Root
for read/write access.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Import-IcingaCertAuthority()
{
    param (
        [string]$Certificate,
        [string]$Path
    );

    # Resolve certificate content if a path was provided
    if (-not [string]::IsNullOrEmpty($Path)) {
        if ($Path -match '^https?://') {
            # Download from web path
            $Certificate = (Invoke-RestMethod -Uri $Path -UseBasicParsing).ToString();
        } else {
            # Read from local file
            if (-not (Test-Path -Path $Path)) {
                return (Write-FunctionReturnValue -ReturnValue 'IcingaCAImportPathNotfound' -Data @{ 'Path' = $Path; });
            }
            $Certificate = Get-Content -Path $Path -Raw;
        }
    }

    if ([string]::IsNullOrWhiteSpace($Certificate)) {
        return (Write-FunctionReturnValue -ReturnValue 'IcingaCAContentIsEmpty');
    }

    # Parse the payload first, so an invalid certificate never replaces a working trust anchor
    $CertBytes = [System.Text.Encoding]::ASCII.GetBytes($Certificate.Trim());
    $CertObj   = [System.Security.Cryptography.X509Certificates.X509Certificate2]::New($CertBytes);

    # Persist ca.crt on every OS: it is the pinned trust anchor for Icinga Protocol peer authentication
    # (Get-IcingaProtocolCACertificate). Written as plain ASCII PEM without byte order mark.
    $CertPath  = Join-Path -Path (Get-ModuleCertificateDirectory) -ChildPath 'ca.crt';

    [void](New-Item -ItemType File -Path $CertPath -Force);
    [System.IO.File]::WriteAllText($CertPath, ([string]::Format('{0}{1}', $Certificate.Trim(), "`n")), [System.Text.Encoding]::ASCII);

    Write-LoggingEntry -Level 'Info' -Message 'Saving Icinga CA to disk.' -Data @{ 'Path' = $CertPath; 'Thumbprint' = $CertObj.Thumbprint; };

    if ($Global:IcingaForWindows.Protected.OSType -eq 'Windows') {
        # On Windows, additionally import into the LocalMachine Root store
        $Store  = [System.Security.Cryptography.X509Certificates.X509Store]::New(
            [System.Security.Cryptography.X509Certificates.StoreName]::Root,
            [System.Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine
        );
        $Store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite);

        # Only add if it's not already in the store
        $Exists = $false;
        foreach ($Existing in $Store.Certificates) {
            if ($Existing.Thumbprint -eq $CertObj.Thumbprint) {
                $Exists = $true;
                break;
            }
        }

        if (-not $Exists) {
            Write-LoggingEntry -Level 'Info' -Message 'Icinga CA does not exist in store, importing now.'
            $Store.Add($CertObj);
        }

        $Store.Close();
        $Store.Dispose();
    }

    $CertObj.Dispose();
}
