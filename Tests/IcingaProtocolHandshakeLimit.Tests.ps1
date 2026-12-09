<#
.SYNOPSIS
Pester test suite for the pending TLS handshake limits of the Icinga Protocol listener

.DESCRIPTION
Validates that unauthenticated incoming Icinga Protocol connections are bounded
in number (per source address and in total) and duration
(Add-IcingaProtocolPendingHandshake / Remove-IcingaProtocolPendingHandshake),
that the oldest pending handshake is evicted and its socket closed, and that
peers are registered in the connection table only after a successful mutual TLS
handshake (Test-IcingaProtocolClientStatus no longer registers, the socket
reader registers authenticated peers via Add-IcingaProtocolClient).

The socket reader tests run the real Start-IcingaProtocolSocketReader for a
loopback connection on the Pester thread; only the certificate loaders, thread
creation, the Hello / certificate request senders and the read loop are
shadowed inside the module scope.

.NOTES
Executed via build/Invoke-ModuleTests.ps1 using Pester 5.0+. The global
IcingaProtocol state (Config, Connections, PendingHandshakes) is replaced per
test and restored afterwards.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
$ModulePath = Join-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..') -ChildPath 'IcingaForWindows.psd1';
if (-not (Get-Module -Name 'IcingaForWindows')) {
    Import-Module -Name $ModulePath -Force -Global;
}

