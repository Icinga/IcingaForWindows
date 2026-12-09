<#
.SYNOPSIS
Pester test suite for Icinga Protocol mutual TLS peer authentication

.DESCRIPTION
Validates the authentication gate of the Icinga Protocol listener and connector
(Test-TlsPeerCertificate, Open-SSLStream -RequirePeerCertificate) and how
Get-IcingaProtocolCACertificate finds the Icinga CA: in the Windows certificate
store first, with ca.crt as fallback and as the only source on Linux and macOS.

The handshake tests run a real TLS 1.2 handshake over 127.0.0.1: the server side
is the module code (Update-TCPConnection -> Open-SSLStream) running on the
Pester thread, the client side is a plain .NET SslStream inside a separate
runspace. They prove that an anonymous peer, a peer signed by a foreign CA and
a CA-signed peer with a non-endpoint CN are rejected during the handshake,
while a CA-signed configured endpoint is accepted.

.NOTES
Executed via build/Invoke-ModuleTests.ps1 using Pester 5.0+. The certificate
store tests run on Windows only and use Cert:\CurrentUser\My in place of
Cert:\LocalMachine\Root, so they need no elevation; every certificate they add
is removed again.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
$ModulePath = Join-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..') -ChildPath 'IcingaForWindows.psd1';
if (-not (Get-Module -Name 'IcingaForWindows')) {
    Import-Module -Name $ModulePath -Force -Global;
}

