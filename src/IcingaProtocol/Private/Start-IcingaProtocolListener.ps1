<#
.SYNOPSIS
Starts the Icinga protocol TCP listener and accepts incoming client connections.

.DESCRIPTION
Start-IcingaProtocolListener opens a TCP listener on the configured ListenAddress and
ListenPort via Open-TCPSocket and enters a continuous loop to accept and validate
incoming TCP clients. For each accepted connection it validates the client via
Test-IcingaProtocolClientStatus, closes duplicate or invalid connections, tracks the
still unauthenticated peer via Add-IcingaProtocolPendingHandshake (bounded number and
duration of pending TLS handshakes, oldest ones are evicted) and spawns a dedicated
socket reader thread with Start-IcingaProtocolSocketReader via New-Thread. The peer
is registered as Icinga client only after it completed the mutual TLS handshake
inside the socket reader. The loop never pauses on its own (Test-ThreadRunning -NoSleep,
New-Thread -NoStartDelay), so the accept rate is not artificially capped while
unauthenticated peers flood the port. Exceptions per iteration
are caught and logged to keep the listener loop alive. The function runs until the
hosting process is stopped and must always be started in a background thread.

.OUTPUTS
None -- Side-effect driven: opens a network listener, updates global state, writes log entries and spawns threads.

.EXAMPLE
PS> New-Thread -Command 'Start-IcingaProtocolListener' -Start

Starts the TCP listener in a dedicated background thread using the module thread helper.

.NOTES
Configuration is read from $Global:IcingaForWindows.Public.IcingaProtocol.Config.ListenAddress
and ListenPort. The function is intentionally long-running and blocking; always run it in a
background thread. Requires Open-TCPSocket, Close-TCPConnection, Test-IcingaProtocolClientStatus,
Add-IcingaProtocolPendingHandshake, Remove-IcingaProtocolPendingHandshake, New-Thread,
Start-IcingaProtocolSocketReader and Write-LoggingEntry. The handshake limits are read from
Config.MaxPendingHandshakes, Config.MaxPendingHandshakesPerAddress and Config.HandshakeTimeout.
Exceptions are caught per iteration to keep the listener loop alive.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Start-IcingaProtocolListener()
{
    # Fetch the Tls certificate
    $TlsCert = Get-TlsCertificate -TlsCertConfig $Global:IcingaForWindows.Public.IcingaProtocol.Config.TlsCertConfig;

    # Open a TCP socket to listen for incoming connections
    Open-TCPSocket `
        -Address $Global:IcingaForWindows.Public.IcingaProtocol.Config.ListenAddress `
        -Port $Global:IcingaForWindows.Public.IcingaProtocol.Config.ListenPort `
        -TlsCertificate $TlsCert `
        -Start;

    Write-LoggingEntry -Message 'Icinga Protocol Listener started, waiting for incoming connections' -Level 'Debug' -Data @{ 'ListenAddress' = $Global:IcingaForWindows.Public.IcingaProtocol.Config.ListenAddress; 'ListenPort' = $Global:IcingaForWindows.Public.IcingaProtocol.Config.ListenPort; 'Listener' = $Global:IcingaForWindows.Private.TCP.Listener; };

    # AcceptTcpClient() blocks until a peer connects, so the loop needs no additional pause (-NoSleep). Any fixed
    # delay per accepted connection caps the accept rate and lets a connection flood starve legitimate parents
    while (Test-ThreadRunning -NoSleep) {
        try {
            $Global:IcingaForWindows.Private.TCP.Client = $Global:IcingaForWindows.Private.TCP.Listener.AcceptTcpClient();
            Set-ThreadProcessing;

            # Validate the accepted client
            if ($null -eq $Global:IcingaForWindows.Private.TCP.Client) {
                Write-LoggingEntry -Message 'Failed to accept incoming TCP connection' -Level 'Error';
                continue;
            }
            Write-LoggingEntry -Message 'Accepted new connection from' -Level 'Info' -Data @{ 'Client' = $Global:IcingaForWindows.Private.TCP.Client; };

            [string]$RemoteAddress = $Global:IcingaForWindows.Private.TCP.Client.Client.RemoteEndPoint.Address.ToString();

            # Check the client connection status and validate if we are maybe already connected
            [decimal]$TestStatus   = Test-IcingaProtocolClientStatus -Address $RemoteAddress;

            # Only connect and create a new connection if we do not have a valid existing one
            if ($TestStatus -ne $Global:IcingaForWindows.Public.ReturnCodes.IcingaClientCreated.Code -and $TestStatus -ne $Global:IcingaForWindows.Public.ReturnCodes.IcingaClientReplaced.Code) {
                Close-TCPConnection;
                continue;
            }

            # Security boundary: the peer is not authenticated yet. Track it as pending TLS handshake, which bounds the
            # number (per source address and in total) and the duration of unauthenticated connections, so they cannot
            # exhaust the shared thread pool. The peer is registered as Icinga client (Add-IcingaProtocolClient) only
            # after a successful mutual TLS handshake inside Start-IcingaProtocolSocketReader.
            [string]$HandshakeId = Add-IcingaProtocolPendingHandshake -Address $RemoteAddress -TcpClient $Global:IcingaForWindows.Private.TCP.Client;

            if ([string]::IsNullOrEmpty($HandshakeId)) {
                Close-TCPConnection;
                continue;
            }

            try {
                # Start the socket reader in a new thread; it releases the pending handshake once the TLS handshake finished.
                # -NoStartDelay: return immediately to AcceptTcpClient() instead of pausing 500 ms per connection
                New-Thread -Command 'Start-IcingaProtocolSocketReader' -Parameters @{ '-Client' = $Global:IcingaForWindows.Private.TCP.Client; '-HandshakeId' = $HandshakeId; } -Start -NoStartDelay;
            } catch {
                Remove-IcingaProtocolPendingHandshake -HandshakeId $HandshakeId | Out-Null;
                Close-TCPConnection;
                throw;
            }
        } catch {
            Write-LoggingEntry -Message 'Exception caught in Icinga Protocol Listener: {0}' -Level 'Error' -Data @{ 'ExceptionMessage' = $_.Exception.Message; };
        } finally {
            $RemoteAddress = $null;
            $HandshakeId   = $null;
        }
    }

    Close-TCPSocket;
}