Describe 'Icinga Protocol Pending Handshake Limits' {
    BeforeAll {
        $script:IcingaModule        = Get-Module -Name 'IcingaForWindows' -All |
            Where-Object { $_.ModuleType -eq 'Script' } |
            Select-Object -First 1;

        $script:OriginalConfig      = $Global:IcingaForWindows.Public.IcingaProtocol.Config;
        $script:OriginalConnections = $Global:IcingaForWindows.Public.IcingaProtocol.Connections;
        $script:OriginalPending     = $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes;
        $script:TestClients         = New-Object System.Collections.ArrayList;

        # Replaces the Icinga Protocol configuration object for a single test (restored in AfterAll)
        function Set-TestHandshakeConfig()
        {
            param (
                $Config = $null
            );

            $Global:IcingaForWindows.Public.IcingaProtocol.Config = $Config;
        }

        # Unconnected TcpClient objects are sufficient for the bookkeeping tests: Close() sets .Client to $null
        function New-TestTcpClient()
        {
            $Client = [System.Net.Sockets.TcpClient]::new();
            [void]$script:TestClients.Add($Client);
            return $Client;
        }

        function Add-TestPendingHandshake()
        {
            param (
                [string]$Address = $null,
                $TcpClient       = $null,
                [int]$AgeSeconds = 0
            );

            [string]$Id = & $script:IcingaModule { param ($Address, $TcpClient); Add-IcingaProtocolPendingHandshake -Address $Address -TcpClient $TcpClient; } $Address $TcpClient;

            # Distinct start times keep the eviction order deterministic
            if (-not [string]::IsNullOrEmpty($Id)) {
                $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes[$Id]['Started'] = [datetime]::UtcNow.AddSeconds(-$AgeSeconds);
            }

            return $Id;
        }

        function New-TestCertificate()
        {
            param (
                [string]$Subject = $null,
                $Issuer          = $null,
                [switch]$IsCA    = $false
            );

            $Key       = [System.Security.Cryptography.RSA]::Create(2048);
            $Request   = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
                [string]::Format('CN={0}', $Subject),
                $Key,
                [System.Security.Cryptography.HashAlgorithmName]::SHA256,
                [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
            );
            $Request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new([bool]$IsCA, $false, 0, $true));

            $NotBefore = [System.DateTimeOffset]::Now.AddDays(-1);
            $NotAfter  = [System.DateTimeOffset]::Now.AddDays(30);

            if ($null -eq $Issuer) {
                $NotBefore = [System.DateTimeOffset]::Now.AddDays(-10);
                $NotAfter  = [System.DateTimeOffset]::Now.AddDays(60);
                $Cert      = $Request.CreateSelfSigned($NotBefore, $NotAfter);
            } else {
                [byte[]]$Serial = [System.Guid]::NewGuid().ToByteArray();
                $Public         = $Request.Create($Issuer, $NotBefore, $NotAfter, $Serial);
                $Cert           = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::CopyWithPrivateKey($Public, $Key);
                $Public.Dispose();
            }

            # Round-trip through PFX so SChannel can access the private key for TLS
            [byte[]]$Pfx = $Cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, 'test');
            $Cert.Dispose();
            $Key.Dispose();

            return [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($Pfx, 'test', [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable);
        }

        # Runs the real socket reader for one accepted loopback connection, registered as pending handshake first
        function Invoke-TestSocketReader()
        {
            param (
                $ClientCertificate = $null
            );

            $Listener    = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0);
            $Listener.Start();
            [int]$Port   = $Listener.LocalEndpoint.Port;

            $ClientShell = [powershell]::Create();
            [void]$ClientShell.AddScript({
                param ([int]$Port, $ClientCertificate);

                $TcpClient = [System.Net.Sockets.TcpClient]::new();
                try {
                    $TcpClient.Connect([System.Net.IPAddress]::Loopback, $Port);
                    $SslStream             = [System.Net.Security.SslStream]::new(
                        $TcpClient.GetStream(),
                        $false,
                        ([System.Net.Security.RemoteCertificateValidationCallback]{ return $true; }),
                        ([System.Net.Security.LocalCertificateSelectionCallback]{
                            if ($null -ne $args[2] -and $args[2].Count -gt 0) {
                                return $args[2][0];
                            }
                            return $null;
                        })
                    );
                    $SslStream.ReadTimeout = 10000;
                    $Certs                 = [System.Security.Cryptography.X509Certificates.X509CertificateCollection]::new();
                    if ($null -ne $ClientCertificate) {
                        [void]$Certs.Add($ClientCertificate);
                    }

                    $SslStream.AuthenticateAsClient('icinga-agent', $Certs, [System.Security.Authentication.SslProtocols]::Tls12, $false);
                    # Wait until the server closes the connection
                    [byte[]]$Buffer = New-Object byte[] 1;
                    [void]$SslStream.Read($Buffer, 0, 1);
                } catch {
                    [void]$_;
                } finally {
                    $TcpClient.Close();
                }
            }).AddArgument($Port).AddArgument($ClientCertificate);

            $AsyncResult = $ClientShell.BeginInvoke();

            try {
                $Accepted = $Listener.AcceptTcpClient();
                $Result   = & $script:IcingaModule {
                    param ($Accepted, $AgentCert, [byte[]]$CABytes);

                    # Shadow the certificate loaders, thread creation, protocol senders and the read loop for this call only
                    function Get-TlsCertificate()
                    {
                        return $AgentCert;
                    }
                    function Get-IcingaProtocolCACertificate()
                    {
                        # The socket reader disposes the CA after the handshake, so hand out a fresh copy
                        return [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($CABytes);
                    }
                    function New-Thread()
                    {
                        return;
                    }
                    function Send-IcingaProtocolHello()
                    {
                        return;
                    }
                    function Send-IcingaProtocolCertificateRequest()
                    {
                        return;
                    }
                    function Test-ThreadRunning()
                    {
                        return $false;
                    }

                    $GlobalVariable                    = Get-GlobalRuntimeVariable;
                    $GlobalVariable.Private.TCP.Client = $null;
                    $GlobalVariable.Private.TCP.Stream = $null;
                    [string]$HandshakeId               = Add-IcingaProtocolPendingHandshake -Address '127.0.0.1' -TcpClient $Accepted;
                    [int]$PendingDuringHandshake       = $GlobalVariable.Public.IcingaProtocol.PendingHandshakes.Count;

                    Start-IcingaProtocolSocketReader -Client $Accepted -HandshakeId $HandshakeId | Out-Null;

                    [bool]$StreamOpen                  = ($null -ne $GlobalVariable.Private.TCP.Stream);
                    Close-TCPConnection;

                    return @{
                        'PendingDuringHandshake' = $PendingDuringHandshake;
                        'PendingAfterHandshake'  = $GlobalVariable.Public.IcingaProtocol.PendingHandshakes.Count;
                        'Registered'             = @($GlobalVariable.Public.IcingaProtocol.Connections.Keys);
                        'StreamOpen'             = $StreamOpen;
                    };
                } $Accepted $script:AgentCert $script:CABytes;

                [void]$AsyncResult.AsyncWaitHandle.WaitOne(15000);
            } finally {
                $Listener.Stop();
                $ClientShell.Dispose();
            }

            return $Result;
        }

        $script:IcingaCA   = New-TestCertificate -Subject 'Icinga CA' -IsCA;
        $script:CABytes    = $script:IcingaCA.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert);
        $script:AgentCert  = New-TestCertificate -Subject 'icinga-agent' -Issuer $script:IcingaCA;
        $script:MasterCert = New-TestCertificate -Subject 'icinga-master' -Issuer $script:IcingaCA;
    }

    BeforeEach {
        $Global:IcingaForWindows.Public.IcingaProtocol.Config            = [PSCustomObject]@{
            'Endpoints'                      = @{ 'icinga-master' = [PSCustomObject]@{ 'Address' = '127.0.0.1'; 'Port' = 5665; }; };
            'MaxPendingHandshakes'           = 16;
            'MaxPendingHandshakesPerAddress' = 2;
            'HandshakeTimeout'               = 10;
        };
        $Global:IcingaForWindows.Public.IcingaProtocol.Connections       = [hashtable]::Synchronized(@{ });
        $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string, object]';
    }

    AfterAll {
        foreach ($Client in $script:TestClients) {
            $Client.Dispose();
        }
        foreach ($Cert in @($script:IcingaCA, $script:AgentCert, $script:MasterCert)) {
            if ($null -ne $Cert) {
                $Cert.Dispose();
            }
        }

        $Global:IcingaForWindows.Public.IcingaProtocol.Config            = $script:OriginalConfig;
        $Global:IcingaForWindows.Public.IcingaProtocol.Connections       = $script:OriginalConnections;
        $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes = $script:OriginalPending;
    }

    Context 'Add-IcingaProtocolPendingHandshake / Remove-IcingaProtocolPendingHandshake' {
        It 'registers a connection and releases it without closing the socket' {
            $Client     = New-TestTcpClient;
            [string]$Id = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient $Client;

            { [System.Guid]::Parse($Id) } | Should -Not -Throw;
            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.Count | Should -Be 1;

            (& $script:IcingaModule { param ($Id); Remove-IcingaProtocolPendingHandshake -HandshakeId $Id; } $Id) | Should -BeTrue;
            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.Count | Should -Be 0;
            $Client.Client | Should -Not -BeNullOrEmpty;
        }

        It 'returns $false for an unknown, already removed or empty handshake id' {
            $Id = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient (New-TestTcpClient);

            (& $script:IcingaModule { param ($Id); Remove-IcingaProtocolPendingHandshake -HandshakeId $Id; } $Id) | Should -BeTrue;
            (& $script:IcingaModule { param ($Id); Remove-IcingaProtocolPendingHandshake -HandshakeId $Id; } $Id) | Should -BeFalse;
            (& $script:IcingaModule { Remove-IcingaProtocolPendingHandshake -HandshakeId ''; }) | Should -BeFalse;
        }

        It 'returns $null and registers nothing when the address or the client is missing' {
            (Add-TestPendingHandshake -Address '' -TcpClient (New-TestTcpClient)) | Should -BeNullOrEmpty;
            (Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient $null) | Should -BeNullOrEmpty;
            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.Count | Should -Be 0;
        }

        It 'evicts and closes the oldest pending handshake of an address when the per-address limit is reached' {
            $Oldest   = New-TestTcpClient;
            $Middle   = New-TestTcpClient;
            $Newest   = New-TestTcpClient;

            $OldestId = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient $Oldest -AgeSeconds 3;
            $null     = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient $Middle -AgeSeconds 2;
            $null     = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient $Newest;

            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.Count | Should -Be 2;
            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.ContainsKey($OldestId) | Should -BeFalse;
            $Oldest.Client | Should -BeNullOrEmpty;
            $Middle.Client | Should -Not -BeNullOrEmpty;
            $Newest.Client | Should -Not -BeNullOrEmpty;
        }

        It 'does not count other source addresses against the per-address limit' {
            $First = New-TestTcpClient;
            $null  = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient $First -AgeSeconds 3;
            $null  = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient (New-TestTcpClient) -AgeSeconds 2;
            $null  = Add-TestPendingHandshake -Address '192.0.2.11' -TcpClient (New-TestTcpClient) -AgeSeconds 1;
            $null  = Add-TestPendingHandshake -Address '192.0.2.12' -TcpClient (New-TestTcpClient);

            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.Count | Should -Be 4;
            $First.Client | Should -Not -BeNullOrEmpty;
        }

        It 'evicts and closes the oldest pending handshake of all addresses when the global limit is reached' {
            Set-TestHandshakeConfig -Config ([PSCustomObject]@{ 'MaxPendingHandshakes' = 3; 'MaxPendingHandshakesPerAddress' = 2; 'HandshakeTimeout' = 10; });

            $Oldest   = New-TestTcpClient;
            $OldestId = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient $Oldest -AgeSeconds 4;
            $null     = Add-TestPendingHandshake -Address '192.0.2.11' -TcpClient (New-TestTcpClient) -AgeSeconds 3;
            $null     = Add-TestPendingHandshake -Address '192.0.2.12' -TcpClient (New-TestTcpClient) -AgeSeconds 2;
            $Newest   = New-TestTcpClient;
            $NewestId = Add-TestPendingHandshake -Address '192.0.2.13' -TcpClient $Newest;

            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.Count | Should -Be 3;
            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.ContainsKey($OldestId) | Should -BeFalse;
            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.ContainsKey($NewestId) | Should -BeTrue;
            $Oldest.Client | Should -BeNullOrEmpty;
            $Newest.Client | Should -Not -BeNullOrEmpty;
        }

        It 'closes pending handshakes exceeding the handshake timeout on the next accepted connection' {
            $Stalled   = New-TestTcpClient;
            $StalledId = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient $Stalled -AgeSeconds 30;
            $null      = Add-TestPendingHandshake -Address '192.0.2.11' -TcpClient (New-TestTcpClient);

            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.Count | Should -Be 1;
            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.ContainsKey($StalledId) | Should -BeFalse;
            $Stalled.Client | Should -BeNullOrEmpty;
        }

        It 'falls back to the default limits when the configuration does not define them' {
            Set-TestHandshakeConfig -Config ([PSCustomObject]@{ 'Endpoints' = $null; });

            $Oldest = New-TestTcpClient;
            $null   = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient $Oldest -AgeSeconds 3;
            $null   = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient (New-TestTcpClient) -AgeSeconds 2;
            $null   = Add-TestPendingHandshake -Address '192.0.2.10' -TcpClient (New-TestTcpClient);

            $Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.Count | Should -Be 2;
            $Oldest.Client | Should -BeNullOrEmpty;
        }
    }

    Context 'Connection table registration' {
        It 'Test-IcingaProtocolClientStatus never registers an unknown (unauthenticated) peer' {
            [int]$Status = & $script:IcingaModule { Test-IcingaProtocolClientStatus -Address '192.0.2.10'; };

            $Status | Should -Be 50001;
            $Global:IcingaForWindows.Public.IcingaProtocol.Connections.Count | Should -Be 0;
        }

        It 'Add-IcingaProtocolClient inserts and replaces entries of the same address' {
            $First  = New-TestTcpClient;
            $Second = New-TestTcpClient;

            & $script:IcingaModule { param ($Client); Add-IcingaProtocolClient -Address '192.0.2.10' -TcpClient $Client | Out-Null; } $First;
            & $script:IcingaModule { param ($Client); Add-IcingaProtocolClient -Address '192.0.2.10' -TcpClient $Client | Out-Null; } $Second;

            $Global:IcingaForWindows.Public.IcingaProtocol.Connections.Count | Should -Be 1;
            [object]::ReferenceEquals($Global:IcingaForWindows.Public.IcingaProtocol.Connections['192.0.2.10'], $Second) | Should -BeTrue;
        }
    }

    Context 'Start-IcingaProtocolSocketReader over loopback' {
        It 'releases the pending handshake of an anonymous peer and never registers it' {
            $Result = Invoke-TestSocketReader;

            $Result['PendingDuringHandshake'] | Should -Be 1;
            $Result['PendingAfterHandshake']  | Should -Be 0;
            $Result['StreamOpen']             | Should -BeFalse;
            $Result['Registered'].Count       | Should -Be 0;
        }

        It 'registers an authenticated parent only after the mutual TLS handshake and releases its pending handshake' {
            $Result = Invoke-TestSocketReader -ClientCertificate $script:MasterCert;

            $Result['PendingDuringHandshake'] | Should -Be 1;
            $Result['PendingAfterHandshake']  | Should -Be 0;
            $Result['StreamOpen']             | Should -BeTrue;
            $Result['Registered']             | Should -Be @('127.0.0.1');
        }
    }
}