[bool]$script:IsWindowsHost = ($null -ne $env:ProgramData -and [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT);

Describe 'Icinga Protocol Peer Authentication' {
    BeforeAll {
        $script:IcingaModule        = Get-Module -Name 'IcingaForWindows' -All |
            Where-Object { $_.ModuleType -eq 'Script' } |
            Select-Object -First 1;

        $script:OriginalProgramData = $env:ProgramData;
        $script:OriginalOsType      = $Global:IcingaForWindows.Protected.OSType;

        function New-TestCertificate()
        {
            param (
                [string]$Subject    = $null,
                $Issuer             = $null,
                [switch]$IsCA       = $false,
                [int]$NotBeforeDays = -1,
                [int]$NotAfterDays  = 30
            );

            $Key     = [System.Security.Cryptography.RSA]::Create(2048);
            $Request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
                [string]::Format('CN={0}', $Subject),
                $Key,
                [System.Security.Cryptography.HashAlgorithmName]::SHA256,
                [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
            );

            if ($IsCA) {
                $Request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true));
                $Request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
                    ([System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign -bor [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::CrlSign -bor [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature),
                    $true
                ));
            } else {
                $Request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($false, $false, 0, $true));
                $Request.CertificateExtensions.Add([System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new(
                    ([System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature -bor [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyEncipherment),
                    $true
                ));
            }

            $NotBefore = [System.DateTimeOffset]::Now.AddDays($NotBeforeDays);
            $NotAfter  = [System.DateTimeOffset]::Now.AddDays($NotAfterDays);

            if ($null -eq $Issuer) {
                $Cert = $Request.CreateSelfSigned($NotBefore, $NotAfter);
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

        function ConvertTo-TestPem()
        {
            param (
                $Certificate = $null
            );

            return ("-----BEGIN CERTIFICATE-----`n" + [System.Convert]::ToBase64String($Certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert), [System.Base64FormattingOptions]::InsertLineBreaks) + "`n-----END CERTIFICATE-----");
        }

        # Runs the module server side of a real TLS handshake on this thread and a plain .NET client in a runspace
        function Invoke-TestServerHandshake()
        {
            param (
                $ServerCertificate              = $null,
                $ClientCertificate              = $null,
                $CACertificate                  = $null,
                [array]$AllowedNames            = @(),
                [switch]$RequirePeerCertificate = $false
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
                    $SslStream              = [System.Net.Security.SslStream]::new(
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
                    $SslStream.ReadTimeout  = 5000;
                    $SslStream.WriteTimeout = 5000;

                    $Certs                  = [System.Security.Cryptography.X509Certificates.X509CertificateCollection]::new();
                    if ($null -ne $ClientCertificate) {
                        [void]$Certs.Add($ClientCertificate);
                    }

                    $SslStream.AuthenticateAsClient('icinga-agent', $Certs, [System.Security.Authentication.SslProtocols]::Tls12, $false);
                    # SChannel completes the TLS 1.2 handshake before .NET runs the validation callback, so the
                    # client handshake may succeed even if the server rejects it. What matters is whether the peer
                    # can exchange application data: the server only sends a byte after a successful validation.
                    [byte[]]$Buffer = New-Object byte[] 1;
                    if ($SslStream.Read($Buffer, 0, 1) -eq 1) {
                        return 'Connected';
                    }
                    return 'Rejected';
                } catch {
                    return 'Rejected';
                } finally {
                    $TcpClient.Close();
                }
            }).AddArgument($Port).AddArgument($ClientCertificate);

            $AsyncResult = $ClientShell.BeginInvoke();

            try {
                $Accepted             = $Listener.AcceptTcpClient();
                [int]$ServerResult    = & $script:IcingaModule {
                    param ($Accepted, $ServerCertificate, $CACertificate, $AllowedNames, $RequirePeerCertificate);

                    $GlobalVariable                         = Get-GlobalRuntimeVariable;
                    $GlobalVariable.Private.TCP.Stream      = $null;
                    $GlobalVariable.Private.TCP.Certificate = $ServerCertificate;

                    $Result = Update-TCPConnection `
                        -Client $Accepted `
                        -RequirePeerCertificate:$RequirePeerCertificate `
                        -PeerCACertificate $CACertificate `
                        -AllowedPeerNames $AllowedNames;

                    if ($Result -eq $GlobalVariable.Public.ReturnCodes.TlsHandshakeSuccessful.Code) {
                        $GlobalVariable.Private.TCP.Stream.Write([byte[]](0x31), 0, 1);
                        $GlobalVariable.Private.TCP.Stream.Flush();
                    }

                    Close-TCPConnection;
                    return $Result;
                } $Accepted $ServerCertificate $CACertificate $AllowedNames ([bool]$RequirePeerCertificate);

                [string]$ClientResult = @($ClientShell.EndInvoke($AsyncResult))[0];
            } finally {
                $Listener.Stop();
                $ClientShell.Dispose();
            }

            return @{
                'Server' = $ServerResult;
                'Client' = $ClientResult;
            };
        }

        $script:IcingaCA     = New-TestCertificate -Subject 'Icinga CA' -IsCA -NotBeforeDays -60 -NotAfterDays 365;
        $script:RogueCA      = New-TestCertificate -Subject 'Icinga CA' -IsCA -NotBeforeDays -60 -NotAfterDays 365;
        $script:AgentCert    = New-TestCertificate -Subject 'icinga-agent' -Issuer $script:IcingaCA;
        $script:MasterCert   = New-TestCertificate -Subject 'icinga-master' -Issuer $script:IcingaCA;
        $script:OtherCert    = New-TestCertificate -Subject 'other-agent' -Issuer $script:IcingaCA;
        $script:ExpiredCert  = New-TestCertificate -Subject 'icinga-master' -Issuer $script:IcingaCA -NotBeforeDays -30 -NotAfterDays -1;
        $script:RogueCert    = New-TestCertificate -Subject 'icinga-master' -Issuer $script:RogueCA;
        $script:SelfSigned   = New-TestCertificate -Subject 'icinga-master';
        $script:CAPublicOnly = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($script:IcingaCA.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert));
    }

    AfterAll {
        foreach ($Cert in @($script:IcingaCA, $script:RogueCA, $script:AgentCert, $script:MasterCert, $script:OtherCert, $script:ExpiredCert, $script:RogueCert, $script:SelfSigned, $script:CAPublicOnly)) {
            if ($null -ne $Cert) {
                $Cert.Dispose();
            }
        }
        $env:ProgramData                          = $script:OriginalProgramData;
        $Global:IcingaForWindows.Protected.OSType = $script:OriginalOsType;
    }

    Context 'Test-TlsPeerCertificate' {
        It 'rejects an anonymous peer without certificate' {
            (& $script:IcingaModule { param ($CA); Test-TlsPeerCertificate -Certificate $null -CACertificate $CA -AllowedNames @('icinga-master'); } $script:CAPublicOnly) | Should -BeFalse;
        }

        It 'rejects every peer when no CA certificate is available' {
            (& $script:IcingaModule { param ($Peer); Test-TlsPeerCertificate -Certificate $Peer -CACertificate $null -AllowedNames @('icinga-master'); } $script:MasterCert) | Should -BeFalse;
        }

        It 'accepts a CA-signed peer whose CN is an allowed endpoint (case-insensitive)' {
            (& $script:IcingaModule { param ($Peer, $CA); Test-TlsPeerCertificate -Certificate $Peer -CACertificate $CA -AllowedNames @('ICINGA-MASTER'); } $script:MasterCert $script:CAPublicOnly) | Should -BeTrue;
        }

        It 'rejects a CA-signed peer whose CN is not an allowed endpoint' {
            (& $script:IcingaModule { param ($Peer, $CA); Test-TlsPeerCertificate -Certificate $Peer -CACertificate $CA -AllowedNames @('icinga-master'); } $script:OtherCert $script:CAPublicOnly) | Should -BeFalse;
        }

        It 'rejects every peer when the allowed name list is empty' {
            (& $script:IcingaModule { param ($Peer, $CA); Test-TlsPeerCertificate -Certificate $Peer -CACertificate $CA -AllowedNames @(); } $script:MasterCert $script:CAPublicOnly) | Should -BeFalse;
        }

        It 'rejects a peer signed by a foreign CA with an identical subject' {
            (& $script:IcingaModule { param ($Peer, $CA); Test-TlsPeerCertificate -Certificate $Peer -CACertificate $CA -AllowedNames @('icinga-master'); } $script:RogueCert $script:CAPublicOnly) | Should -BeFalse;
        }

        It 'rejects a self-signed peer certificate with an allowed CN' {
            (& $script:IcingaModule { param ($Peer, $CA); Test-TlsPeerCertificate -Certificate $Peer -CACertificate $CA -AllowedNames @('icinga-master'); } $script:SelfSigned $script:CAPublicOnly) | Should -BeFalse;
        }

        It 'rejects a peer presenting the CA certificate itself' {
            (& $script:IcingaModule { param ($Peer, $CA); Test-TlsPeerCertificate -Certificate $Peer -CACertificate $CA -AllowedNames @('Icinga CA'); } $script:CAPublicOnly $script:CAPublicOnly) | Should -BeFalse;
        }

        It 'rejects an expired CA-signed peer certificate' {
            (& $script:IcingaModule { param ($Peer, $CA); Test-TlsPeerCertificate -Certificate $Peer -CACertificate $CA -AllowedNames @('icinga-master'); } $script:ExpiredCert $script:CAPublicOnly) | Should -BeFalse;
        }
    }

    Context 'Open-SSLStream mutual TLS handshake over loopback' {
        It 'rejects an anonymous client during the handshake (no client certificate)' {
            $Result = Invoke-TestServerHandshake -ServerCertificate $script:AgentCert -CACertificate $script:CAPublicOnly -AllowedNames @('icinga-master') -RequirePeerCertificate;

            $Result['Server'] | Should -Be 1155;
            $Result['Client'] | Should -Be 'Rejected';
        }

        It 'rejects a client certificate signed by a foreign CA' {
            $Result = Invoke-TestServerHandshake -ServerCertificate $script:AgentCert -ClientCertificate $script:RogueCert -CACertificate $script:CAPublicOnly -AllowedNames @('icinga-master') -RequirePeerCertificate;

            $Result['Server'] | Should -Be 1155;
            $Result['Client'] | Should -Be 'Rejected';
        }

        It 'rejects a CA-signed client certificate whose CN is not a configured endpoint' {
            $Result = Invoke-TestServerHandshake -ServerCertificate $script:AgentCert -ClientCertificate $script:OtherCert -CACertificate $script:CAPublicOnly -AllowedNames @('icinga-master') -RequirePeerCertificate;

            $Result['Server'] | Should -Be 1155;
            $Result['Client'] | Should -Be 'Rejected';
        }

        It 'accepts a CA-signed client certificate of a configured endpoint' {
            $Result = Invoke-TestServerHandshake -ServerCertificate $script:AgentCert -ClientCertificate $script:MasterCert -CACertificate $script:CAPublicOnly -AllowedNames @('icinga-master') -RequirePeerCertificate;

            $Result['Server'] | Should -Be 1156;
            $Result['Client'] | Should -Be 'Connected';
        }

        It 'fails closed with 1161 when peer authentication is required but no CA is available' {
            $Result = Invoke-TestServerHandshake -ServerCertificate $script:AgentCert -ClientCertificate $script:MasterCert -CACertificate $null -AllowedNames @('icinga-master') -RequirePeerCertificate;

            $Result['Server'] | Should -Be 1161;
            $Result['Client'] | Should -Be 'Rejected';
        }

        It 'keeps anonymous TLS for callers without -RequirePeerCertificate (REST API)' {
            $Result = Invoke-TestServerHandshake -ServerCertificate $script:AgentCert;

            $Result['Server'] | Should -Be 1156;
            $Result['Client'] | Should -Be 'Connected';
        }
    }

    Context 'Icinga CA trust anchor (ca.crt)' {
        BeforeEach {
            $env:ProgramData                          = Join-Path -Path $TestDrive -ChildPath ([System.Guid]::NewGuid().ToString());
            New-Item -Path $env:ProgramData -ItemType Directory -Force | Out-Null;
            # The ca.crt source is the only one on Linux and macOS
            $Global:IcingaForWindows.Protected.OSType = 'Linux';
        }

        AfterEach {
            $env:ProgramData                          = $script:OriginalProgramData;
            $Global:IcingaForWindows.Protected.OSType = $script:OriginalOsType;
        }

        It 'returns $null (50026) when ca.crt does not exist' {
            $Loaded = & $script:IcingaModule { Get-IcingaProtocolCACertificate; };
            $Loaded | Should -BeNullOrEmpty;
        }

        It 'returns $null (50027) when ca.crt is not a certificate' {
            [string]$CertDir = & $script:IcingaModule { Get-ModuleCertificateDirectory; };
            New-Item -Path $CertDir -ItemType Directory -Force | Out-Null;
            Set-Content -Path (Join-Path -Path $CertDir -ChildPath 'ca.crt') -Value 'not a certificate';

            $Loaded          = & $script:IcingaModule { Get-IcingaProtocolCACertificate; };
            $Loaded | Should -BeNullOrEmpty;
        }

        It 'loads the ca.crt written by Import-IcingaCertAuthority (UTF-8 with byte order mark)' {
            Import-IcingaCertAuthority -Certificate (ConvertTo-TestPem -Certificate $script:IcingaCA) | Out-Null;
            $Loaded = & $script:IcingaModule { Get-IcingaProtocolCACertificate; };

            $Loaded               | Should -Not -BeNullOrEmpty;
            $Loaded.Thumbprint    | Should -Be $script:IcingaCA.Thumbprint;
            $Loaded.HasPrivateKey | Should -BeFalse;
            $Loaded.Dispose();
        }
    }

    Context 'Icinga CA trust anchor (Windows certificate store)' {
        BeforeEach {
            $env:ProgramData                          = Join-Path -Path $TestDrive -ChildPath ([System.Guid]::NewGuid().ToString());
            New-Item -Path $env:ProgramData -ItemType Directory -Force | Out-Null;
            $Global:IcingaForWindows.Protected.OSType = 'Windows';
        }

        AfterEach {
            $env:ProgramData                          = $script:OriginalProgramData;
            $Global:IcingaForWindows.Protected.OSType = $script:OriginalOsType;
        }

        # Cert:\CurrentUser\My stands in for Cert:\LocalMachine\Root: it needs no elevation and, unlike the
        # CurrentUser Root store, adding a certificate does not open a confirmation dialog
        It 'loads the Icinga CA from the store, ignores other subjects and returns no private key' -Skip:(-not $script:IsWindowsHost) {
            $Store     = [System.Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser');
            $Unrelated = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($script:AgentCert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert));
            $Store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite);

            try {
                $Store.Add($script:CAPublicOnly);
                $Store.Add($Unrelated);

                $Loaded = & $script:IcingaModule { Get-IcingaProtocolCACertificate -StoreName 'My' -StoreLocation 'CurrentUser'; };

                $Loaded               | Should -Not -BeNullOrEmpty;
                $Loaded.Thumbprint    | Should -Be $script:IcingaCA.Thumbprint;
                $Loaded.HasPrivateKey | Should -BeFalse;
                $Loaded.Dispose();
            } finally {
                $Store.Remove($script:CAPublicOnly);
                $Store.Remove($Unrelated);
                $Store.Close();
                $Store.Dispose();
                $Unrelated.Dispose();
            }
        }

        It 'prefers a valid Icinga CA over an expired one and the newest among valid ones' -Skip:(-not $script:IsWindowsHost) {
            $Store   = [System.Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser');
            $OlderCA = New-TestCertificate -Subject 'Icinga CA' -IsCA -NotBeforeDays -120 -NotAfterDays 365;
            $Expired = New-TestCertificate -Subject 'Icinga CA' -IsCA -NotBeforeDays -10 -NotAfterDays -1;
            $Older   = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($OlderCA.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert));
            $Stale   = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($Expired.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert));
            $Store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite);

            try {
                $Store.Add($Older);
                $Store.Add($Stale);
                $Store.Add($script:CAPublicOnly);

                $Loaded = & $script:IcingaModule { Get-IcingaProtocolCACertificate -StoreName 'My' -StoreLocation 'CurrentUser'; };

                $Loaded.Thumbprint | Should -Be $script:IcingaCA.Thumbprint;
                $Loaded.Dispose();
            } finally {
                foreach ($Cert in @($Older, $Stale, $script:CAPublicOnly)) {
                    $Store.Remove($Cert);
                }
                $Store.Close();
                $Store.Dispose();
                foreach ($Cert in @($OlderCA, $Expired, $Older, $Stale)) {
                    $Cert.Dispose();
                }
            }
        }

        It 'falls back to ca.crt when the store is not available' -Skip:(-not $script:IsWindowsHost) {
            [string]$CertDir = & $script:IcingaModule { Get-ModuleCertificateDirectory; };
            New-Item -Path $CertDir -ItemType Directory -Force | Out-Null;
            Set-Content -Path (Join-Path -Path $CertDir -ChildPath 'ca.crt') -Value (ConvertTo-TestPem -Certificate $script:IcingaCA);

            # OpenExistingOnly: a store which does not exist fails to open and is never created
            $Loaded          = & $script:IcingaModule { Get-IcingaProtocolCACertificate -StoreName 'IcingaForWindowsPesterMissing' -StoreLocation 'CurrentUser'; };

            $Loaded            | Should -Not -BeNullOrEmpty;
            $Loaded.Thumbprint | Should -Be $script:IcingaCA.Thumbprint;
            $Loaded.Dispose();
        }

        It 'returns $null (50026) when neither the store nor ca.crt hold the Icinga CA' -Skip:(-not $script:IsWindowsHost) {
            $Loaded = & $script:IcingaModule { Get-IcingaProtocolCACertificate -StoreName 'IcingaForWindowsPesterMissing' -StoreLocation 'CurrentUser'; };
            $Loaded | Should -BeNullOrEmpty;
        }
    }
}
