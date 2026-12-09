<#
.SYNOPSIS
Starts a background loop that reads JSON-RPC framed messages from an established TCP/SSL connection and queues them for worker processing.

.DESCRIPTION
Start-IcingaProtocolSocketReader initializes and manages reading from a provided System.Net.Sockets.TcpClient. It performs the mutual TLS handshake, registers incoming peers in the module's global connection state only after they are authenticated (Add-IcingaProtocolClient), releases the pending handshake slot of the listener (Remove-IcingaProtocolPendingHandshake), spawns a heartbeat sender thread, optionally sends an initial Hello when acting as a client, and then continuously reads from the associated SSL stream. Incoming data is assembled into framed JSON-RPC messages (using a length-prefixed framing scheme), complete messages are enqueued for worker processing, and partial messages are preserved between reads. The reader loop runs until the TCP connection becomes invalid or an unrecoverable read error occurs; on exit, the connection is closed and the reader thread is stopped.

.PARAMETER Client
| Name   | Type                         | Description                                                                | Default |
|--------|------------------------------|----------------------------------------------------------------------------|---------|
| Client | System.Net.Sockets.TcpClient | Established TCP connection to read from. Required; null causes early exit. | $null   |

.PARAMETER Endpoint
| Name     | Type          | Description                                                                    | Default |
|----------|---------------|--------------------------------------------------------------------------------|---------|
| Endpoint | System.String | Endpoint name used for SSL authentication with the IcingaProtocol certificate. | $null   |

.PARAMETER IsClient
| Name     | Type                                         | Description                                                      | Default |
|----------|----------------------------------------------|------------------------------------------------------------------|---------|
| IsClient | System.Management.Automation.SwitchParameter | When set, the reader sends an initial Hello after TLS handshake. | $false  |

.PARAMETER HandshakeId
| Name        | Type          | Description                                                                          | Default |
|-------------|---------------|--------------------------------------------------------------------------------------|---------|
| HandshakeId | System.String | Pending handshake id from Add-IcingaProtocolPendingHandshake (incoming connections). | $null   |

.OUTPUTS
None -- Enqueues parsed JSON-RPC payloads for worker processing and updates global connection state.

.EXAMPLE
PS> New-Thread -Command 'Start-IcingaProtocolSocketReader' -Parameters @{ '-Client' = $client; '-HandshakeId' = $HandshakeId } -Start

Starts the socket reader for an accepted TcpClient in server role (pending handshake tracked by the listener).

.EXAMPLE
PS> New-Thread -Command 'Start-IcingaProtocolSocketReader' -Parameters @{ '-Client' = $client; 'IsClient' = $true; 'Endpoint' = 'icinga-master' } -Start

Starts the socket reader for an outbound client connection and sends the initial Hello.

