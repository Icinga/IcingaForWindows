<#
.SYNOPSIS
Tracks an unauthenticated incoming Icinga Protocol connection until its TLS handshake finished

.DESCRIPTION
Add-IcingaProtocolPendingHandshake is called by Start-IcingaProtocolListener for
every accepted TCP connection before the socket reader thread is started. The
peer is not authenticated at this point, so the number and the duration of such
pending TLS handshakes are bounded to protect the shared thread pool:

1. Pending handshakes older than Config.HandshakeTimeout seconds are closed.
2. If the source address already has Config.MaxPendingHandshakesPerAddress
   pending handshakes, its oldest one is closed.
3. If Config.MaxPendingHandshakes pending handshakes exist in total, the oldest
   one is closed.
4. The new connection is registered and a handshake id is returned, which the
   socket reader passes to Remove-IcingaProtocolPendingHandshake once the
   handshake finished.

The oldest handshake is evicted instead of rejecting the new connection, so an
attacker cannot lock out legitimate parents by merely holding slots: a
legitimate handshake completes within milliseconds, while the attacker would
have to keep opening new connections faster than that. Closing the TcpClient
aborts the blocking AuthenticateAsServer() call of the affected socket reader.

.PARAMETER Address
| Name    | Type          | Description                                       | Default |
|---------|---------------|---------------------------------------------------|---------|
| Address | System.String | Remote IP address of the accepted TCP connection. | $null   |

.PARAMETER TcpClient
| Name      | Type                         | Description                                        | Default |
|-----------|------------------------------|----------------------------------------------------|---------|
| TcpClient | System.Net.Sockets.TcpClient | Accepted, not yet authenticated TCP client object. | $null   |

.OUTPUTS
System.String -- The handshake id (GUID) of the registered pending handshake,
or $null when Address or TcpClient is missing (50005 IcingaClientAddingFailed).

.EXAMPLE
PS> $HandshakeId = Add-IcingaProtocolPendingHandshake -Address '192.0.2.10' -TcpClient $Client

Registers the accepted connection as pending TLS handshake and returns its id.

.NOTES
Only the listener thread registers new entries, socket reader threads only
remove their own entry, so the limits can never be exceeded. The limits are
read from $Global:IcingaForWindows.Public.IcingaProtocol.Config
(MaxPendingHandshakes = 16, MaxPendingHandshakesPerAddress = 2,
HandshakeTimeout = 10 seconds); missing or invalid values fall back to these
defaults. Timed out handshakes are logged as 50032, evicted ones as 50033.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Add-IcingaProtocolPendingHandshake()
{
    param (
        [string]$Address                         = $null,
        [System.Net.Sockets.TcpClient]$TcpClient = $null
    );

    if ([string]::IsNullOrEmpty($Address) -or $null -eq $TcpClient) {
        return (Write-FunctionReturnValue -ReturnValue 'IcingaClientAddingFailed' -Data @{ 'Address' = $Address; 'TcpClient' = $TcpClient; } -OverrideReturn $null);
    }

    $GlobalVariable = Get-GlobalRuntimeVariable;
    $Config         = $GlobalVariable.Public.IcingaProtocol.Config;

    if ($null -eq $GlobalVariable.Public.IcingaProtocol.PendingHandshakes) {
        $GlobalVariable.Public.IcingaProtocol.PendingHandshakes = New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string, object]';
    }

    $Pending             = $GlobalVariable.Public.IcingaProtocol.PendingHandshakes;
    [int]$MaxPending     = 16;
    [int]$MaxPerAddress  = 2;
    [int]$TimeoutSeconds = 10;
    [datetime]$Now       = [datetime]::UtcNow;
    [string]$HandshakeId = [System.Guid]::NewGuid().ToString();

    # Missing (older configuration objects) or invalid limits fall back to the defaults above
    if ([int]$Config.MaxPendingHandshakes -gt 0) {
        $MaxPending = [int]$Config.MaxPendingHandshakes;
    }
    if ([int]$Config.MaxPendingHandshakesPerAddress -gt 0) {
        $MaxPerAddress = [int]$Config.MaxPendingHandshakesPerAddress;
    }
    if ([int]$Config.HandshakeTimeout -gt 0) {
        $TimeoutSeconds = [int]$Config.HandshakeTimeout;
    }

    # 1. Close every pending handshake which exceeded the deadline (slow or stalled peers)
    foreach ($Entry in $Pending.ToArray()) {
        if (($Now - [datetime]$Entry.Value['Started']).TotalSeconds -ge $TimeoutSeconds) {
            Remove-IcingaProtocolPendingHandshake -HandshakeId $Entry.Key -Reason 'Timeout' | Out-Null;
        }
    }

    # 2. Per-address limit: evict the oldest pending handshakes of this source address
    [array]$AddressEntries = @($Pending.ToArray() | Where-Object { $_.Value['Address'] -eq $Address } | Sort-Object -Property { [datetime]$_.Value['Started'] });
    for ($i = 0; $i -le ($AddressEntries.Count - $MaxPerAddress); $i++) {
        Remove-IcingaProtocolPendingHandshake -HandshakeId $AddressEntries[$i].Key -Reason 'AddressLimit' | Out-Null;
    }

    # 3. Global limit: evict the oldest pending handshakes of all addresses
    [array]$AllEntries = @($Pending.ToArray() | Sort-Object -Property { [datetime]$_.Value['Started'] });
    for ($i = 0; $i -le ($AllEntries.Count - $MaxPending); $i++) {
        Remove-IcingaProtocolPendingHandshake -HandshakeId $AllEntries[$i].Key -Reason 'GlobalLimit' | Out-Null;
    }

    # 4. Register the new connection; the socket reader releases it once the TLS handshake finished
    [void]$Pending.TryAdd(
        $HandshakeId,
        @{
            'Address' = $Address;
            'Client'  = $TcpClient;
            'Started' = $Now;
        }
    );

    return (
        Write-FunctionReturnValue `
            -ReturnValue 'IcingaProtocolHandshakeRegistered' `
            -Data @{ 'Address' = $Address; 'HandshakeId' = $HandshakeId; 'PendingHandshakes' = $Pending.Count; } `
            -OverrideReturn $HandshakeId
    );
}
