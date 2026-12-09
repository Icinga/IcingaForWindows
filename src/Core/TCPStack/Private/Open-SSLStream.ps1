<#
.SYNOPSIS
Create and authenticate an SSL stream for the active TCP client.

.DESCRIPTION
`Open-SSLStream` wraps the active TCP client's network stream in an
`SslStream`, configures timeouts, and performs client or server authentication
using the thread-local TLS certificate. On failure it closes the TCP connection.

With -RequirePeerCertificate the connection is mutually authenticated: as a
server the remote peer must present a client certificate, and in both
directions the remote certificate is validated by Test-TlsPeerCertificate inside
a RemoteCertificateValidationCallback. The certificate must chain up to the
pinned -PeerCACertificate and carry a common name listed in -AllowedPeerNames.
Peers failing any check are rejected during the TLS handshake, before a single
application byte is read. Without -RequirePeerCertificate (REST API) the
previous behavior applies: servers do not request a client certificate and
clients rely on the default .NET certificate validation.

.PARAMETER Endpoint
| Name     | Type          | Description                                              | Default |
|----------|---------------|----------------------------------------------------------|---------|
| Endpoint | System.String | Expected remote endpoint name (required for client auth) | $null   |

.PARAMETER IsClient
| Name     | Type                   | Description                                 | Default |
|----------|------------------------|---------------------------------------------|---------|
| IsClient | System.SwitchParameter | When set perform client-side authentication | $false  |

.PARAMETER RequirePeerCertificate
| Name                   | Type                   | Description                                                      | Default |
|------------------------|------------------------|------------------------------------------------------------------|---------|
| RequirePeerCertificate | System.SwitchParameter | Enforce mutual TLS and validate the remote certificate (CA + CN) | $false  |

.PARAMETER PeerCACertificate
| Name              | Type                                                           | Description                                        | Default |
|-------------------|----------------------------------------------------------------|----------------------------------------------------|---------|
| PeerCACertificate | System.Security.Cryptography.X509Certificates.X509Certificate2 | Pinned CA certificate the remote chain must end at | $null   |

.PARAMETER AllowedPeerNames
| Name             | Type         | Description                                            | Default |
|------------------|--------------|--------------------------------------------------------|---------|
| AllowedPeerNames | System.Array | Common names the remote certificate is allowed to have | @()     |

.OUTPUTS
None -- Stores the opened SslStream in the global state; result codes are reported via `Write-FunctionReturnValue`.

.EXAMPLE
PS> Open-SSLStream -Endpoint 'example.com' -IsClient

.EXAMPLE
PS> Open-SSLStream -RequirePeerCertificate -PeerCACertificate $IcingaCA -AllowedPeerNames @('icinga-master')

Accepts an incoming connection only from a peer presenting a certificate signed
by $IcingaCA with the common name icinga-master.