.NOTES
Every connection is mutually authenticated before any data is read: the remote
certificate must chain up to the Icinga CA (Get-IcingaProtocolCACertificate) and
its common name must be a configured endpoint name (incoming connections) or the
dialed endpoint name (outgoing connections). Without an Icinga CA or configured
endpoints, every connection is closed (fail closed).
Incoming connections arrive with a HandshakeId from the listener: the slot is
released right after the handshake (successful or not), and the listener closes
the socket if the handshake exceeds Config.HandshakeTimeout.
Updates global state under $Global:IcingaForWindows.Private.TCP (client, stream, LastWorkerId).
Uses a 4096-byte read buffer per iteration. Partial frames are accumulated and passed back
to Read-IcingaRPCMessage on subsequent reads. Heartbeat and writer threads are started via
New-Thread before the read loop begins.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Start-IcingaProtocolSocketReader()
{
    param (
        [System.Net.Sockets.TcpClient]$Client = $null,
        [string]$Endpoint                     = $null,
        [switch]$IsClient                     = $false,
        [string]$HandshakeId                  = $null
    );

    # Validate parameters
    if ($null -eq $Client) {
        Remove-IcingaProtocolPendingHandshake -HandshakeId $HandshakeId | Out-Null;
        Write-LoggingEntry -Message 'Please provide a valid TcpClient to read from' -Level 'Error';
        # Stop the current thread
        Stop-Thread -ThreadId (Get-ThreadId);
        return;
    }

    # Make sure we set the Icinga Protocol certificate for this thread instance
    $Global:IcingaForWindows.Private.TCP.Certificate = Get-TlsCertificate -TlsCertConfig $Global:IcingaForWindows.Public.IcingaProtocol.Config.TlsCertConfig;

    # Security boundary: every Icinga Protocol connection is mutually authenticated. The remote certificate
    # must be signed by the pinned Icinga CA and its CN must be a configured endpoint. Incoming peers may be
    # any configured endpoint, outgoing connections must reach exactly the endpoint we dialed.
    $GlobalVariable                                  = Get-GlobalRuntimeVariable;
    $IcingaCA                                        = Get-IcingaProtocolCACertificate;
    [array]$PeerNames                                = @();

    if ($IsClient) {
        $PeerNames = @($Endpoint);
    } else {
        $EndpointConfig = $GlobalVariable.Public.IcingaProtocol.Config.Endpoints;

        # Endpoints is a hashtable when created in-memory and a PSCustomObject when read from Connection.json
        if ($EndpointConfig -is [System.Collections.IDictionary]) {
            $PeerNames = @($EndpointConfig.Keys);
        } elseif ($null -ne $EndpointConfig) {
            $PeerNames = @($EndpointConfig.PSObject.Properties | ForEach-Object { $_.Name; });
        }
    }

    # Fail closed: without a trust anchor or allowed peer names no peer can be authenticated
    if ($null -eq $IcingaCA -or $PeerNames.Count -eq 0) {
        if ($PeerNames.Count -eq 0) {
            Write-FunctionReturnValue -ReturnValue 'IcingaProtocolPeerNamesEmpty' -Data @{ 'Endpoint' = $Endpoint; 'IsClient' = [bool]$IsClient; } | Out-Null;
        }
        if ($null -ne $IcingaCA) {
            $IcingaCA.Dispose();
        }
        $Client.Close();
        Remove-IcingaProtocolPendingHandshake -HandshakeId $HandshakeId | Out-Null;
        # Stop the current thread
        Stop-Thread -ThreadId (Get-ThreadId);
        return;
    }

    # The remote address is no longer readable once a failed handshake closed the socket
    [string]$RemoteAddress = '';
    try {
        $RemoteAddress = $Client.Client.RemoteEndPoint.Address.ToString();
    } catch {
        $RemoteAddress = '';
    }

    try {
        # Update the global TCP client and stream for reading
        [int]$HandshakeResult = Update-TCPConnection `
            -Client $Client `
            -Endpoint $Endpoint `
            -IsClient:$IsClient `
            -RequirePeerCertificate `
            -PeerCACertificate $IcingaCA `
            -AllowedPeerNames $PeerNames;
    } finally {
        # The CA is only required during the handshake
        $IcingaCA.Dispose();
        $IcingaCA = $null;
        # Free the pending handshake slot of incoming connections (no-op for outgoing ones). If the listener
        # already evicted it (timeout or limit), it also closed the socket and the handshake failed above.
        Remove-IcingaProtocolPendingHandshake -HandshakeId $HandshakeId | Out-Null;
    }

    if ($HandshakeResult -ne $GlobalVariable.Public.ReturnCodes.TlsHandshakeSuccessful.Code) {
        # Stop the current thread
        Stop-Thread -ThreadId (Get-ThreadId);
        return;
    }

    # First check if we have a valid connection
    if (-not (Test-TCPConnection)) {
        Write-LoggingEntry -Message 'A client is not connected which should not be present' -Level 'Error';
        # Stop the current thread
        Stop-Thread -ThreadId (Get-ThreadId);
        return;
    }

    # Incoming peers are registered only now that they are authenticated, so unauthenticated connections can never
    # occupy (or replace) the connection entry of a parent. Outgoing connections are registered by the connector.
    if (-not $IsClient) {
        Add-IcingaProtocolClient -Address $RemoteAddress -TcpClient $Client | Out-Null;
    }

    # Start the heartbeat sender in a separate thread
    New-Thread -Command 'Start-IcingaProtocolHeartbeat' -Parameters @{
        '-TcpClient' = $Global:IcingaForWindows.Private.TCP.Client;
        '-SslStream' = $Global:IcingaForWindows.Private.TCP.Stream;
    } -Start;

    # Start the writer thread for this connection
    New-Thread -Command 'Start-IcingaProtocolSocketWriter' -Parameters @{
        '-TcpClient' = $Global:IcingaForWindows.Private.TCP.Client;
        '-SslStream' = $Global:IcingaForWindows.Private.TCP.Stream;
    } -Start -WaitForJobs;

    # Always send Hello and Certificate Request on connection, regardless of incoming or outgoing
    Send-IcingaProtocolHello;
    Send-IcingaProtocolCertificateRequest;

    # Create read buffer and variables
    $Global:IcingaForWindows.Private.TCP.LastWorkerId = -1;
    [int]$BufferSize                                  = 4096;
    [System.Text.StringBuilder]$JSONRPCBuffer         = New-Object System.Text.StringBuilder;
    [byte[]]$bytes                                    = New-Object byte[] $BufferSize;

    # Start reading from the socket as long as the connection is valid
    while (Test-ThreadRunning -CheckTcpConnection) {
        try {
            # Read data from the SSL stream if available
            if ($Global:IcingaForWindows.Private.TCP.Stream.CanRead -and $Global:IcingaForWindows.Private.TCP.Client.GetStream().DataAvailable) {

                # Read data into buffer
                $ReadBytes = $Global:IcingaForWindows.Private.TCP.Stream.Read($bytes, 0, $BufferSize);
                if ($ReadBytes -gt 0) {
                    # Expand the JSONRPCBuffer with the newly read data
                    [void]$JSONRPCBuffer.Append([System.Text.Encoding]::UTF8.GetString($bytes, 0, $ReadBytes));

                    # Parse complete messages from buffer
                    Read-IcingaRPCMessage -Buffer $JSONRPCBuffer;
                }
                $ReadBytes = $null;
                continue;
            }
        } catch {
            Write-LoggingEntry -Message "Error reading from SSL stream" -Level 'Error' -Data @{ 'ExceptionMessage' = $_.Exception.Message; };
            break;
        }
    }
}
