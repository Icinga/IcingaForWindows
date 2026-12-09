<#
.SYNOPSIS
Validate a remote TLS peer certificate against a pinned CA and allowed names

.DESCRIPTION
Test-TlsPeerCertificate is the authentication gate for mutually authenticated
TLS connections. It accepts the certificate presented by the remote peer and
performs three checks, all of which must pass:

1. A certificate was presented at all (anonymous peers are rejected).
2. The certificate chain builds up to the pinned CA certificate. The chain is
   built with the CA placed in the chain policy ExtraStore and
   AllowUnknownCertificateAuthority, so the Icinga CA does not have to be
   trusted system-wide. Because that flag also tolerates foreign roots, the
   root element of the built chain is pinned to the CA thumbprint afterwards.
   Expired or not yet valid certificates fail the chain build.
3. The certificate common name is one of the allowed endpoint names
   (case-insensitive comparison).

The function is invoked from the RemoteCertificateValidationCallback inside
Open-SSLStream, so it runs synchronously on the thread performing the TLS
handshake. It only uses .NET BCL types and never PowerShell class literals.

.PARAMETER Certificate
| Name        | Type                                                          | Description                                   | Default |
|-------------|---------------------------------------------------------------|-----------------------------------------------|---------|
| Certificate | System.Security.Cryptography.X509Certificates.X509Certificate | Certificate presented by the remote TLS peer. | $null   |

.PARAMETER CACertificate
| Name          | Type                                                           | Description                                         | Default |
|---------------|----------------------------------------------------------------|-----------------------------------------------------|---------|
| CACertificate | System.Security.Cryptography.X509Certificates.X509Certificate2 | Pinned CA certificate the peer chain must end with. | $null   |

.PARAMETER AllowedNames
| Name         | Type         | Description                                              | Default |
|--------------|--------------|----------------------------------------------------------|---------|
| AllowedNames | System.Array | Common names which are allowed for the remote peer (CN). | @()     |

.OUTPUTS
System.Boolean -- $true when the peer certificate passed every check, otherwise
$false. The detailed reason is logged via Write-FunctionReturnValue
(TlsPeerCertificateMissing 1157, TlsPeerCertificateUntrusted 1158,
TlsPeerCertificateNameMismatch 1159, TlsPeerCertificateValid 1160,
TlsPeerCACertificateMissing 1161).

.EXAMPLE
PS> Test-TlsPeerCertificate -Certificate $RemoteCert -CACertificate $IcingaCA -AllowedNames @('icinga-master')

Returns $true only if $RemoteCert is signed by $IcingaCA and carries the common
name icinga-master.

.NOTES
Revocation is not checked (Icinga PKI does not publish CRLs or OCSP). The
function never throws for invalid input and fails closed by returning $false.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Test-TlsPeerCertificate()
{
    param (
        [System.Security.Cryptography.X509Certificates.X509Certificate]$Certificate    = $null,
        [System.Security.Cryptography.X509Certificates.X509Certificate2]$CACertificate = $null,
        [array]$AllowedNames                                                           = @()
    );

    if ($null -eq $Certificate) {
        return (Write-FunctionReturnValue -ReturnValue 'TlsPeerCertificateMissing' -OverrideReturn $false);
    }

    if ($null -eq $CACertificate) {
        return (Write-FunctionReturnValue -ReturnValue 'TlsPeerCACertificateMissing' -OverrideReturn $false);
    }

    $PeerCert = $null;
    $Chain    = $null;

    try {
        # Work on an own copy, as the SslStream owns the certificate handed to the callback
        $PeerCert                            = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $Certificate;
        [string]$CommonName                  = $PeerCert.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false);
        [hashtable]$LogData                  = @{
            'Subject'    = $PeerCert.Subject;
            'Issuer'     = $PeerCert.Issuer;
            'Thumbprint' = $PeerCert.Thumbprint;
            'NotBefore'  = $PeerCert.NotBefore;
            'NotAfter'   = $PeerCert.NotAfter;
        };

        # 1. Build the chain against the pinned CA without requiring it inside the system trust store
        $Chain                               = New-Object System.Security.Cryptography.X509Certificates.X509Chain;
        $Chain.ChainPolicy.RevocationMode    = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck;
        $Chain.ChainPolicy.VerificationFlags = [System.Security.Cryptography.X509Certificates.X509VerificationFlags]::AllowUnknownCertificateAuthority;
        [void]$Chain.ChainPolicy.ExtraStore.Add($CACertificate);

        [bool]$ChainBuilt                    = $Chain.Build($PeerCert);
        [int]$ChainLength                    = $Chain.ChainElements.Count;
        [string]$RootThumbprint              = '';

        if ($ChainLength -gt 0) {
            $RootThumbprint = $Chain.ChainElements[$ChainLength - 1].Certificate.Thumbprint;
        }

        # 2. AllowUnknownCertificateAuthority accepts any self-signed root, so pin the root to our CA.
        #    A chain length below 2 means the peer presented the CA (or a self-signed cert) as its own identity.
        [bool]$AnchoredToCA = ($RootThumbprint -eq $CACertificate.Thumbprint);

        if ($ChainBuilt -eq $false -or $ChainLength -lt 2 -or $AnchoredToCA -eq $false) {
            $LogData['ChainBuilt']     = $ChainBuilt;
            $LogData['ChainLength']    = $ChainLength;
            $LogData['RootThumbprint'] = $RootThumbprint;
            $LogData['CAThumbprint']   = $CACertificate.Thumbprint;
            $LogData['ChainStatus']    = (@($Chain.ChainStatus | ForEach-Object { $_.StatusInformation.Trim(); }) -join '; ');
            return (Write-FunctionReturnValue -ReturnValue 'TlsPeerCertificateUntrusted' -Data $LogData -OverrideReturn $false);
        }

        # 3. The peer identity (CN) must be one of the allowed endpoint names. An empty list rejects everyone.
        [bool]$NameAllowed = $false;

        foreach ($AllowedName in $AllowedNames) {
            if ([string]::IsNullOrWhiteSpace([string]$AllowedName)) {
                continue;
            }

            if ([string]::Equals([string]$AllowedName, $CommonName, [System.StringComparison]::OrdinalIgnoreCase)) {
                $NameAllowed = $true;
                break;
            }
        }

        if ($NameAllowed -eq $false) {
            $LogData['CommonName']   = $CommonName;
            $LogData['AllowedNames'] = ($AllowedNames -join ', ');
            return (Write-FunctionReturnValue -ReturnValue 'TlsPeerCertificateNameMismatch' -Data $LogData -OverrideReturn $false);
        }

        $LogData['CommonName'] = $CommonName;
        return (Write-FunctionReturnValue -ReturnValue 'TlsPeerCertificateValid' -Data $LogData -OverrideReturn $true);
    } catch {
        return (Write-FunctionReturnValue -ReturnValue 'TlsPeerCertificateUntrusted' -Data @{ 'ExceptionMessage' = $_.Exception.Message; } -OverrideReturn $false);
    } finally {
        if ($null -ne $Chain) {
            # X509Chain implements IDisposable starting with .NET Framework 4.6
            if ($Chain -is [System.IDisposable]) {
                $Chain.Dispose();
            }
            $Chain = $null;
        }
        if ($null -ne $PeerCert) {
            $PeerCert.Dispose();
            $PeerCert = $null;
        }
    }
}
