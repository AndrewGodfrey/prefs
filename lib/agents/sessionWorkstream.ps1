# Each agent session's workstream id, for agent-statusline.ps1 to show. A session gets one when its
# agent runs pathbin/Set-SessionFocus.ps1: the CLI harnesses give an agent no way to change its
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

# Records what the session is about: the plan it works on, its workstream id, the session it continues (an id
# or a unique prefix, whose plan and workstream id it copies), or any of them ('' clears one). Changing or
# clearing a value the record already holds needs -Replace (sessionRecord.py's `focus`). Outputs the CLI's
# note when a continued session had nothing to copy.
function Set-SessionFocus {
    [CmdletBinding()]
    param(
        [string] $PlanFile,
        [AllowEmptyString()] [string] $WorkstreamId,
        [AllowEmptyString()] [string] $ContinuedFrom,
        [switch] $Replace,
        [string] $SessionId = (Get-CurrentAgentSessionId),
        [string] $WorkstreamDir = (Get-SessionWorkstreamDir)
    )
    if (-not $SessionId) { throw "No session id: pass -SessionId, or run inside an agent session." }

    # `--opt=value`, so that an empty value (which clears it) survives native-argument passing.
    $fieldArgs = @()
    if ($PSBoundParameters.ContainsKey('PlanFile')) {
        if ($PlanFile) { $PlanFile = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($PlanFile) }
        $fieldArgs += "--plan-file=$PlanFile"
    }
    if ($PSBoundParameters.ContainsKey('WorkstreamId')) { $fieldArgs += "--workstream-id=$WorkstreamId" }
    if ($PSBoundParameters.ContainsKey('ContinuedFrom')) { $fieldArgs += "--continued-from=$ContinuedFrom" }
    if ($Replace) { $fieldArgs += '--replace' }
    invokeSessionRecordCli 'focus' $SessionId $PSCmdlet.GetUnresolvedProviderPathFromPSPath($WorkstreamDir) $fieldArgs
}

# Sets the fields given, leaving the record's others alone. Invoke-AgentSession.ps1 seeds a session's
# record with it at launch.
function Set-SessionRecord {
    [CmdletBinding()]
    param(
        [string] $PlanFile,
        [string] $Harness,
        [string] $SessionId = (Get-CurrentAgentSessionId),
        [string] $WorkstreamDir = (Get-SessionWorkstreamDir)
    )
    if (-not $SessionId) { throw "No session id: pass -SessionId, or run inside an agent session." }

    $fieldArgs = @()
    if ($PlanFile) { $fieldArgs += "--plan-file=$PlanFile" }
    if ($Harness)  { $fieldArgs += "--harness=$Harness" }
    invokeSessionRecordCli 'set' $SessionId $PSCmdlet.GetUnresolvedProviderPathFromPSPath($WorkstreamDir) $fieldArgs
}

# Outputs what the CLI prints on success: nothing, or a note for the user.
function invokeSessionRecordCli([string] $verb, [string] $sessionId, [string] $dir, [string[]] $fieldArgs) {
    $out = python "$PSScriptRoot/sessionRecord/sessionRecord.py" $verb $sessionId @fieldArgs --dir $dir 2>&1
    if ($LASTEXITCODE -ne 0) { throw "sessionRecord.py $verb failed: $($out -join "`n")" }
    $out
}

# Reads the record directly. A sessionRecord.py call would add ~50 ms to each statusline refresh, which
# already takes ~700 ms, mostly the profiled pwsh start (measured 2026-11-30). Returns '' rather than
# throwing: a statusline shows what it can.
function Read-SessionWorkstreamId([string] $SessionId, [string] $WorkstreamDir = (Get-SessionWorkstreamDir)) {
    if (-not (Test-AgentSessionId $SessionId)) { return '' }
    # The legacy form, the id alone. sessionRecord.py's _from_txt says when it can go.
    $txtFile  = Join-Path $WorkstreamDir "$SessionId.txt"
    if (Test-Path -LiteralPath (Join-Path $WorkstreamDir "$SessionId.json")) {
        $text = (readSessionRecord $SessionId $WorkstreamDir)?['workstreamId']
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

# The session's active plan: the one its record names (cl records the plan pl launched it with), else nothing.
# Reads the record directly, for the statusline's sake (see Read-SessionWorkstreamId); sessionRecord.py's
# plan_file is the Python equivalent.
function Get-SessionPlanFile {
    [CmdletBinding()]
    param(
        [string] $SessionId = (Get-CurrentAgentSessionId),
        [string] $WorkstreamDir = (Get-SessionWorkstreamDir)
    )
    if (-not (Test-AgentSessionId $SessionId)) { return }
    $planFile = (readSessionRecord $SessionId $WorkstreamDir)?['planFile']
    if ($planFile -is [string] -and $planFile) { $planFile }
}

# The session's .json record as a hashtable; $null when it has none, or it's unreadable or not an object.
function readSessionRecord([string] $sessionId, [string] $dir) {
    $jsonFile = Join-Path $dir "$sessionId.json"
    if (-not (Test-Path -LiteralPath $jsonFile)) { return $null }
    try {
        $record = Get-Content -LiteralPath $jsonFile -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    } catch { return $null }
    if ($record -is [hashtable]) { $record } else { $null }
}
