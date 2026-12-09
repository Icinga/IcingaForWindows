<#
.SYNOPSIS
Releases or evicts a pending (not yet authenticated) Icinga Protocol TLS handshake

.DESCRIPTION
Remove-IcingaProtocolPendingHandshake removes an entry registered by
Add-IcingaProtocolPendingHandshake from
$Global:IcingaForWindows.Public.IcingaProtocol.PendingHandshakes.

Without -Reason, the entry is released: Start-IcingaProtocolSocketReader calls
this once the TLS handshake finished (successful or not), the socket itself is
left untouched. With -Reason, the pending handshake is evicted by the listener
(Timeout, AddressLimit or GlobalLimit): the TcpClient is closed as well, which
aborts the blocking AuthenticateAsServer() call of the affected socket reader
thread.

Removal is atomic and idempotent: if the reader released the entry while the
listener evicts it (or vice versa), only the first caller succeeds and the
socket is never closed after a successful handshake released its entry.

.PARAMETER HandshakeId
| Name        | Type          | Description                                        | Default |
|-------------|---------------|----------------------------------------------------|---------|
| HandshakeId | System.String | Id returned by Add-IcingaProtocolPendingHandshake. | $null   |

.PARAMETER Reason
| Name   | Type          | Description                                                                          | Default |
|--------|---------------|--------------------------------------------------------------------------------------|---------|
| Reason | System.String | Empty to release the entry, Timeout, AddressLimit or GlobalLimit to evict and close. | ''      |

.OUTPUTS
System.Boolean -- $true if the entry was removed by this call, $false if it did
not exist (already released or evicted, empty id, or an outgoing connection).

.EXAMPLE
PS> Remove-IcingaProtocolPendingHandshake -HandshakeId $HandshakeId

Releases the pending handshake after the socket reader finished the TLS handshake.

.EXAMPLE
PS> Remove-IcingaProtocolPendingHandshake -HandshakeId $HandshakeId -Reason 'Timeout'

Closes the TCP connection of a stalled handshake and removes it (logged as 50032).

.NOTES
Called from the listener thread (evictions) and from socket reader threads
(releases). Releases are logged as 50031 (Debug), timeouts as 50032 and limit
evictions as 50033 (Warning).

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Remove-IcingaProtocolPendingHandshake()
{
    param (
        [string]$HandshakeId = $null,
        [string]$Reason      = ''
    );

    # Outgoing connections are never tracked as pending handshake
    if ([string]::IsNullOrEmpty($HandshakeId)) {
        return $false;
    }

    $Pending = (Get-GlobalRuntimeVariable).Public.IcingaProtocol.PendingHandshakes;
    $Removed = $null;

    if ($null -eq $Pending -or -not $Pending.TryRemove($HandshakeId, [ref]$Removed)) {
        return $false;
    }

    [hashtable]$LogData = @{
        'HandshakeId' = $HandshakeId;
        'Address'     = $Removed['Address'];
        'Seconds'     = [System.Math]::Round(([datetime]::UtcNow - [datetime]$Removed['Started']).TotalSeconds, 2);
        'Reason'      = $Reason;
    };

    if ([string]::IsNullOrEmpty($Reason)) {
        return (Write-FunctionReturnValue -ReturnValue 'IcingaProtocolHandshakeReleased' -Data $LogData -OverrideReturn $true);
    }

    # Eviction: closing the socket aborts the blocking TLS handshake on the socket reader thread
    try {
        $Removed['Client'].Close();
    } catch {
        [void]$_;
    }

    if ($Reason -eq 'Timeout') {
        return (Write-FunctionReturnValue -ReturnValue 'IcingaProtocolHandshakeTimedOut' -Data $LogData -OverrideReturn $true);
    }

    return (Write-FunctionReturnValue -ReturnValue 'IcingaProtocolHandshakeEvicted' -Data $LogData -OverrideReturn $true);
}