.NOTES
Requires a valid certificate in `(Get-GlobalRuntimeVariable).Private.TCP.Certificate`.
The validation callback runs synchronously on the calling thread inside
AuthenticateAsServer / AuthenticateAsClient and resolves -PeerCACertificate and
-AllowedPeerNames from this function scope.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Open-SSLStream()
{
    param (
        [string]$Endpoint                                                                  = $null,
        [switch]$IsClient                                                                  = $false,
        [switch]$RequirePeerCertificate                                                    = $false,
        [System.Security.Cryptography.X509Certificates.X509Certificate2]$PeerCACertificate = $null,
        [array]$AllowedPeerNames                                                           = @()
    );

    $GlobalVariable = Get-GlobalRuntimeVariable;

    if ($null -eq $GlobalVariable.Private.TCP.Client -Or $GlobalVariable.Private.TCP.Client.Connected -eq $false) {
        return (Write-FunctionReturnValue -ReturnValue 'SslStreamClientInvalid' -Data @{ 'Endpoint' = $Endpoint; 'IsClient' = $IsClient });
    }

    if ($null -ne $GlobalVariable.Private.TCP.Stream) {
        return (Write-FunctionReturnValue -ReturnValue 'SslStreamAlreadyOpened' -Data @{ 'Endpoint' = $Endpoint; 'IsClient' = $IsClient });
    }

    # Mutual TLS without a pinned CA can never succeed -- fail closed before touching the socket
    if ($RequirePeerCertificate -and $null -eq $PeerCACertificate) {
        Close-TCPConnection;
        return (Write-FunctionReturnValue -ReturnValue 'TlsPeerCACertificateMissing' -Data @{ 'Endpoint' = $Endpoint; 'IsClient' = $IsClient });
    }

    # Without allowed peer names no certificate can ever match -- fail closed as well
    if ($RequirePeerCertificate -and @($AllowedPeerNames).Count -eq 0) {
        Close-TCPConnection;
        return (Write-FunctionReturnValue -ReturnValue 'TlsPeerCertificateNameMismatch' -Data @{ 'Endpoint' = $Endpoint; 'IsClient' = $IsClient; 'AllowedPeerNames' = ''; });
    }

    # Security boundary: when peer authentication is required, every remote certificate (client certificate
    # in server mode, server certificate in client mode) is validated against the pinned CA and the allowed
    # endpoint names. Returning $false aborts the TLS handshake, so unauthenticated peers never reach the
    # JSON-RPC layer. The callback runs synchronously on this thread inside AuthenticateAs*().
    $PeerValidationCallback = $null;
    if ($RequirePeerCertificate) {
        $PeerValidationCallback = [System.Net.Security.RemoteCertificateValidationCallback]{
            # $args[1] is the remote certificate (RemoteCertificateValidationCallback: sender, certificate, chain, sslPolicyErrors)
            return (Test-TlsPeerCertificate -Certificate $args[1] -CACertificate $PeerCACertificate -AllowedNames $AllowedPeerNames);
        };
    }

    # The LocalCertificateSelectionCallback bypasses .NET's issuer-matching logic, which would
    # otherwise silently drop our certificate when the remote side's CertificateRequest lists
    # a CA that doesn't match our cert's issuer chain (common with self-signed Icinga PKI).
    # [IcingaIgnoreDisposeCheck]
    $sslStream = New-Object System.Net.Security.SslStream(
        $GlobalVariable.Private.TCP.Client.GetStream(),
        $false,
        $PeerValidationCallback,
        ([System.Net.Security.LocalCertificateSelectionCallback]{
            # $args[2] is LocalCertificates (LocalCertificateSelectionCallback: sender, targetHost, localCertificates, remoteCertificate, acceptableIssuers)
            if ($null -ne $args[2] -and $args[2].Count -gt 0) {
                return $args[2][0];
            }
            return $null;
        })
    );
    Write-LoggingEntry -Message 'Successfully created TLS stream for endpoint' -Data @{
        'Endpoint' = $Endpoint;
        'Client'   = $GlobalVariable.Private.TCP.Client;
    } -Level 'Debug';

    # Set read timeout to prevent hanging
    $sslStream.ReadTimeout  = $GlobalVariable.Public.Config.TCP.ReadTimeout;
    $sslStream.WriteTimeout = $GlobalVariable.Public.Config.TCP.WriteTimeout;

    # Read the TLS certificate from the workers private storage
    $SSLCert                = $GlobalVariable.Private.TCP.Certificate;

    if (-not $SSLCert) {
        # Close the TCP connection if no TLS cert was found
        Close-TCPConnection;
        return (Write-FunctionReturnValue -ReturnValue 'TlsCertNotFound' -Data @{ 'Endpoint' = $Endpoint; 'IsClient' = $IsClient });
    }

    if ($IsClient) {
        # The client must provide the endpoint name for Ssl authentication, to ensure the server certificate matches
        # Only required if we are acting as a client
        if ([string]::IsNullOrEmpty($Endpoint)) {
            Close-TCPConnection;
            return (Write-FunctionReturnValue -ReturnValue 'ProtocolMissingEndpoint' -Data @{ 'Endpoint' = $Endpoint; 'IsClient' = $IsClient });
        }

        try {
            $certCollection = New-Object System.Security.Cryptography.X509Certificates.X509CertificateCollection;
            $certCollection.Add($SSLCert) | Out-Null;

            $sslStream.AuthenticateAsClient($Endpoint, $certCollection, $GlobalVariable.Public.Config.TCP.TLS.Protocols, $false);
        } catch {
            Close-TCPConnection;
            return (Write-FunctionReturnValue -ReturnValue 'TlsHandshakeAsClientFailed' -Data @{ 'ExceptionMessage' = $_.Exception.Message; 'Endpoint' = $Endpoint; 'IsClient' = $IsClient; 'CertificateCollection' = $certCollection });
        }
    } else {
        try {
            # clientCertificateRequired = $RequirePeerCertificate: request (and with the callback above, enforce) a client certificate
            $sslStream.AuthenticateAsServer($SSLCert, [bool]$RequirePeerCertificate, $GlobalVariable.Public.Config.TCP.TLS.Protocols, $false);
        } catch {
            Close-TCPConnection;
            return (Write-FunctionReturnValue -ReturnValue 'TlsHandshakeAsServerFailed' -Data @{ 'ExceptionMessage' = $_.Exception.Message; 'Endpoint' = $Endpoint; 'IsClient' = $IsClient });
        }
    }

    # Defense in depth: never hand out a stream for a mutually authenticated connection without a remote certificate
    if ($RequirePeerCertificate -and $null -eq $sslStream.RemoteCertificate) {
        Close-TCPConnection;
        return (Write-FunctionReturnValue -ReturnValue 'TlsPeerCertificateMissing' -Data @{ 'Endpoint' = $Endpoint; 'IsClient' = $IsClient });
    }

    Write-LoggingEntry `
        -Message 'Successfully created TLS handshake for endpoint' `
        -Data @{
            'Endpoint'        = $Endpoint;
            'SslProtocol'     = $sslStream.SslProtocol;
            'CipherAlgorithm' = $sslStream.CipherAlgorithm;
            'CipherStrength'  = $sslStream.CipherStrength;
            'HashAlgorithm'   = $sslStream.HashAlgorithm;
        } -Level 'Debug';

    $GlobalVariable.Private.TCP.Stream = $sslStream;

    return (Write-FunctionReturnValue -ReturnValue 'TlsHandshakeSuccessful' -Data @{ 'Endpoint' = $Endpoint; 'IsClient' = $IsClient });
}
