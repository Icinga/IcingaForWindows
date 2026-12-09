<#
.SYNOPSIS
Validates the status of an Icinga protocol TCP client for the specified address

.DESCRIPTION
Test-IcingaProtocolClientStatus examines the global Icinga for Windows protocol connection table to determine whether a TCP client for the provided Address is present and connected. If Address is null or empty, the function returns an invalid-address result. If a connection entry exists, the function checks the client object and its Connected property and returns a corresponding status. If no entry exists, the function returns a created status without modifying the connection table: entries are only registered by Add-IcingaProtocolClient once an outgoing connection exists or an incoming peer completed the mutual TLS handshake, so unauthenticated peers can never occupy an entry.

.PARAMETER Address
| Name    | Type          | Description                                                                   | Default |
|---------|---------------|-------------------------------------------------------------------------------|---------|
| Address | System.String | IP address string used to look up the client in the global connections table. | $null   |

.OUTPUTS
PSCustomObject -- Standardized result object from Write-FunctionReturnValue.
Possible tokens: IcingaAddressInvalid, IcingaClientReplaced, IcingaClientConnected, IcingaClientCreated.

.EXAMPLE
PS> Test-IcingaProtocolClientStatus -Address '10.0.0.5'

Checks the connection table for the given address and returns the appropriate status token.

.EXAMPLE
PS> Test-IcingaProtocolClientStatus

Returns IcingaAddressInvalid when no Address is provided.

.NOTES
- Side effects: none; the connection table is only read. Called by the listener before the TLS
    handshake, so it must never register unauthenticated peers.
- Precondition: $Global:IcingaForWindows.Public.IcingaProtocol.Connections must be an initialized hashtable or dictionary-like object that supports ContainsKey() and indexing.
- The function relies on client objects exposing a Connected property to determine connectivity.

SPDX-FileCopyrightText: 2026 Icinga GmbH <https://icinga.com>
SPDX-License-Identifier: GPL-3.0-or-later
#>
function Test-IcingaProtocolClientStatus()
{
    param (
        [string]$Address = $null
    );

    # If no client is provided, return true - we cannot use this object
    if ([string]::IsNullOrEmpty($Address)) {
        return (Write-FunctionReturnValue -ReturnValue 'IcingaAddressInvalid');
    }

    # Check if we have an existing connection entry for this client
    if ($Global:IcingaForWindows.Public.IcingaProtocol.Connections.ContainsKey($Address)) {
        # Check if the client object is still valid and present
        $KnownTcpClient    = $Global:IcingaForWindows.Public.IcingaProtocol.Connections[$Address];

        [bool]$IsConnected = $false;
        if ($null -ne $KnownTcpClient -and $null -ne $KnownTcpClient.Client -and $KnownTcpClient.Connected) {
            try {
                # In .NET, TcpClient.Connected only reflects the state of the last I/O operation.
                # Check Poll for SelectRead with Available == 0 to detect if remote socket was closed/disconnected.
                if (-not ($KnownTcpClient.Client.Poll(0, [System.Net.Sockets.SelectMode]::SelectRead) -and $KnownTcpClient.Client.Available -eq 0)) {
                    $IsConnected = $true;
                }
            } catch {
                $IsConnected = $false;
            }
        }

        if (-not $IsConnected) {
            return (Write-FunctionReturnValue -ReturnValue 'IcingaClientReplaced' -Data @{ 'Address' = $Address; });
        } else {
            # Client is still valid
            return (Write-FunctionReturnValue -ReturnValue 'IcingaClientConnected' -Data @{ 'Address' = $Address; });
        }
    }

    # No existing entry: the caller may connect. Entries are only created by Add-IcingaProtocolClient once a
    # connection exists (outgoing) or the peer is authenticated (incoming), never for unauthenticated peers
    return (Write-FunctionReturnValue -ReturnValue 'IcingaClientCreated' -Data @{ 'Address' = $Address; });
}
