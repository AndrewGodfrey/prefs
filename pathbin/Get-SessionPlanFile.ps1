# Prints the current agent session's active plan: the one its record names. Prints nothing when there's none.
[CmdletBinding()]
param(
    [string] $SessionId,
    [string] $WorkstreamDir
)
. "$PSScriptRoot/../lib/agents/sessionWorkstream.ps1"
if (-not $WorkstreamDir) { $PSBoundParameters.Remove('WorkstreamDir') | Out-Null }
if (-not $SessionId) { $PSBoundParameters.Remove('SessionId') | Out-Null }
Get-SessionPlanFile @PSBoundParameters
