# Sets fields of the current agent session's record (prefs/lib/agents/sessionRecord), leaving the others alone.
# Usage: Set-SessionRecord -PlanFile 'C:/path/to/plan.md' [-Harness copilot]
[CmdletBinding()]
param(
    [string] $PlanFile,
    [string] $Harness,
    [string] $SessionId,
    [string] $WorkstreamDir
)
. "$PSScriptRoot/../lib/agents/sessionWorkstream.ps1"
if (-not $WorkstreamDir) { $PSBoundParameters.Remove('WorkstreamDir') | Out-Null }
if (-not $SessionId) { $PSBoundParameters.Remove('SessionId') | Out-Null }
Set-SessionRecord @PSBoundParameters
