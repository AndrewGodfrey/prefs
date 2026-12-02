# Claude Code's session logs, read for the harness registry's claude entry (harnesses_prefs.ps1): the adapters
# through which pl gets a session's picker info and model.

# A session's info, or $null when it has no log. The log is <projectsRoot>/<project dir>/<sid>.jsonl; searching
# every project dir avoids reimplementing Claude Code's cwd→dirname rule, and the files are sync-backed, so
# cross-machine sessions count too.
function getClaudeSessionInfo([string] $sessionId, [string] $projectsRoot = "$home/.claude/projects") {
    $jsonl = @(Get-ChildItem -Path "$projectsRoot/*/$sessionId.jsonl" -File -ErrorAction Ignore) | Select-Object -First 1
    if (-not $jsonl) { return $null }
    return [pscustomobject]@{
        sid        = $sessionId
        path       = $jsonl.FullName
        lastActive = $jsonl.LastWriteTime
        summary    = getClaudeSessionSummary $jsonl
    }
}

# Session title for picker display, from Claude Code's sessions-index.json cache (may be missing or stale):
# summary → firstPrompt (truncated) → the session id.
function getClaudeSessionSummary($jsonlItem) {
    $indexPath = Join-Path $jsonlItem.DirectoryName 'sessions-index.json'
    $indexEntry = $null
    if (Test-Path -LiteralPath $indexPath) {
        try {
            $index = Get-Content $indexPath -Raw | ConvertFrom-Json
            $indexEntry = @($index.entries | Where-Object { $_.sessionId -eq $jsonlItem.BaseName }) | Select-Object -First 1
        } catch { }
    }
    if ($indexEntry -and $indexEntry.summary) { return $indexEntry.summary }
    if ($indexEntry -and $indexEntry.firstPrompt) {
        $fp = $indexEntry.firstPrompt
        if ($fp.Length -gt 60) { return $fp.Substring(0, 57) + '...' }
        return $fp
    }
    return $jsonlItem.BaseName
}

# The last assistant message's model, skipping the '<synthetic>' ones Claude Code writes for messages no model
# produced; $null when none says. Unverified against a real log as of 2026-12-01: the machine it was written on
# had none. Select-String finds the candidate lines without parsing the whole log as JSON.
function getClaudeSessionModel([string] $path) {
    $lines = @(Select-String -LiteralPath $path -Pattern '"type":\s*"assistant"' -ErrorAction Ignore)
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        try { $event = $lines[$i].Line | ConvertFrom-Json } catch { continue }
        if ($event.type -ne 'assistant') { continue }
        $model = $event.message.model
        if ($model -and $model -ne '<synthetic>') { return [string] $model }
    }
    return $null
}
