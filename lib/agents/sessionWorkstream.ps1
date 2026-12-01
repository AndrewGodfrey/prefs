# Each agent session's workstream id, for agent-statusline.ps1 to show. A session gets one when its
# agent runs pathbin/Set-SessionWorkstreamId.ps1: the CLI harnesses give an agent no way to change its
# own session name. Several sessions can share one workstream id. The id is a field of the session's
# record, which sessionRecord/sessionRecord.py owns.
. "$PSScriptRoot/agentHarnesses.ps1"

$script:sessionWorkstreamMaxLength = 40

# Where every session's record lives, as an absolute path.
function Get-SessionWorkstreamDir {
    [IO.Path]::GetFullPath("$PSScriptRoot/../../auto/sessionWorkstreams")
}

function Test-AgentSessionId([string] $SessionId) {
    $SessionId -match '^[A-Za-z0-9_-]+$'
}

function Set-SessionWorkstreamId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)] [AllowEmptyString()] [string] $WorkstreamId,
        [string] $SessionId = (Get-CurrentAgentSessionId),
        [string] $WorkstreamDir = (Get-SessionWorkstreamDir)
    )
    if (-not $SessionId) { throw "No session id: pass -SessionId, or run inside an agent session." }

    $dir = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($WorkstreamDir)
    # `--opt=value`, so that an empty id (which clears it) survives native-argument passing.
    $out = python "$PSScriptRoot/sessionRecord/sessionRecord.py" set $SessionId "--workstream-id=$WorkstreamId" --dir $dir 2>&1
    if ($LASTEXITCODE -ne 0) { throw "sessionRecord.py set failed: $($out -join "`n")" }
}

# Reads the record directly. A sessionRecord.py call would add ~50 ms to each statusline refresh, which
# already takes ~700 ms, mostly the profiled pwsh start (measured 2026-11-30). Returns '' rather than
# throwing: a statusline shows what it can.
function Read-SessionWorkstreamId([string] $SessionId, [string] $WorkstreamDir = (Get-SessionWorkstreamDir)) {
    if (-not (Test-AgentSessionId $SessionId)) { return '' }
    $jsonFile = Join-Path $WorkstreamDir "$SessionId.json"
    # The legacy form, the id alone. sessionRecord.py's _from_txt says when it can go.
    $txtFile  = Join-Path $WorkstreamDir "$SessionId.txt"
    if (Test-Path -LiteralPath $jsonFile) {
        try {
            $record = Get-Content -LiteralPath $jsonFile -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        } catch { return '' }
        if ($record -isnot [hashtable]) { return '' }
        $text = $record['workstreamId']
        if ($text -isnot [string]) { return '' }
    } elseif (Test-Path -LiteralPath $txtFile) {
        $text = Get-Content -LiteralPath $txtFile -Raw -ErrorAction SilentlyContinue
    } else {
        return ''
    }
    if (-not $text) { return '' }
    $line = ($text -split '\r?\n')[0] -replace '[\x00-\x1f\x7f]', ''
    if ($line.Length -gt $script:sessionWorkstreamMaxLength) {
        $line = $line.Substring(0, $script:sessionWorkstreamMaxLength - 3) + '...'
    }
    $line
}
