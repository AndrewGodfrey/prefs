# Launch-Plan.ps1  (alias: pl)
# Interactive launcher for plan-based agent sessions (Claude Code and GitHub Copilot).
# Plan lifecycle state lives in plan-file frontmatter (Get-PlanState/Set-PlanState); the local db
# only associates plans with sessions and a cwd. Enter is state-driven; after a session exits, pl
# returns to its TUI with freshly resolved state, and auto-launches the next phase when the session
# handed off and moved the plan's state.
#
# Design: see docs/Launch-Plan.md

param([switch] $NoSyncBackedWarning)

$dbPath = "$home/prat/auto/context/db.json"

. "$home/prat/lib/agents/PlanState.ps1"
. "$home/prat/lib/agents/agentHarnesses.ps1"
. "$home/prat/lib/agents/sessionWorkstream.ps1"

# Per-launch wall-clock cap for a branch-review launch, in seconds. Bounds a single launch itself,
# which the run's preflight budgets (50-launch, 12-hour) do not. Sized for a slow local model
# finishing a step rather than a cloud round trip.
$script:branchReviewLaunchTimeoutSeconds = 3 * 60 * 60

# The exit code a timed-out launch reports, in place of the child's real one. Distinct from any exit
# code a child can carry (0..65535, plus 1 from a launch that never started), so the loop can tell a
# timeout apart from a real crash.
$script:launchTimeoutSentinel = -2147483648

# What pl memoizes; see the function each one names.
function resetLauncherMemos {
    $script:harnessDescriptorsMemo = $null   # getHarnessDescriptors
    $script:syncPathConfigMemo     = $null   # getSyncPath
    $script:modelListMemo          = $null   # getModelTable
    $script:sessionCache           = @{}     # getCachedSessionInfo
    $script:sessionCacheSeen       = $null   # beginSessionCacheRound
}
resetLauncherMemos

function main {
    Import-Module "$home/prat/lib/PratBase/PratBase.psd1" -ErrorAction Ignore
    saveConsoleMode

    $lastPlan = $null
    while ($true) {
        $ctx = buildLauncherContext
        $lastPlan = runLauncher $ctx.db $ctx.liveSessionIds $ctx.orphans $ctx.crossFlags $ctx.notices $ctx.sessionHarness $lastPlan $ctx.runReport $script:lastLaunch
        $script:lastLaunch = $null
        if (-not $lastPlan) { return }
    }
}

function buildLauncherContext {
    $script:modelListMemo = @{}
    beginSessionCacheRound
    try {
        $db = loadLauncherDb $dbPath
        # Before the live scan: a live session whose record names a plan makes that plan live.
        attachSessionRecords $db (Get-SessionRecords)

        # For tracking, we arrange for the session id to be on the harness's command line.
        $liveSessionIds = [System.Collections.Generic.HashSet[string]]::new()
        $orphans        = [System.Collections.Generic.List[string]]::new()
        $sessionHarness = @{}
        foreach ($h in (getHarnessDescriptors)) {
            if (-not $h.liveProcessName) { continue }
            resolveHarnessSessions $db (getLiveSessionRecords $h.name $h.liveProcessName $h.liveCmdlineFilter) $liveSessionIds $orphans $sessionHarness ([bool] $h.liveCwdMatch)
        }

        saveDb $db $dbPath
        attachEntryInfo $db

        $notices = [System.Collections.Generic.List[string]]::new()

        $plansDir = getPlansDir
        if (-not $plansDir) {
            $notices.Add('No plans directory configured — O and R unavailable. Provide lib/agents/Get-PlansDir.ps1 in your de repo.')
        } else {
            $orphaned = @(getOrphanedCompanions $plansDir)
            if ($orphaned.Count -gt 0) {
                $names = ($orphaned | ForEach-Object { Split-Path $_ -Leaf }) -join ', '
                $notices.Add("Companion file whose plan has gone — belongs in the plan's done dir: $names")
            }
        }

        $syncResult = getSyncPath
        $syncPath   = $syncResult.path
        if ($syncResult.notice -and -not $NoSyncBackedWarning) { $notices.Add($syncResult.notice) }
        $crossFlags = @()
        if ($syncPath) {
            updatePresenceFile $db $syncPath
            $crossFlags = getCrossMachineFlags $syncPath
        }

        return @{ db = $db; liveSessionIds = $liveSessionIds; orphans = $orphans; crossFlags = $crossFlags; notices = $notices
                  sessionHarness = $sessionHarness; runReport = (readRunReport) }
    } finally {
        $script:modelListMemo = $null
        endSessionCacheRound
    }
}

function loadLauncherDb([string] $path) {
    $db = [System.Collections.Generic.List[object]]::new()
    foreach ($item in (loadDb $path)) {
        if (Test-Path -LiteralPath $item.planFile) { $db.Add($item) }   # entries for deleted plan files are dropped
    }
    return ,$db
}

function attachEntryInfo($db) {
    foreach ($entry in $db) { updateEntryInfo $entry }
}

# Display-only fields on the in-memory entries (saveDb strips them): the frontmatter state, what Enter does
# (enterKind, see getEnterTarget), and enterRow, the row Enter launches with the launch widget set up on it, so the
# main screen can show and change its model.
function updateEntryInfo($entry) {
    $planState = Get-PlanState -PlanFile $entry.planFile
    $target    = getEnterTarget (getShownSessions $entry $planState)
    $widget    = newLaunchWidget $entry $null $planState.Workflow
    $row       = if ($target.kind -eq 'resume') { newSessionRow $entry $target.info $widget } else { @{ kind = 'fresh'; launchKey = 'Enter'; phase = (getLaunchPhase $planState 'Enter'); widget = $widget } }
    resetLaunchWidget $widget $row
    $entry | Add-Member -NotePropertyName state -NotePropertyValue $planState.State -Force
    $entry | Add-Member -NotePropertyName nextStep -NotePropertyValue $planState.First -Force
    $entry | Add-Member -NotePropertyName enterKind -NotePropertyValue $target.kind -Force
    $entry | Add-Member -NotePropertyName enterRow -NotePropertyValue $row -Force
}

# Re-run updateEntryInfo on the entries whose plan file was touched since it last recorded an mtime
# (a display-only _mt member, like state/nextStep), and record the new mtimes. Cheap per call: one
# Get-Item per entry (≈0.2 ms, versus ≈15 ms for the Get-PlanState parse updateEntryInfo runs, which
# also reads each row's session logs), so runLauncher can call it on every idle tick. Returns whether
# anything changed. The first call initializes every _mt without flagging a change — the initial
# render already reflects the context buildLauncherContext just read. A change re-reads the session records
# first: whatever changed the plan may have written one too (wrap-session's handedOff, a step).
function refreshIfChanged($db) {
    $touched = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $db) {
        $item = Get-Item -LiteralPath $entry.planFile -ErrorAction Ignore
        if (-not $item) { continue }
        if ($entry.PSObject.Properties['_mt'] -and $entry._mt -ne $item.LastWriteTime) { $touched.Add($entry) }
        $entry | Add-Member -NotePropertyName _mt -NotePropertyValue $item.LastWriteTime -Force
    }
    if (-not $touched.Count) { return $false }
    attachSessionRecords $db (Get-SessionRecords)
    $script:modelListMemo = @{}
    try {
        foreach ($entry in $touched) { updateEntryInfo $entry }
    } finally {
        $script:modelListMemo = $null
    }
    return $true
}

# Display-only (saveDb doesn't persist it): each entry's sessionRecords, session id → record, for the sessions pl
# lists under its plan. Those are the db's own (pl launched them; $null for one with no record) and every session
# whose record names the plan, wherever it was launched from. $records is Get-SessionRecords's.
# relatedSessionRecords, likewise: the sessions whose record lists the plan among its relatedPlans (Set-SessionFocus
# -RelatedPlan), and that aren't its own. They're kept apart, since getEntrySessionIds (the live scan, isLive) is
# for the plan's own sessions.
function attachSessionRecords($db, $records) {
    $byPlan    = @{}
    $byRelated = @{}
    foreach ($sid in $records.Keys) {
        $planFile = $records[$sid].planFile
        if ($planFile -is [string] -and $planFile) { addToPlanIndex $byPlan $planFile $sid }
        foreach ($related in @($records[$sid].relatedPlans)) {
            if ($related -is [string] -and $related) { addToPlanIndex $byRelated $related $sid }
        }
    }
    foreach ($entry in $db) {
        $key = (normalizePath $entry.planFile).ToLowerInvariant()
        $own = @{}
        foreach ($sid in @($entry.sessionIds | Where-Object { $_ })) { $own[$sid] = $records[$sid] }
        foreach ($sid in @($byPlan[$key])) { if ($sid) { $own[$sid] = $records[$sid] } }
        $related = @{}
        foreach ($sid in @($byRelated[$key])) { if ($sid -and -not $own.ContainsKey($sid)) { $related[$sid] = $records[$sid] } }
        $entry | Add-Member -NotePropertyName sessionRecords -NotePropertyValue $own -Force
        $entry | Add-Member -NotePropertyName relatedSessionRecords -NotePropertyValue $related -Force
    }
}

function addToPlanIndex($index, [string] $planFile, [string] $sid) {
    $key = (normalizePath $planFile).ToLowerInvariant()
    if (-not $index.ContainsKey($key)) { $index[$key] = [System.Collections.Generic.List[string]]::new() }
    $index[$key].Add($sid)
}

# The sessions pl lists under the entry's plan: the db's, then those only a record names (attachSessionRecords).
# The db's are read afresh, since a launch adds to them after the attach (getFreshSessionArgs).
function getEntrySessionIds($entry) {
    $ids = [System.Collections.Generic.List[string]]::new()
    foreach ($sid in @($entry.sessionIds) + @($entry.sessionRecords.Keys)) {
        if ($sid -and -not $ids.Contains($sid)) { $ids.Add($sid) }
    }
    return $ids.ToArray()
}

# A listed session's record: the attached one (its own or a related session's), else read now, for a session added
# since the attach.
function getEntrySessionRecord($entry, [string] $sid) {
    foreach ($attached in $entry.sessionRecords, $entry.relatedSessionRecords) {
        if ($null -ne $attached -and $attached.ContainsKey($sid)) { return $attached[$sid] }
    }
    return Get-SessionRecord -SessionId $sid
}

# The sessions listed under the entry's plan as related (attachSessionRecords), less any that became its own since.
function getRelatedSessionIds($entry) {
    $own = getEntrySessionIds $entry
    return @(@($entry.relatedSessionRecords.Keys) | Where-Object { $_ -and $_ -notin $own })
}

# The harness a session runs in: its record's (Invoke-AgentSession.ps1 seeds it), else the entry's, for a session
# whose record doesn't say (a bare launch's, or one from before records).
function getSessionHarness($entry, [string] $sid) {
    $harness = (getEntrySessionRecord $entry $sid).harness
    if ($harness) { return $harness }
    return $entry.harness
}

# Where a session's resume launches from: its record's launchCwd (Invoke-AgentSession.ps1 seeds it), else the entry's.
function getSessionCwd($entry, [string] $sid) {
    $cwd = (getEntrySessionRecord $entry $sid).launchCwd
    if ($cwd) { return $cwd }
    return $entry.cwd
}

# --- TUI ---

# Returns the launched plan's planFile after a cl launch (the caller rebuilds context and
# re-enters, restoring the selection), or $null on quit.
function runLauncher($db, $liveSessionIds, $orphans, $crossFlags, $notices, $sessionHarness, $initialPlanFile, $runReport = $null, $lastLaunch = $null) {
    $selected      = indexOfPlan $db $initialPlanFile
    $transientError = $null
    $dirty         = $true
    $moving        = $false   # M's move mode: ↑/↓ move the selected plan instead of the selection

    # Auto-launch: the last session exited and moved the plan to a new phase, and it handed off.
    $autoLaunched = tryAutoLaunch $db $selected $liveSessionIds $orphans $crossFlags $notices $runReport $lastLaunch
    if ($autoLaunched) { return $autoLaunched }

    while ($true) {
        # Idle refresh: a plan changed by a session, by hand, or on another machine shows a stale
        # state/nextStep until the next render, so poll the plan-file mtimes each tick and mark the
        # screen dirty when one moved.
        if (refreshIfChanged $db) { $dirty = $true }
        if ($dirty) {
            renderList $db $selected $liveSessionIds $orphans $crossFlags $notices $transientError $runReport $moving
            $transientError = $null
            $dirty = $false
        }
        # Poll for a key instead of blocking: a blocking ReadKey can't act on what the idle refresh
        # learns between keys, so the loop has to give up blocking either way. 100 ms — one mtime pass
        # per tick is ≈2.7 ms over a 12-entry db (≈0.2 ms/entry, measured), so ~2.7% idle CPU and a
        # change lands within a tick.
        $key = $null
        while (-not $key) {
            if ([Console]::KeyAvailable) { $key = [Console]::ReadKey($true) } else { Start-Sleep -Milliseconds 100 }
        }
        # Every consumed key re-renders next pass — navigation, an action's own redraw, or an error
        # line. Set here, before the handler, so a handler that throws (swallowed below) still
        # re-renders its transient error, as the blocking loop did.
        $dirty = $true
        $errCountBefore = $Error.Count
        try {
        if ($moving) {
            # Each move is saved as it happens, so ending the mode has nothing left to write.
            switch ($key.Key) {
                'UpArrow'   { $selected = moveEntry $db $selected -1; saveDb $db $dbPath }
                'DownArrow' { $selected = moveEntry $db $selected 1; saveDb $db $dbPath }
                { $_ -in 'M', 'Enter', 'Escape' } { $moving = $false }
            }
        } else {
        switch ($key.Key) {
            { $_ -in 'M', 'm' } { if ($db.Count -gt 1) { $moving = $true } }
            'UpArrow'   { $selected = if ($selected -gt 0) { $selected - 1 } else { [Math]::Max(0, $db.Count - 1) } }
            'DownArrow' { $selected = if ($selected -lt ($db.Count - 1)) { $selected + 1 } else { 0 } }
            'Enter' {
                if ($db.Count -gt 0) {
                    [Console]::Clear()
                    if (launchFromMain $db $db[$selected] $liveSessionIds) { return $db[$selected].planFile }
                }
            }
            'Tab' {
                if ($db.Count -gt 0) {
                    [Console]::Clear()
                    if (openProject $db $db[$selected] $liveSessionIds) { return $db[$selected].planFile }
                }
            }
            'LeftArrow'  { if ($db.Count -gt 0) { $null = cycleEntryModel $db[$selected] -1 (isLive $db[$selected] $liveSessionIds) } }
            'RightArrow' { if ($db.Count -gt 0) { $null = cycleEntryModel $db[$selected] 1 (isLive $db[$selected] $liveSessionIds) } }
            { $_ -in 'N', 'n' } {
                if ($db.Count -gt 0) {
                    $transientError = getHandOffRefusal $db[$selected]
                    if (-not $transientError) {
                        [Console]::Clear()
                        if (launchFromMain $db $db[$selected] $liveSessionIds -HandOff) { return $db[$selected].planFile }
                    }
                }
            }
            { $_ -in 'P', 'p' } {
                if ($db.Count -gt 0) {
                    [Console]::Clear()
                    if (openProject $db $db[$selected] $liveSessionIds 'P') { return $db[$selected].planFile }
                }
            }
            { $_ -in 'D', 'd' } {
                if ($db.Count -gt 0) {
                    [Console]::Clear()
                    if (openProject $db $db[$selected] $liveSessionIds 'D') { return $db[$selected].planFile }
                }
            }
            { $_ -in 'O', 'o' } {
                [Console]::Clear()
                if (openUntracked $db) { return $db[$db.Count - 1].planFile }
            }
            { $_ -in 'R', 'r' } {
                [Console]::Clear()
                registerProject $db $orphans $liveSessionIds $sessionHarness
            }
            { $_ -in 'S', 's' } {
                if ($db.Count -gt 0) {
                    if (isLive $db[$selected] $liveSessionIds) {
                        $transientError = 'Cannot change state of a live session — exit the agent first.'
                    } else {
                        changeState $db $db[$selected]
                    }
                }
            }
            { $_ -in 'W', 'w' } {
                if ($db.Count -gt 0) {
                    if (isLive $db[$selected] $liveSessionIds) {
                        $transientError = 'Cannot change workflow of a live session — exit the agent first.'
                    } else {
                        changeWorkflow $db $db[$selected]
                    }
                }
            }
            { $_ -in 'H', 'h' } {
                if ($db.Count -gt 0) {
                    if (isLive $db[$selected] $liveSessionIds) {
                        $transientError = 'Cannot change harness of a live session — exit the agent first.'
                    } else {
                        changeHarness $db $db[$selected]
                        updateEntryInfo $db[$selected]   # the row's model list follows the harness
                    }
                }
            }
            { $_ -in 'V', 'v' } {
                if ($db.Count -gt 0) { openInEditor $db[$selected].planFile }
            }
            { $_ -in 'C', 'c' } {
                if ($db.Count -gt 0) {
                    if (isLive $db[$selected] $liveSessionIds) {
                        $transientError = 'Cannot close a live session — exit the agent first.'
                    } else {
                        closeEntry $db $selected $dbPath
                        if ($selected -ge $db.Count) { $selected = [Math]::Max(0, $db.Count - 1) }
                    }
                }
            }
            { $_ -in 'Q', 'q', 'Escape' } { [Console]::Clear(); return $null }
        }
        }
        } catch {
            # Swallowed here — surfaced via the $Error-based check below, which also catches
            # non-terminating errors (e.g. from Get-ChildItem) that never reach this catch.
        } finally {
            $newErrors = getNewErrorRecords $errCountBefore
            if ($newErrors.Count -gt 0) {
                appendErrorLog $newErrors
                $transientError = "$($newErrors.Count) error(s) during that action — see $(getErrorLogPath)"
            }
        }
    }
}

# [C] close: archives the entry's own sessions (so a reader of their lifecycle state sees the plan closed), then drops the
# entry and saves the db. Errors from Set-SessionLifecycle propagate before anything is dropped, so the entry stays
# for a retry; runLauncher's error check reports them.
function closeEntry($db, [int] $index, [string] $path) {
    $ids = @(getEntrySessionIds $db[$index])
    if ($ids) { $null = Set-SessionLifecycle -State archived -Target $ids }
    $db.RemoveAt($index)
    saveDb $db $path
}

function displayState($entry) {
    $label = if ($entry.state) { Get-PlanStageLabel $entry.state } else { $null }
    if ($label -and $entry.nextStep) { return "$($label): $($entry.nextStep)" }
    if ($label) { return $label }
    return '-'
}


# TUI selection restore: index of $planFile in the (possibly rebuilt) db; top of list if absent.
function indexOfPlan($db, [string] $planFile) {
    if ($planFile) {
        for ($i = 0; $i -lt $db.Count; $i++) {
            if ($db[$i].planFile -eq $planFile) { return $i }
        }
    }
    return 0
}

# M's move mode: moves the entry at $index one place up (-1) or down (+1) in the db, whose order is the main screen's,
# and returns its new index. At either end it stays put.
function moveEntry($db, [int] $index, [int] $direction) {
    $to = $index + $direction
    if ($to -lt 0 -or $to -ge $db.Count) { return $index }
    $entry = $db[$index]
    $db.RemoveAt($index)
    $db.Insert($to, $entry)
    return $to
}

# Pure: builds a row's two display lines, each truncated to fit $width. Line 1 is the plan's
# identity (name, padded to the widest name so names align), then the harness and model Enter would launch with;
# line 2 is where it's pointing (state + next step) plus the cross-machine flag, indented under the name. Keeps
# prefix/status untouched (fixed width) and lets renderList print each field in its own color.
function buildRowFields($entry, [bool] $isSelected, [bool] $live, [bool] $isCross, [int] $maxNameLen, [int] $width) {
    $prefix   = if ($isSelected) { '→ ' } else { '  ' }
    $marker   = getEnterMarker $entry $live
    $status   = $marker.PadRight(10)
    $planName = Split-Path $entry.planFile -Leaf
    $indent   = ' ' * ($prefix.Length + $status.Length)

    $nameBudget = [Math]::Max(0, $width - $prefix.Length - $status.Length)
    $nameField  = truncateLabel "  $($planName.PadRight($maxNameLen))" $nameBudget
    # A pick row's launch is set up in the picker, so it has no settings to show yet. A live row has no launch at all,
    # and its Enter target is worked out without the live session, so its settings needn't be that session's.
    $settings   = if (-not $live -and $entry.enterKind -in @('fresh', 'resume') -and $entry.enterRow) { "   $(getLaunchWidgetSettings $entry.enterRow.widget)" } else { '' }
    $modelField = truncateLabel $settings ([Math]::Max(0, $nameBudget - $nameField.Length))

    $crossField   = if ($isCross) { '  ⚠ other-machine' } else { '' }
    $detailBudget = [Math]::Max(0, $width - $indent.Length - $crossField.Length)
    $detail       = truncateLabel "  $(displayState $entry)" $detailBudget

    $statusFg = switch ($marker) { '[live]' { 'Green' } '[resume]' { 'Cyan' } '[hand off]' { 'Magenta' } '[pick]' { 'Yellow' } default { 'DarkGray' } }
    return @{ prefix = $prefix; status = $status; statusFg = $statusFg
              nameField = $nameField; modelField = $modelField; indent = $indent; detail = $detail; crossField = $crossField }
}

# What Enter does on a main-screen row: nothing while live ([live]), launch fresh, resume the one unspent session, or
# hand it off to a new session once its model was changed, or open the picker to choose among several ([pick]).
function getEnterMarker($entry, [bool] $live) {
    if ($live) { return '[live]' }
    if ($entry.enterKind -eq 'resume' -and $entry.enterRow -and (launchWidgetChanged $entry.enterRow.widget)) { return '[hand off]' }
    return "[$($entry.enterKind)]"
}

function renderList($db, $selected, $liveSessionIds, $orphans, $crossFlags, $notices, $transientError, $runReport = $null, [bool] $moving = $false) {
    clearConsole
    Write-Host '  Plan Launcher' -ForegroundColor Cyan
    Write-Host ''

    # A finished branch-review run leaves no other trace here: the plan file it ran to completion is
    # gone from the list below it, and a run that stopped mid-plan looks like any other row otherwise.
    # Yellow, not the launcher's cyan, so a run that just stopped stands out rather than blending in.
    foreach ($line in (getRunReportLines $runReport)) { Write-Host $line -ForegroundColor Yellow }
    if ($runReport) { Write-Host '' }

    if ($db.Count -eq 0) { Write-Host '  (no open plans — press O to open one)' -ForegroundColor DarkGray }

    $maxNameLen  = if ($db.Count -gt 0) { ($db | ForEach-Object { (Split-Path $_.planFile -Leaf).Length } | Measure-Object -Maximum).Maximum } else { 0 }

    $width = getConsoleWidth
    for ($i = 0; $i -lt $db.Count; $i++) {
        $entry   = $db[$i]
        $live    = isLive $entry $liveSessionIds
        $isCross = $crossFlags -contains $entry.planFile
        $nameFg  = if ($i -eq $selected) { 'White' } else { 'Gray' }
        # The marker is what Enter does (getEnterMarker).
        $f = buildRowFields $entry ($i -eq $selected) $live $isCross $maxNameLen $width
        if ($moving -and $i -eq $selected) { $f.prefix = '↕ ' }

        # Line 1: the plan's identity, and what Enter launches with. Line 2: where it's pointing, indented under the name.
        Write-Host -NoNewline $f.prefix
        Write-Host -NoNewline $f.status -ForegroundColor $f.statusFg
        Write-Host -NoNewline $f.nameField -ForegroundColor $nameFg
        Write-Host -NoNewline $f.modelField -ForegroundColor DarkGray
        Write-Host ''
        Write-Host -NoNewline $f.indent
        Write-Host -NoNewline $f.detail
        if ($f.crossField) { Write-Host -NoNewline $f.crossField -ForegroundColor Yellow }
        Write-Host ''
    }

    Write-Host ''
    if ($moving) {
        Write-Host '  Moving the selected plan:   [↑↓] move   [M/Enter/Esc] done' -ForegroundColor DarkCyan
    } else {
        $legend = formatKeyLegend @(
            ,@('[↑↓] navigate', '[M] move', '[Enter] launch')
            ,@('[Tab] sessions & options', '[N] hand off', '[P] plan', '[D] discuss', '[C] close', '[V] view file')
            ,@('[‹ ›] model', '[W] workflow', '[S] state', '[H] harness')
            ,@('[O] open another plan', '[R] register session')
            ,@('[Q] quit')
        )
        foreach ($line in $legend) { Write-Host $line -ForegroundColor DarkCyan }
    }

    if (($notices -and $notices.Count -gt 0) -or ($orphans -and $orphans.Count -gt 0)) {
        Write-Host ''
        foreach ($n in $notices) { Write-Host "  ⚠ $n" -ForegroundColor Yellow }
        if ($orphans -and $orphans.Count -gt 0) {
            Write-Host "  ⚠ Untracked session(s): $($orphans -join ', ')" -ForegroundColor Yellow
        }
    }
    if ($transientError) {
        Write-Host ''
        Write-Host "  ✗ $transientError" -ForegroundColor Red
    }
}

# Lays out a key legend's rows (each an array of cells) as lines whose columns line up: each column is padded to its
# widest cell across all rows, with 3 spaces between columns.
function formatKeyLegend($rows) {
    $widths = @()
    foreach ($row in $rows) {
        for ($c = 0; $c -lt $row.Count; $c++) {
            if ($c -ge $widths.Count) { $widths += 0 }
            $widths[$c] = [Math]::Max($widths[$c], $row[$c].Length)
        }
    }
    return @(foreach ($row in $rows) {
        ('  ' + (@(for ($c = 0; $c -lt $row.Count; $c++) { $row[$c].PadRight($widths[$c]) }) -join '   ')).TrimEnd()
    })
}

# --- Error diagnostics ---

# A key-handler action's own errors (thrown or merely written to the error stream) get wiped by the
# TUI's next screen clear before they can be read — logged here instead. Read with:
#   Get-Content (getErrorLogPath) -Tail 40
function getErrorLogPath { return "$home/prat/auto/context/launch-plan-errors.log" }

# $Error is newest-first; returns the records added since $priorCount, oldest-first.
function getNewErrorRecords([int] $priorCount) {
    if ($Error.Count -le $priorCount) { return @() }
    $records = @($Error.GetRange(0, $Error.Count - $priorCount))
    [array]::Reverse($records)
    return ,$records
}

function formatErrorRecord($errorRecord) {
    $ts    = Get-Date -Format 'o'
    $stack = if ($errorRecord.ScriptStackTrace) { "`n$($errorRecord.ScriptStackTrace)" } else { '' }
    return "[$ts] $($errorRecord.ToString())$stack"
}

function appendErrorLog($errorRecords, [string] $logPath = (getErrorLogPath)) {
    if (@($errorRecords).Count -eq 0) { return }
    $null = New-Item -ItemType Directory -Path (Split-Path $logPath) -Force
    # -Path, not -LiteralPath: LiteralPath skips provider-path normalization and drops a
    # multi-character PSDrive prefix (e.g. Pester's TestDrive:) when the target file is new.
    (@($errorRecords) | ForEach-Object { formatErrorRecord $_ }) -join "`n`n" | Add-Content -Path $logPath -Encoding UTF8
}

# --- Actions ---

# S is chiefly a repair tool for when something has gone wrong — normal state changes happen via
# the agent's state script during sessions. It doubles as the sanctioned lightweight advance
# gesture (S -> C) for skipping straight to ready-to-implement after a refine that needs no plan
# review; that path bypasses /wrap's planning-close reflect, so use it sparingly.
function changeState($db, $entry) {
    clearConsole
    Write-Host "  Change state: $(Split-Path $entry.planFile -Leaf)" -ForegroundColor Cyan
    Write-Host ''
    Write-Host "  Current state: $(displayState $entry)"
    Write-Host ''
    Write-Host '  New state:  [P] refining  [C] coding  [R] reviewing  [Esc] cancel'
    $key = readStateKey
    $newState = switch ($key.Key) {
        'P' { 'ready-to-refine' }
        'C' { 'ready-to-implement' }
        'R' { 'ready-for-user-review' }
        default { $null }
    }
    if ($newState -and $newState -ne $entry.state) {
        $null = Set-PlanState -PlanFile $entry.planFile -State $newState
        updateEntryInfo $entry
    }
}

# Offers every selected harness (via getHarnessDescriptors) that has a 'pickerKey' property.
function getHarnessPickerOptions {
    $options = [ordered]@{}
    foreach ($h in (getHarnessDescriptors)) {
        if ($h.pickerKey) { $options[$h.pickerKey] = $h.name }
    }
    return $options
}

function changeHarness($db, $entry) {
    $options = getHarnessPickerOptions

    clearConsole
    Write-Host "  Change harness: $(Split-Path $entry.planFile -Leaf)" -ForegroundColor Cyan
    Write-Host ''
    Write-Host "  Current harness: $($entry.harness)"
    Write-Host ''
    $menu = ($options.GetEnumerator() | ForEach-Object { "[$($_.Key)] $($_.Value)" }) -join '  '
    Write-Host "  New harness:  $menu  [Esc] cancel"
    $key = readStateKey
    $newHarness = $options[$key.Key.ToString().ToUpper()]
    if ($newHarness -and $newHarness -ne $entry.harness) {
        $entry.harness = $newHarness
        saveDb $db $dbPath
    }
}

# Writes the plan's workflow and, on the transition into branch-review, prompts for the commit grant
# (the grant persists in frontmatter, so it's only re-prompted on that transition). Shared by the
# main list's W screen and the launch picker's inline W field.
function writeWorkflow([string] $planFile, [string] $cwd, [string] $workflow) {
    $null = Set-PlanState -PlanFile $planFile -Workflow $workflow
    if ($workflow -eq 'branch-review') { setCommitGrant $planFile $cwd }
}

function changeWorkflow($db, $entry) {
    clearConsole
    Write-Host "  Change workflow: $(Split-Path $entry.planFile -Leaf)" -ForegroundColor Cyan
    Write-Host ''
    Write-Host "  Current workflow: $((Get-PlanState -PlanFile $entry.planFile).Workflow)"
    Write-Host ''
    Write-Host '  New workflow:  [T] tick-tock  [S] step-review  [B] branch-review  [G] commit grant  [Esc] cancel'
    $key = readStateKey
    if ($key.Key -eq 'G') {
        # The grant alone, for any workflow: under one, `/wrap` commits the unit (prat's plan-format skill).
        setCommitGrant $entry.planFile $entry.cwd
        return
    }
    $newWorkflow = switch ($key.Key) {
        'T' { 'tick-tock' }
        'S' { 'step-review' }
        'B' { 'branch-review' }
        default { $null }
    }
    if (-not $newWorkflow) { return }

    writeWorkflow $entry.planFile $entry.cwd $newWorkflow
}

# Prompts for the commit-grant's branch and repos. The branch default comes from what $cwd has
# checked out (inference), but is only ever written once the user confirms it by pressing Enter or
# types an override — the grant itself is always stated, never inferred outright. No branch (no
# default, nothing typed) writes no grant at all.
function setCommitGrant([string] $planFile, [string] $cwd) {
    $defaultBranch = if ($cwd) { getRepoBranch $cwd } else { $null }
    Write-Host ''
    $branchPrompt = if ($defaultBranch) { "  Branch [$defaultBranch]" } else { '  Branch' }
    $branch = Read-Host $branchPrompt
    if (-not $branch) { $branch = $defaultBranch }
    if (-not $branch) { return }

    $reposRaw = Read-Host '  Repos (comma-separated, e.g. prefs, prat)'
    $repos = @($reposRaw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })

    $null = Set-PlanState -PlanFile $planFile -CommitBranch $branch -CommitRepos $repos
}

# Which of the three ways of working the plan runs in decides where a run ends: tick-tock hands back
# at each phase boundary, step-review and branch-review carry on through it. An absent or
# unrecognized `workflow` is tick-tock — loosening what a session may do needs a value we recognize.
function endsRunAtPhaseBoundary([string] $workflow) {
    return $workflow -notin @('step-review', 'branch-review')
}

# The opening prompt for a fresh launch, keyed by phase — the word `getLaunchAction` derives from
# state, or the fixed phase `P` (`plan`) and `D` (`discuss`) launch with. `review` names the stored
# state and asks the agent to get oriented on the recent context before waiting; `discuss` asks it
# to read the plan and wait for questions, changing nothing about where the plan stands.
function getLaunchPrompt([string] $phase, [string] $planFile, [string] $workflow, [string] $state, [switch] $Headless) {
    $prompt = switch ($phase) {
        'plan'      { "Please work out what the steps should be in $planFile" }
        'refine'    {
            if (endsRunAtPhaseBoundary $workflow) { "Please refine the next step in $planFile" }
            else { "Please refine (if needed) and implement the next step in $planFile" }
        }
        'implement' { "Please do the next step in $planFile" }
        'review'    {
            "The plan, $planFile, is in $state state. Please read the plan, check you know where the recent context is, e.g. the last session and which commits in repos, then wait for the user's prompt."
        }
        'discuss'   { "Let's discuss the plan, $planFile. Please read it and then wait for my questions" }
        default     { throw "Unknown launch phase '$phase'" }
    }
    if ($Headless -and $phase -in @('refine', 'implement')) { return $prompt + ' ' + (getHeadlessSessionInstruction) }
    return $prompt
}

# The opening prompt for a session another hands off to (N). The full id lets the agent find
# the predecessor's record and log; the log path, when pl knows it, saves it the search.
function getContinuePrompt([string] $predecessorSid, [string] $planFile, [string] $logPath) {
    $prompt = "This session continues session $predecessorSid, which worked on the plan $planFile."
    if ($logPath) { $prompt += " Its log is $logPath." }
    return $prompt + ' Please get the gist of where it left off, then continue its work.'
}

# The one-step contract for a headless launch: a run is one step per session, so the session does the
# pointed-at step, wraps it in-session, and ends the turn - the loop reads the frontmatter it writes
# and launches the next step. Its closing text is only recovered from the session log unless the run
# report carries it, so it should name the reason it stopped, not narrate the work.
function getHeadlessSessionInstruction {
    return "This session is headless and works exactly one step: do the step the plan points at, then wrap it " +
           "in-session (mark its items done and advance the pointer). Do not start the next step. In branch-review, " +
           "the close is: set the state to ready-for-user-review, then invoke /wrap (the close arm cuts the step to " +
           "the done file and advances the pointer). A design step's deliverable is the design itself — once it is " +
           "written into the step body, the step is done; if it has an implement half, record it in the step body as " +
           "a follow-up. End the turn with a short closing message naming what you stopped on if anything went wrong."
}

# Pure: the phase a fresh launch from Enter enters (.intent), from the plan state — `P` and `D` override it with
# their own fixed phase instead. Whether Enter launches fresh at all is getEnterTarget's call.
# A file with no steps yet has nothing to refine, so it defaults to working the steps out;
# missing or unrecognized state on a file that has them is treated as ready-to-refine.
function getLaunchAction($planState) {
    $intent = switch ($planState.State) {
        'ready-to-implement'    { 'implement' }
        'ready-for-user-review' { 'review' }
        'ready-to-refine'       { 'refine' }
        # The user's checkpoint in tick-tock. Where the agent carries on past that boundary, this
        # state can only mean a session refined the step and stopped, so the default continues.
        'ready-for-refined-step-review' {
            if (endsRunAtPhaseBoundary $planState.Workflow) { 'review' } else { 'implement' }
        }
        default                 { if ($planState.HasSteps) { 'refine' } else { 'plan' } }
    }
    return @{ intent = $intent }
}
# Pure: the phase to auto-launch after a session exits, or $null. $lastLaunch is the launch that just returned
# (@{ planFile; launchedAt; state }), $entry the re-selected entry, $planState its current state, $live whether it
# has a live session. Returns (getLaunchAction $planState).intent when all of these hold:
# - $lastLaunch is for this entry's plan, and the entry isn't live.
# - $entry.enterKind is 'fresh'. Several unspent sessions (pick) are the user's to choose between.
# - The plan's state differs from $lastLaunch.state: the session moved the plan to a new phase.
# - The intent is 'refine' or 'implement'. 'review' stays a manual Enter.
# - One of the entry's sessionRecords has handedOff at or after $lastLaunch.launchedAt.
function getAutoLaunchPhase($lastLaunch, $entry, $planState, [bool] $live) {
    if (-not $lastLaunch) { return $null }
    if ($live) { return $null }
    if ($lastLaunch.planFile -ne $entry.planFile) { return $null }
    if ($entry.enterKind -ne 'fresh') { return $null }
    if ($planState.State -eq $lastLaunch.state) { return $null }
    $intent = (getLaunchAction $planState).intent
    if ($intent -notin @('refine', 'implement')) { return $null }
    $launchedUtc = $lastLaunch.launchedAt.ToUniversalTime()
    foreach ($record in $entry.sessionRecords.Values) {
        if ($record.handedOff) {
            $handedOffUtc = ([datetime] $record.handedOff).ToUniversalTime()
            if ($handedOffUtc -ge $launchedUtc) { return $intent }
        }
    }
    return $null
}

# By creating our own guid for fresh sessions, we can identify the corresponding process later.
# Mutates $entry.sessionIds so the new session is tracked immediately, without waiting for the next command-line scan.
function getFreshSessionArgs([string] $harness, $entry) {
    if ($harness -eq 'copilot') { return ,@() }
    $sid = [guid]::NewGuid().ToString()
    $entry.sessionIds = @($entry.sessionIds) + @($sid)
    return ,@('--session-id', $sid)
}

# Whether a session's work is done, so the picker doesn't start on it: it handed its work on to a later session
# (wrap-session), or every step it worked on has left the plan (/wrap cuts a closed step to the done file), or it was
# superseded: the plan's state changed ($stateChanged, Set-PlanState's stamp) after the session was last active
# ($lastActive, its log's mtime), so whatever moved the step on was another session or a hand edit. The session that
# made a change stays unspent: its log is written after the change. Steps match by their `Step N` label, so a renamed
# title still matches. A session with no step on record (no record, or one from before steps were recorded) is spent.
function sessionIsSpent($record, [string[]] $stepHeadings, [string] $stateChanged = $null, $lastActive = $null) {
    if (-not $record) { return $true }
    if ($record.handedOff) { return $true }
    $open = @($stepHeadings | ForEach-Object { Get-PlanStepId $_ })
    if (-not @($record.steps | Where-Object { (Get-PlanStepId $_) -in $open }).Count) { return $true }
    if ($stateChanged -and $lastActive) {
        $changedUtc = [datetime]::Parse($stateChanged, [cultureinfo]::InvariantCulture, 'AdjustToUniversal, AssumeUniversal')
        if (([datetime] $lastActive).ToUniversalTime() -lt $changedUtc) { return $true }
    }
    return $false
}

# The sessions a plan's launch offers: the 3 most recently active of its own (older ones stay listed, unshown), each
# with whether it's spent, then the 3 most recent related sessions (getRelatedSessionIds), marked `related` and
# always spent: one is the user's to pick, never Enter's, and sessionIsSpent can't judge it, since its steps are its
# own plan's and a step label like `Step 2` names no plan. Each is looked up through its own harness's adapter.
# Most recent first within each group.
function getShownSessions($entry, $planState) {
    $own     = getRecentSessionInfos $entry (getEntrySessionIds $entry)
    $related = getRecentSessionInfos $entry (getRelatedSessionIds $entry)
    # The leading comma keeps an empty result an empty array, rather than unrolling to $null.
    return ,@(
        foreach ($info in $own) {
            $record = getEntrySessionRecord $entry $info.sid
            @{ info = $info; related = $false
               spent = (sessionIsSpent $record $planState.StepHeadings $planState.StateChanged $info.lastActive) }
        }
        foreach ($info in $related) { @{ info = $info; related = $true; spent = $true } }
    )
}

# The 3 most recently active of $sids that their harness's adapter finds, most recent first.
function getRecentSessionInfos($entry, $sids) {
    $byHarness = [ordered]@{}
    foreach ($sid in $sids) {
        $harness = getSessionHarness $entry $sid
        if (-not $byHarness.Contains("$harness")) { $byHarness["$harness"] = [System.Collections.Generic.List[string]]::new() }
        $byHarness["$harness"].Add($sid)
    }
    $infos = @(foreach ($harness in $byHarness.Keys) { getSessionInfos $byHarness[$harness] -harness $harness -First 3 })
    return @($infos | Sort-Object lastActive -Descending | Select-Object -First 3)
}

# Pure: what Enter on the main screen does, given the shown sessions (getShownSessions). No unspent session: launch
# fresh. One: resume it. Several: which one is the user's call, so the picker opens.
function getEnterTarget($sessions) {
    $unspent = @($sessions | Where-Object { -not $_.spent })
    switch ($unspent.Count) {
        0       { return @{ kind = 'fresh'; info = $null } }
        1       { return @{ kind = 'resume'; info = $unspent[0].info } }
        default { return @{ kind = 'pick'; info = $null } }
    }
}

# A session row, for the picker or the main screen's Enter. It carries the session's own harness and launch cwd (from
# its record) and model (from its log), which the launch widget starts on and a resume launches with. -Related: a
# session that relates the plan (getShownSessions), which resumes under its own plan.
function newSessionRow($entry, $info, $widget, [switch] $Related) {
    $harness = getSessionHarness $entry $info.sid
    return @{ kind = 'session'; info = $info; harness = $harness; cwd = (getSessionCwd $entry $info.sid)
              model = getSessionModel $harness $info; widget = $widget; related = [bool] $Related }
}

# Session GUIDs in the rows don't identify the plan, and openUntracked shares the bare 'Open plan'
# title — disambiguate by naming the plan in the title line instead.
function getSessionPickerTitle([string] $planFile) {
    $name  = Split-Path $planFile -Leaf
    $title = getPlanTitle $planFile
    if ($title) { return "$name — $title" }
    return $name
}

# Whether a non-zero exit from a resumed session means the harness refused the resume, as opposed to
# running and then dying: a session that worked for an hour before hitting a provider error exits
# non-zero too, and that is the one most worth resuming again. A refused resume never writes to the
# session log, so the log's last-active time against the launch instant is the discriminator.
function resumeWasRefused($entry, [string] $sid, [datetime] $launchedAt) {
    $info = @(getSessionInfos @($sid) -harness (getSessionHarness $entry $sid)) | Select-Object -First 1
    if (-not $info) { return $true }
    return $info.lastActive -le $launchedAt
}

# One row of the launch picker. A session row is its short id, its start→last-active times, and what
# it accomplished (its closing statement, or its first prompt when it never answered); the fresh row
# is the phase a fresh launch enters, then the next-step pointer, last because a step title has no
# length limit. Harness and model are the launch widget's (getLaunchWidgetLines), not a row's.
function buildLaunchRowLabel($row) {
    if ($row.kind -ne 'fresh') {
        $text = if ($row.info.accomplished) { $row.info.accomplished } else { $row.info.summary }
        # The text is a full sentence or report, not a title — collapse its newlines so the row stays
        # one line (a raw newline would break the picker's per-line rendering).
        $text = (($text -split '\s+') -join ' ')
        $when = "$($row.info.lastActive.ToString('yyyy-MM-dd HH:mm'))"
        if ($row.info.startedAt) { $when = "$($row.info.startedAt.ToString('yyyy-MM-dd HH:mm')) → $when" }
        $marker = if ($row.related) { '[related]  ' } else { '' }
        return "$(getShortId $row.info.sid)  $marker$when  $text"
    }
    $label = "(start fresh session)   $($row.phase)"
    if ($row.nextStep) { $label += "   $($row.nextStep)" }
    return $label
}

# The short form of a session id: its first 8 characters, the form a user names sessions by. A
# shorter id passes through unchanged.
function getShortId([string] $sid) {
    if ($sid.Length -le 8) { return $sid }
    return $sid.Substring(0, 8)
}

# The picker: the override screen, for a launch the main screen's Enter doesn't make (launchFromMain).
# $launchKey is which key opened this: 'Enter' dispatches on the state's own phase (via getLaunchAction); 'P' and 'D'
# fix the phase regardless of state — work the steps out, or open a discussion. Only 'D' also changes the machinery:
# it never offers to resume, since it's a way to talk about the plan, not to continue whatever a live session was doing.
function openProject($db, $entry, $liveSessionIds, [string] $launchKey = 'Enter') {
    if (isLive $entry $liveSessionIds) {
        Write-Host 'A session is already live for this plan — switch to it instead.' -ForegroundColor Yellow
        $null = Read-Host 'Press Enter to return'
        return $false
    }

    $planState = Get-PlanState -PlanFile $entry.planFile
    $shown     = if ($launchKey -ne 'D') { getShownSessions $entry $planState } else { @() }

    # Every launch from here goes through the picker (a single "(start fresh session)" row when there are no
    # sessions), so the launch widget's settings are always reachable. Each row carries the widget, so
    # the picker's key handler can change it in place; the widget follows the selection.
    # The fresh row owns the phase this launch enters, and the key it was derived from: W can change the
    # workflow after this point, and the phase follows the workflow as well as the state (getLaunchAction).
    $widget   = newLaunchWidget $entry $db $planState.Workflow
    $freshRow = @{ kind = 'fresh'; launchKey = $launchKey; phase = (getLaunchPhase $planState $launchKey)
                   nextStep = $planState.First; widget = $widget }

    # The fresh row first, sessions below it: starting on a session row (one not spent) is the exception.
    $rows = [System.Collections.Generic.List[object]]::new()
    $rows.Add($freshRow)
    foreach ($s in $shown) { $rows.Add((newSessionRow $entry $s.info $widget -Related:$s.related)) }
    $initial = 0
    for ($i = 0; $i -lt $shown.Count; $i++) {
        if (-not $shown[$i].spent) { $initial = $i + 1; break }
    }
    resetLaunchWidget $widget $rows[$initial]

    $idx = pickFromList $rows { param($r) buildLaunchRowLabel $r } (getSessionPickerTitle $entry.planFile) $initial `
        { param($item, $key) handleLaunchRowKey $item $key $freshRow } { param($item) getLaunchWidgetLines $item.widget } `
        { param($item) resetLaunchWidget $item.widget $item }
    if ($null -eq $idx) { return $false }

    # The fresh row's phase, not the one derived above: W may have moved it while the picker was open.
    return launchRow $db $entry $rows[$idx] $freshRow.phase $planState
}

# The phase a fresh launch enters: the state's own (getLaunchAction) for Enter, or the fixed phase of P or D.
function getLaunchPhase($planState, [string] $launchKey) {
    switch ($launchKey) {
        'P'     { return 'plan' }
        'D'     { return 'discuss' }
        default { return (getLaunchAction $planState).intent }
    }
}

# Enter on the main screen: launches the row updateEntryInfo set up (enterRow), with the settings its widget shows,
# without the picker. A live plan and one with several unspent sessions (enterKind 'pick') go to the picker, which
# refuses the first and lets the user choose for the second. -HandOff (the main screen's N) hands the row's session
# off to a new session, as the picker's N does.
function launchFromMain($db, $entry, $liveSessionIds, [switch] $HandOff) {
    if ((isLive $entry $liveSessionIds) -or $entry.enterKind -eq 'pick') { return openProject $db $entry $liveSessionIds }
    $row = $entry.enterRow
    if ($HandOff) { $row.handOff = $true }
    # Read again rather than taken from the row's last read: the plan's state or workflow may have moved on since.
    $planState = Get-PlanState -PlanFile $entry.planFile
    $row.widget.workflowIndex = getWorkflowIndex $row.widget.workflowList $planState.Workflow
    return launchRow $db $entry $row (getLaunchPhase $planState 'Enter') $planState
}

# ←/→ on the main screen: cycles the model of the selected row's Enter launch. Not on a pick row, whose launch the
# picker sets up, nor on a live one, whose Enter and N the picker refuses. Returns whether it changed anything.
function cycleEntryModel($entry, [int] $direction, [bool] $live = $false) {
    if ($live -or $entry.enterKind -notin @('fresh', 'resume') -or -not $entry.enterRow) { return $false }
    return advanceWidgetField $entry.enterRow.widget 'model' $direction
}

# Why the main screen's N can't hand off this row's session, or $null when it can.
function getHandOffRefusal($entry) {
    switch ($entry.enterKind) {
        'resume' { return $null }
        'pick'   { return 'Several sessions could be handed off — Tab opens the picker to choose one.' }
        default  { return 'There is no session to hand off for this plan.' }
    }
}

# Launches a picked row, from the picker or the main screen: a session row resumes, or hands off to a new session;
# the fresh row launches fresh into $phase. The launch uses the row's widget's harness and model.
function launchRow($db, $entry, $row, [string] $phase, $planState) {
    $widget = $row.widget
    clearRunReport
    # A session row hands off to a new session when N picked it, or its settings were changed (the widget
    # still holds the picked row's: a move resets it, and picking doesn't move). $predecessor is the session handed off.
    $predecessor = if ($row.kind -eq 'session' -and ($row.handOff -or (launchWidgetChanged $widget))) { $row.info } else { $null }
    if ($row.kind -eq 'session' -and -not $predecessor) {
        $picked     = $row.info
        $resumeArgs = getResumeArgs $row.harness $picked.sid
        $launchedAt = Get-Date
        # A related session's own plan, which cl's seeding would otherwise overwrite with this one; this one when
        # it has none.
        $resumePlan = if ($row.related) { (getEntrySessionRecord $entry $picked.sid).planFile }
        if (-not $resumePlan) { $resumePlan = $entry.planFile }
        $script:lastLaunch = @{ planFile = $entry.planFile; launchedAt = $launchedAt; state = $planState.State }
        $exitCode   = launchCl $row.harness $row.cwd $resumePlan @resumeArgs
        if ($exitCode -ne 0) {
            # No console clear: the harness printed why it failed, and that is the useful part.
            if (resumeWasRefused $entry $picked.sid $launchedAt) {
                $entry.sessionIds = @($entry.sessionIds | Where-Object { $_ -ne $picked.sid })
                saveDb $db $dbPath
                Write-Host "Resume failed (cl exit $exitCode) — session $($picked.sid) dropped from this plan." -ForegroundColor Yellow
            } else {
                Write-Host "Session $($picked.sid) exited with code $exitCode — kept, it was running." -ForegroundColor Yellow
            }
            $null = Read-Host 'Press Enter to return'
        }
        return $true
    }

    # A fresh launch, from the fresh row or a hand-off, with the widget's harness and model. On the
    # fresh row that harness is the entry's (H writes it there); on a session row it may differ, for this launch.
    $harness   = $widget.harness
    $model     = getLaunchWidgetModel $widget
    $modelArgs = getModelArgs $model
    # The widget's workflow, since W in the picker may have changed it after $planState was read.
    $workflow  = $widget.workflowList[$widget.workflowIndex]
    # Every fresh launch remembers its model for its phase, for the plan's next fresh row in that phase.
    if (-not $entry.models) { $entry | Add-Member -NotePropertyName models -NotePropertyValue @{} -Force }
    $entry.models[$phase] = $model

    # A fresh dispatch into refine/implement, on branch-review with a headless-capable harness, hands
    # off to the unattended run instead of a single launch — see isBranchReviewLoopable. A hand-off
    # never does: the run starts each step from the plan alone, with no predecessor to read.
    if (-not $predecessor -and (isBranchReviewLoopable $workflow $phase $harness $planState.Automatable $planState.First)) {
        $entry.cwd = normalizePath $PWD.Path
        saveDb $db $dbPath
        runBranchReviewRun $db $entry $modelArgs
        return $true
    }

    $sessionArgs = getFreshSessionArgs $harness $entry
    if ($predecessor) {
        # cl records the link in the new session's record (Invoke-AgentSession.ps1).
        $sessionArgs = @($sessionArgs) + @("-ContinuedFrom:$(quoteClValue $predecessor.sid)")
        $prompt      = getContinuePrompt $predecessor.sid $entry.planFile $predecessor.path
    } else {
        $prompt      = getLaunchPrompt $phase $entry.planFile $workflow $planState.State
    }

    $entry.cwd = normalizePath $PWD.Path
    saveDb $db $dbPath
    $script:lastLaunch = @{ planFile = $entry.planFile; launchedAt = (Get-Date); state = $planState.State }
    $exitCode = launchCl $harness $entry.cwd $entry.planFile @modelArgs @sessionArgs $prompt
    showLaunchError $exitCode
    return $true
}

# --- Branch-review run ---

# The `automatable` field's value as a set of step numbers: `$null` when the field is absent,
# `$true` for `*` (every step), or an array of ints for a specific set (ranges expanded). The parser
# in `PlanState.ps1` already validated the grammar, so this only handles the well-formed cases.
function parseAutomatableSteps([string] $raw) {
    if ($null -eq $raw -or $raw -eq '') { return $null }
    $v = $raw.Trim()
    if ($v -eq '*') { return $true }
    $set = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($item in ($v -split ',')) {
        $t = $item.Trim()
        if ($t -match '^(\d+)-(\d+)$') {
            $lo = [int]$matches[1]; $hi = [int]$matches[2]
            for ($n = $lo; $n -le $hi; $n++) { $null = $set.Add($n) }
        } else {
            $null = $set.Add([int]$t)
        }
    }
    return @($set)
}

# Whether the step named by `$stepHeading` is in the set named by `$automatable`. Absent field →
# nothing is automatable; `*` → everything is; a specific set → membership on the `Step N` number.
# A heading with no `Step N` prefix is never in the set.
function stepIsAutomatable([string] $automatable, [string] $stepHeading) {
    $set = parseAutomatableSteps $automatable
    if ($null -eq $set) { return $false }
    if ($set -is [bool]) { return $set }
    if ($stepHeading -match 'Step\s+(\d+)') { return $set -contains [int]$matches[1] }
    return $false
}

# Whether `Enter`, on this launch, should hand off to an unattended run of every remaining step
# instead of a single launch: only for a fresh dispatch into refine/implement (P and D fix their own
# phase regardless of state, and picking a session row is a human wanting to look at one session),
# only in `branch-review`, only when the current step is in the plan's `automatable` set (an absent
# field means no step is), and only for a harness that declares itself headless-capable — one with
# no such flag gets today's single launch (see harnessSupportsHeadless).
function isBranchReviewLoopable([string] $workflow, [string] $phase, [string] $harness, [string] $automatable, [string] $currentStep) {
    if ($workflow -ne 'branch-review') { return $false }
    if ($phase -notin @('refine', 'implement')) { return $false }
    if (-not (stepIsAutomatable $automatable $currentStep)) { return $false }
    return harnessSupportsHeadless (getHarnessDescriptor $harness)
}

# Whether the frontmatter that matters changed between two Get-PlanState reads, taken before and
# after one launch. A step that wrapped moves the pointer or its state (or both, e.g.
# refine-then-implement in one turn); a stalled one leaves both exactly where they were. A step
# closing also counts as progress on its own — a run that closes the whole plan has no next step to
# point at, so the pointer never moves and only the step headings give the signal away.
function planFrontmatterProgressed($before, $after) {
    foreach ($f in @('State', 'First', 'Last', 'Workflow', 'CommitBranch')) {
        if ($before.$f -ne $after.$f) { return $true }
    }
    if (@(Compare-Object @($before.Refined) @($after.Refined)))         { return $true }
    if (@(Compare-Object @($before.CommitRepos) @($after.CommitRepos))) { return $true }
    if (@(getStepsClosedByRun @($before.StepHeadings) @($after.StepHeadings))) { return $true }
    return $false
}
# Steps that closed between two reads of the plan's step headings — the report's real signal, not a
# launch counter. A wrap deletes the step's body from the plan (Set-PlanState -Advance finds the
# next step among the remaining headings), so a step present before the run but gone after it was
# completed; a step present in neither was never in this plan's scope, and one re-added in between
# was not a close. Matched by step id, so a rename mid-run still counts as the same step closing.
function getStepsClosedByRun([string[]] $before, [string[]] $after) {
    $afterIds = @($after) | ForEach-Object { Get-PlanStepId $_ } | Select-Object -Unique
    return @($before | Where-Object { $afterIds -notcontains (Get-PlanStepId $_) })
}

# Checked before spending a launch: budgets, and whether there's anything an unattended run can still
# do. A missing or stepless plan is finished — the file is gone, or /wrap cut the last step's body and
# nothing is left to point at — and both read as completion. $phase is what getLaunchAction derived for
# the state this iteration read — 'review' is the user's checkpoint, which a run with nobody watching
# can't cross on its own. The 50-launch/12-hour figures are a backstop against a run that keeps moving
# without getting anywhere, not a limit a well-behaved run should meet.
function getPreflightStopReason([bool] $planFileExists, [bool] $hasSteps, [string] $phase, [int] $launchCount, [double] $elapsedHours) {
    if (-not $planFileExists)   { return 'the plan finished' }
    # Same reason for a stepless plan: /wrap on the last step lands it at ready-for-user-review, which
    # maps to phase `review` — indistinguishable from the user's checkpoint without this check.
    if (-not $hasSteps)         { return 'the plan finished' }
    if ($phase -eq 'review')    { return 'the next step needs your review' }
    if ($launchCount -ge 50)    { return 'hit the 50-launch budget' }
    if ($elapsedHours -ge 12)   { return 'hit the 12-hour budget' }
    return $null
}

# Checked after a launch returns: whether the run can safely spend another one. A non-zero exit
# outranks a stalled read — the crash is the more useful reason to report. A timed-out launch
# outranks both: the session was killed for exceeding its own per-launch cap, which is a different
# failure than one that crashed on its own. The sentinel arrives from waitLaunchProcess via the loop.
function getPostflightStopReason([int] $exitCode, [bool] $progressed, [string] $lastSessionId = '', [int] $timeoutCode = 0) {
    if ($exitCode -eq $timeoutCode -and $timeoutCode -ne 0) { return "session $lastSessionId timed out and was killed" }
    if ($exitCode -ne 0)  { return "the session exited with code $exitCode" }
    if (-not $progressed) { return 'the step made no progress' }
    return $null
}

function getRunReportPath { return "$home/prat/auto/context/plan-run-report.json" }

function newRunReport([string] $planFile, [string[]] $stepsClosed, [string] $stopReason, [string] $lastSessionId, [string] $sessionFinalText = '') {
    return [pscustomobject]@{
        planFile         = $planFile
        stepsClosed      = @($stepsClosed)
        stopReason       = $stopReason
        lastSessionId    = $lastSessionId
        sessionFinalText = $sessionFinalText
        finishedAt       = (Get-Date -Format 'o')
    }
}

function writeRunReport($report, [string] $path = (getRunReportPath)) {
    $null = New-Item -ItemType Directory -Path (Split-Path $path) -Force
    $report | ConvertTo-Json | Set-Content $path -Encoding UTF8
}

function readRunReport([string] $path = (getRunReportPath)) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { return Get-Content $path -Raw | ConvertFrom-Json } catch { return $null }
}

# Dismissed by the next launch, whatever it launches — called from openProject right where a picked
# row already spends a session on the unit (its db-entry launch count is bumped), so an escaped picker
# doesn't clear it, and navigating the list or quitting pl doesn't either.
function clearRunReport([string] $path = (getRunReportPath)) {
    Remove-Item -LiteralPath $path -ErrorAction Ignore
}

# Lines to print above the launcher list for the last run's outcome — pl's own list otherwise shows
# no sign a run just finished several steps unattended.
function getRunReportLines($report) {
    if (-not $report) { return @() }
    $lines = @(
        "  ⚑ $(Split-Path $report.planFile -Leaf): $(getRunReportLead $report.stepsClosed) — $($report.stopReason)"
        "     last session: $($report.lastSessionId)"
    )
    # A run that closed nothing and stopped on purpose leaves its reason only here - the session's
    # own closing text, recovered from its log, so "nothing advanced" doesn't read as a stall. When
    # steps closed, the commit carries the detail, so the closing message is noise.
    $closed = @($report.stepsClosed | Where-Object { $_ })
    if ($closed.Count -eq 0 -and $report.sessionFinalText) {
        $lines += "     session said: $($report.sessionFinalText)"
    }
    return $lines
}

# The steps a run closed, as a compact "Step N" list for display — or 'no steps closed' when it
# closed none. The report lines and the notification both lead with it, so it lives here once.
function getRunReportLead([string[]] $stepsClosed) {
    # A report written before the steps-closed field existed reads back as $null for it, and
    # @($null) is a one-element array — drop empties so it renders as "no steps closed", not
    # "closed (blank)".
    $closed = @($stepsClosed | Where-Object { $_ })
    if ($closed.Count -eq 0) { return 'no steps closed' }
    $labels = $closed | ForEach-Object { $_ -replace '^(Step\s+[^\s:]+).*$', '$1' }
    return "closed $($labels -join ', ')"
}

# One notification for the whole run, in place of the per-step one a headless launch no longer sends
# (the harness suppresses its per-turn hook there) — otherwise an unwatched run fires one identical
# "done" per step, with the actual outcome hidden among them. Absent (same as On-AgentTurnCompleted.ps1's own guard) for non-de users /
# machines with no notification command installed.
function sendRunNotification($report) {
    if (!(Get-Command 'Send-UserNotification' -ErrorAction Ignore)) { return }
    $name = Split-Path $report.planFile -Leaf
    Send-UserNotification "$($name): $(getRunReportLead $report.stepsClosed), $($report.stopReason)" 'prat'
}

# The loop: one headless launch per step, until a stop condition fires. Every launch is fresh (its
# own --session-id via getFreshSessionArgs) — nothing in a run is resumed, so a step that needs a
# human is left for them to pick up interactively afterward. Runs entirely inside this one Enter; pl's
# own TUI doesn't redraw between steps, which is why the outcome goes to a report file
# (getRunReportLines) instead of being visible in how the list looks afterward.
function runBranchReviewRun($db, $entry, [string[]] $modelArgs) {
    $startedAt     = Get-Date
    $runStart      = if (Test-Path -LiteralPath $entry.planFile) { @((Get-PlanState -PlanFile $entry.planFile).StepHeadings) } else { @() }
    $launches      = 0
    $lastSessionId = $null
    $stopReason    = $null

    while ($true) {
        $planFileExists = Test-Path -LiteralPath $entry.planFile
        $planState      = if ($planFileExists) { Get-PlanState -PlanFile $entry.planFile } else { $null }
        $phase          = if ($planState) { (getLaunchAction $planState).intent } else { $null }
        $elapsedHours   = ((Get-Date) - $startedAt).TotalHours

        $stopReason = getPreflightStopReason $planFileExists ([bool]$planState.HasSteps) $phase $launches $elapsedHours
        if ($stopReason) { break }
        # A step outside the plan's `automatable` set is a design step a headless run must not do
        # alone (the 2026-09-22 Step 18 case). An absent field means nothing is automatable, so a
        # plan that never declared it stops here rather than sailing through.
        if (-not (stepIsAutomatable $planState.Automatable $planState.First)) {
            $stopReason = "step '$($planState.First)' is not automatable"
            break
        }
        $grantProblem = commitGrantRefusedReason $entry.planFile
        if ($grantProblem) { $stopReason = "commit grant refused: $grantProblem"; break }

        $sessionArgs   = getFreshSessionArgs $entry.harness $entry
        $lastSessionId = @($entry.sessionIds)[-1]
        $prompt        = getLaunchPrompt $phase $entry.planFile $planState.Workflow $planState.State -Headless
        $headlessArgs  = getHeadlessArgs (getHarnessDescriptor $entry.harness)

        saveDb $db $dbPath

        $exitCode = launchCl $entry.harness $entry.cwd $entry.planFile -Unattended @modelArgs @sessionArgs @headlessArgs $prompt
        $launches++

        $after      = Get-PlanState -PlanFile $entry.planFile
        $progressed = planFrontmatterProgressed $planState $after

        # A timed-out launch is named by the session that was killed for it — its id is the only
        # handle to that session's log, so the run's report must carry it.
        $stopReason = getPostflightStopReason $exitCode $progressed $lastSessionId (getLaunchTimeoutCode)
        if ($stopReason) { break }
    }

    # The report names what the run actually closed, read from the plan's end state — a launch
    # counter under-reports a launch that closes several steps (a batched unit) and over-reports one
    # that closed none. A step closes when its body leaves the plan, which /wrap does on the close.
    $endHeadings = if (Test-Path -LiteralPath $entry.planFile) { @((Get-PlanState -PlanFile $entry.planFile).StepHeadings) } else { @() }
    $stepsClosed = getStepsClosedByRun $runStart $endHeadings
    # The last session's closing text is its only record of a deliberate stop - a run that advanced
    # nothing reads as "stuck" without it, so the report carries it when the log has one. A completed headless
    # turn ends on it, so it's the session's `accomplished`, as its harness's session-log adapter reads it.
    $finalText = if ($lastSessionId) { (@(getSessionInfos @($lastSessionId) $entry.harness) | Select-Object -First 1).accomplished } else { $null }
    $report = newRunReport $entry.planFile $stepsClosed $stopReason $lastSessionId $finalText
    writeRunReport $report
    sendRunNotification $report
}

$script:savedConsoleInMode  = $null
$script:savedConsoleOutMode = $null

function initLpConsoleType {
    Import-CompiledType -Name LpConsole -Source @"
using System;
using System.Runtime.InteropServices;
public class LpConsole {
    public const int STD_INPUT_HANDLE  = -10;
    public const int STD_OUTPUT_HANDLE = -11;
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr GetStdHandle(int nStdHandle);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool SetConsoleCtrlHandler(IntPtr HandlerRoutine, bool Add);
}
"@
}

function saveConsoleMode {
    # Call once before the TUI starts to capture the pristine console mode.
    initLpConsoleType
    $hIn  = [LpConsole]::GetStdHandle([LpConsole]::STD_INPUT_HANDLE)
    $hOut = [LpConsole]::GetStdHandle([LpConsole]::STD_OUTPUT_HANDLE)
    $mIn = 0u; $mOut = 0u
    [LpConsole]::GetConsoleMode($hIn,  [ref]$mIn)  | Out-Null
    [LpConsole]::GetConsoleMode($hOut, [ref]$mOut) | Out-Null
    $script:savedConsoleInMode  = $mIn
    $script:savedConsoleOutMode = $mOut
}

function resetConsoleMode {
    # Restore the exact console mode from before the TUI started, and flush any
    # stale key events left in the input buffer by the TUI loop.
    if ($null -eq $script:savedConsoleInMode) { return }
    initLpConsoleType
    $hIn  = [LpConsole]::GetStdHandle([LpConsole]::STD_INPUT_HANDLE)
    $hOut = [LpConsole]::GetStdHandle([LpConsole]::STD_OUTPUT_HANDLE)
    [LpConsole]::SetConsoleMode($hIn,  $script:savedConsoleInMode)  | Out-Null
    [LpConsole]::SetConsoleMode($hOut, $script:savedConsoleOutMode) | Out-Null
}

# --- Commit grant ---

# One `commit-grant` repos entry as a path: a prat repo id, or a path of its own when it contains a
# separator or a leading '~' — the same vocabulary `c` uses. $null for an id the repo index doesn't know.
function resolveCommitRepoPath([string] $entry) {
    if ($entry -match '[\\/]' -or $entry.StartsWith('~')) { return normalizePath (Expand-TildePath $entry) }
    $root = Get-PratRepoRoot $entry
    if (-not $root) { return $null }
    return normalizePath $root
}

# Thin wrapper (mockable in tests) over the branch query. $null when the path is no git working tree,
# or is one with no branch checked out.
function getRepoBranch([string] $repoPath) {
    $branch = & git -C $repoPath branch --show-current 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $branch) { return $null }
    return @($branch)[0]
}

# Whether a local branch of that name exists there. `for-each-ref` also matches refs/heads/<branch>/...,
# so the name is compared whole.
function repoHasBranch([string] $repoPath, [string] $branch) {
    $found = & git -C $repoPath for-each-ref --format='%(refname:short)' "refs/heads/$branch" 2>$null
    if ($LASTEXITCODE -ne 0) { return $false }
    return @($found) -contains $branch
}

function resolveCommitGrant($planState) {
    if (-not $planState.CommitBranch) { return $null }
    $branch   = $planState.CommitBranch
    $paths    = @()
    $problems = @()
    $pending  = @()
    foreach ($entry in @($planState.CommitRepos)) {
        $path = resolveCommitRepoPath $entry
        if (-not $path) { $problems += "'$entry' is neither a registered repo id nor a path"; continue }
        $paths += $path
        $onBranch = getRepoBranch $path
        if (-not $onBranch)            { $problems += "$path has no branch checked out (no git working tree there, or a detached HEAD)" }
        elseif ($onBranch -ne $branch) {
            # A repo still on 'main' with no branch of that name is one the session can create it in, so the
            # grant holds. Anything else — a third branch, or that branch existing but not checked out — is
            # the user's to sort out. 'main' is where every repo here cuts branches from.
            if ($onBranch -eq 'main' -and -not (repoHasBranch $path $branch)) { $pending += $path }
            else { $problems += "$path is on '$onBranch', not '$branch'" }
        }
    }
    if ($paths.Count -eq 0 -and $problems.Count -eq 0) { $problems += 'the grant names no repos' }
    return @{ branch = $branch; repoPaths = $paths; problems = $problems; pending = $pending }
}

# cl tokens for a grant, in the colon form with the values already quoted: buildClCommandLine quotes
# each non-flag token on its own, so a multi-value parameter has to arrive as a single token to reach
# cl as an array rather than as one value plus a stray positional.
function getCommitGrantArgs($grant) {
    if (-not $grant -or @($grant.problems).Count -gt 0) { return @() }
    $repoList = (@($grant.repoPaths) | ForEach-Object { quoteClValue $_ }) -join ','
    return @("-CommitBranch:$(quoteClValue $grant.branch)", "-CommitRepo:$repoList")
}

# The grant tokens for this launch, or none. A declared grant whose repos don't qualify prints and
# pauses: the session still starts, without commit rights, and fixing it — check the branch out, or
# edit the frontmatter — is the user's. A repo still waiting for the branch keeps the grant, but pauses
# to notify the user. -NoPause is for an unattended run (runBranchReviewRun): it still prints, but
# never blocks on the console — the run itself decides what a refused grant means (see
# commitGrantRefusedReason), and a pending one is a normal state a headless session can act on.
function getLaunchCommitGrantArgs([string] $planFile, [switch] $NoPause) {
    $grant = resolveCommitGrant (Get-PlanState -PlanFile $planFile)
    if (-not $grant) { return @() }
    if (@($grant.problems).Count -gt 0) {
        Write-Host ''
        Write-Host '  ⚠ commit-grant not honored — this session gets no commit rights:' -ForegroundColor Yellow
        foreach ($problem in $grant.problems) { Write-Host "      $problem" -ForegroundColor Yellow }
        if (-not $NoPause) { $null = Read-Host '  Press Enter to launch anyway' }
    } elseif (@($grant.pending).Count -gt 0) {
        Write-Host ''
        Write-Host "  ℹ commit-grant honored; '$($grant.branch)' doesn't exist everywhere yet:" -ForegroundColor Cyan
        # Whether the session can act on it depends on the harness: one with a branch-creating tool makes
        # the branch, one told about the grant in prose can't, and can't commit there until someone does.
        foreach ($path in $grant.pending) {
            Write-Host "      $path is on 'main'; the session creates it there if its harness can" -ForegroundColor Cyan
        }
        if (-not $NoPause) { $null = Read-Host '  Press Enter to launch' }
    }
    return getCommitGrantArgs $grant
}

# The reason an unattended run can't proceed with this launch's commit grant, or $null when it can
# (every repo qualifies, or a repo is merely pending a branch create — a headless session can still
# make progress there). A launch with no grant at all is refused too: without one the session can't
# do the one thing branch-review exists for, and it would otherwise sail through the preflight and
# stop at the end having advanced nothing. Checked before spending a launch.
function commitGrantRefusedReason([string] $planFile) {
    $grant = resolveCommitGrant (Get-PlanState -PlanFile $planFile)
    if (-not $grant) { return 'no commit grant declared' }
    if (@($grant.problems).Count -eq 0) { return $null }
    return ($grant.problems -join '; ')
}

# --- Launching ---

# pl clears the console right before launching, so a cursor not at (0,0) when the child pwsh
# reaches `& cl` means its profile load printed something above — pause so it can be read before
# `cl`'s own UI overwrites it. -Unattended (a run nobody is watching) skips the guard entirely: a
# pause with nobody to answer it would hang the run forever.
function getCursorGuardScript([switch] $Unattended) {
    if ($Unattended) { return '' }
    return '$__pos = [Console]::CursorLeft, [Console]::CursorTop; if ($__pos[0] -ne 0 -or $__pos[1] -ne 0) { Read-Host "Startup output above - press Enter to continue" }'
}

# One value in the `& cl` command line: double-quoted, with any embedded quote doubled, which is the
# escape pwsh's parser takes when it reassembles the command string.
function quoteClValue([string] $value) { return '"' + ($value -replace '"', '""') + '"' }

# The `& cl ...` command line. A token starting with '-' passes through verbatim — it is a parameter
# name, or a colon-form parameter carrying its own quoting; anything else is one quoted value.
function buildClCommandLine([string[]] $clArgs) {
    $argStr = ($clArgs | ForEach-Object { if ($_.StartsWith('-')) { $_ } else { quoteClValue $_ } }) -join ' '
    if ($argStr) { return "& cl $argStr" }
    return '& cl'
}

# The whole script the child pwsh runs: the cursor guard, the cl call, and an explicit exit so the
# child's status reaches pl. pwsh adopts $LASTEXITCODE as its own exit code only when the
# -EncodedCommand script ends on a native command, and cl ends on PowerShell (its finally blocks), so
# without this a harness that printed an error and exited non-zero arrives as a clean 0: pl says
# nothing and its next redraw wipes the message. $LASTEXITCODE is $null when no native command ran at
# all, and `exit $null` is 0.
function buildChildCommand([string[]] $clArgs, [switch] $Unattended) {
    return "$(getCursorGuardScript -Unattended:$Unattended); $(buildClCommandLine $clArgs); " + 'exit $LASTEXITCODE'
}

# The exit code a timed-out launch reports. Exposed so the loop can compare against it rather than
# spelling the magic number; it is the same value launchCl's wait helper returns.
function getLaunchTimeoutCode { return $script:launchTimeoutSentinel }

# The per-launch wall-clock cap a launch is given, in seconds: the full cap for an unattended launch
# (a branch-review step nobody is watching, where a wedged session would otherwise hold the run open)
# and 0 for an interactive one (wait for as long as the user's session needs). 0 is the sentinel the
# wait helper reads as "no cap".
function getLaunchTimeoutSeconds([switch] $Unattended) {
    if ($Unattended) { return $script:branchReviewLaunchTimeoutSeconds }
    return 0
}

# Wait for a launched child process to exit, or — when it outlives $timeoutSeconds — kill its whole
# process tree and report the timeout sentinel. Only a branch-review launch (nobody is watching, and
# a wedged session would otherwise hold the run open with nothing on screen) passes a timeout; an
# interactive launch waits forever. The tree kill, not a bare Kill, matters: the child's own session
# may have spawned grandchildren (a local model server, a shell) that a single-process kill leaves
# running. The sentinel is returned instead of the child's real exit code — the child's, if any, is
# meaningless once its tree has been torn down.
function waitLaunchProcess($proc, [double] $timeoutSeconds) {
    if ($timeoutSeconds -le 0) { $proc.WaitForExit(); return $proc.ExitCode }
    if ($proc.WaitForExit([int]($timeoutSeconds * 1000))) { return $proc.ExitCode }
    try { $proc.Kill($true) } catch { }
    return $script:launchTimeoutSentinel
}

# -Unattended (a run nobody is watching — runBranchReviewRun) suppresses every console pause on this
# path: the cursor guard, and the commit-grant pauses inside getLaunchCommitGrantArgs.
function launchCl([string] $harness, [string] $cwd, [string] $planFile, [switch] $Unattended) {
    resetConsoleMode
    # Resolved before the clear below, so that a refused grant's message is still on screen when its
    # pause returns.
    $grantArgs = getLaunchCommitGrantArgs $planFile -NoPause:$Unattended
    # The picker's own menu is the last thing drawn on screen (pickFromList clears before
    # rendering, not after) so without this, getCursorGuardScript sees the cursor left wherever
    # the menu's last line landed and pauses even when the child's profile printed nothing.
    clearConsole
    # Use Start-Process -NoNewWindow so the child process inherits the console directly,
    # bypassing PowerShell's pipeline stdout/stderr capture which breaks interactive TUI apps.
    # Use -EncodedCommand (Base64) to avoid Windows command-line quoting issues: Start-Process
    # joins -ArgumentList with spaces without re-quoting, so inner quotes are stripped by argv
    # parsing before pwsh reassembles them for -Command. Base64 has no special characters.
    $clArgs   = getClExtraArgs $harness $planFile (@($grantArgs) + @($args))
    $encoded  = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((buildChildCommand $clArgs -Unattended:$Unattended)))
    $spParams = @{ FilePath = 'pwsh'; ArgumentList = @('-NoLogo', '-EncodedCommand', $encoded); NoNewWindow = $true; PassThru = $true }
    if ($cwd) { $spParams.WorkingDirectory = $cwd }
    try {
        # The child shares this console (-NoNewWindow), so a keyboard Ctrl-C is broadcast to every
        # process attached to it — including this pl process, blocked below in WaitForExit. Without
        # this, pwsh's own Ctrl-C handling can abort pl's own script execution the instant the user
        # interrupts the child's current turn, which then never returns control to pl. Ignoring it
        # here only affects this process; the child (and its own Ctrl-C handling, if any) is
        # unaffected.
        [LpConsole]::SetConsoleCtrlHandler([IntPtr]::Zero, $true) | Out-Null
        $proc = Start-Process @spParams
        return waitLaunchProcess $proc (getLaunchTimeoutSeconds -Unattended:$Unattended)
    } catch {
        return 1
    } finally {
        [LpConsole]::SetConsoleCtrlHandler([IntPtr]::Zero, $false) | Out-Null
        # The child inherited this same console (-NoNewWindow) and may have left its mode mutated —
        # e.g. a Python child's msvcrt-based input handling changes console mode flags that aren't
        # restored on exit. Reset again here so pl's own ReadKey-based loop resumes against a known
        # mode instead of whatever the child last set.
        resetConsoleMode
    }
}

# Thin wrapper so tests can mock it. Absent for non-de users / when the editor alias isn't
# installed — a no-op in that case, matching Get-AgentModelList's optional-command pattern.
function openInEditor([string] $path) {
    $cmd = Get-Command Open-FileInEditor -ErrorAction Ignore
    if ($cmd) { & $cmd $path }
}

function clearConsole   { [Console]::Clear() }        # thin wrapper so tests can mock it
function readStateKey   { [Console]::ReadKey($true) } # thin wrapper so tests can mock it
function readListKey    { [Console]::ReadKey($true) } # thin wrapper so tests can mock it
function getConsoleWidth { [Console]::WindowWidth }   # thin wrapper so tests can mock it
function keyAvailable   { [Console]::KeyAvailable }   # thin wrapper so tests can mock it
function sleepMs([int] $ms) { Start-Sleep -Milliseconds $ms }  # thin wrapper so tests can mock it
# The auto-launch check: if the last launch qualifies (getAutoLaunchPhase), render the list, run the
# countdown, and launch if uncancelled. Returns the launched planFile, or $null when no auto-launch.
function tryAutoLaunch($db, [int] $selected, $liveSessionIds, $orphans, $crossFlags, $notices, $runReport, $lastLaunch) {
    if (-not $lastLaunch -or $selected -lt 0) { return $null }
    $entry     = $db[$selected]
    $planState = Get-PlanState -PlanFile $entry.planFile
    $phase     = getAutoLaunchPhase $lastLaunch $entry $planState (isLive $entry $liveSessionIds)
    if (-not $phase) { return $null }
    renderList $db $selected $liveSessionIds $orphans $crossFlags $notices $null $runReport $false
    $modelDisplay = getLaunchWidgetSettings $entry.enterRow.widget
    if (runAutoLaunchCountdown $phase $modelDisplay) {
        clearConsole
        if (launchFromMain $db $entry $liveSessionIds) { return $entry.planFile }
    }
    return $null
}

# The auto-launch countdown: shows "Starting <phase> session with <model> in 1 s — any key cancels"
# below the list, polls for a key every 100 ms for 1 s. Returns $true when uncancelled (launch),
# $false when a key cancels. A key that cancels is consumed, not dispatched as a TUI command.
function runAutoLaunchCountdown([string] $phase, [string] $modelDisplay, [double] $seconds = 1) {
    $line = "  Starting $phase session with $modelDisplay in 1 s — any key cancels"
    Write-Host ''
    Write-Host $line -ForegroundColor Yellow
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        if (keyAvailable) { $null = readListKey; return $false }
        sleepMs 100
    }
    return $true
}

# Truncates $label to at most $width characters, ellipsis-terminated when it doesn't fit — so a
# long label gets shortened instead of the terminal line-wrapping it and breaking column alignment.
function truncateLabel([string] $label, [int] $width) {
    if ($width -le 0) { return '' }
    if ($label.Length -le $width) { return $label }
    if ($width -eq 1) { return $label.Substring(0, 1) }
    return $label.Substring(0, $width - 1) + '…'
}

function showLaunchError([int] $exitCode) {
    # Note: no console clear here — cl's own output is already visible; clearing would erase it.
    if ($exitCode -ne 0) {
        Write-Host "cl exited with code $exitCode" -ForegroundColor Red
        $null = Read-Host 'Press Enter to return'
    }
}

# Resumable-session lookup, through the harness's own session-log adapters (its registry entry's sessionInfo, which
# knows where its logs are and how to read them): a session is resumable when the adapter finds its log. Most
# recently active first; with -First, only that many. A harness with a sessionFiles adapter has its sessions' files
# stat'ed, and only the -First most recent read, through the session cache (getCachedSessionInfo). One without it has
# every session read, uncached: a layer pl can't see may register such a harness.
function getSessionInfos($sessionIds, [string] $harness, [int] $First = 0) {
    $descriptor = getHarnessDescriptor $harness
    if (-not $descriptor -or -not $descriptor.sessionInfo) { return @() }
    $sids = @($sessionIds | Where-Object { $_ })
    if (-not $descriptor.sessionFiles) {
        $infos = @(foreach ($sid in $sids) { & $descriptor.sessionInfo $sid })
        $infos = @($infos | Where-Object { $_ } | Sort-Object lastActive -Descending)
        if ($First -gt 0) { $infos = @($infos | Select-Object -First $First) }
        return $infos
    }
    $candidates = @(foreach ($sid in $sids) {
        $files = @(& $descriptor.sessionFiles $sid)
        if ($files.Count) { [pscustomobject]@{ sid = $sid; files = $files; lastActive = $files[0].LastWriteTime } }
    })
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($candidate in ($candidates | Sort-Object lastActive -Descending)) {
        if ($First -gt 0 -and $result.Count -ge $First) { break }
        $info = getCachedSessionInfo $descriptor $candidate.sid $candidate.files
        if ($info) { $result.Add($info) }
    }
    return $result.ToArray()
}

# The session cache: per session id, the sessionInfo adapter's result (and, once asked, sessionModel's) with the stat
# of the files sessionFiles named when it was read. An entry is valid while the same files, by path, still have the
# length and last write they had then, compared against the stat its caller just took. The stat precedes the read,
# so a log appended to mid-read has grown past the recorded length by the next lookup and is re-read.
# Blind spots: an in-place rewrite that keeps both the length and the last write (within the volume's timestamp
# resolution), and a restored old last write (copy and sync tools preserve it; a synced change usually changes the
# length too). An edit to an adapter's code while pl runs takes a pl restart, as the registry memo does. pl derives other things from the
# cached reads (sessionIsSpent also reads the record and the plan's state); those are recomputed every rebuild.
# Lifetime: pl's process. A rebuild drops the entries it didn't look up (endSessionCacheRound).
function getCachedSessionInfo($descriptor, [string] $sid, $files) {
    $stamp = (@(foreach ($f in $files) { "$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)" })) -join "`n"
    if ($null -ne $script:sessionCacheSeen) { $null = $script:sessionCacheSeen.Add($sid) }
    $cached = $script:sessionCache[$sid]
    if ($cached -and $cached.stamp -eq $stamp) { return $cached.info }
    $info = & $descriptor.sessionInfo $sid
    $script:sessionCache[$sid] = @{ stamp = $stamp; info = $info; hasModel = $false; model = $null }
    return $info
}

# A rebuild's bounds for the session cache: entries it doesn't look up between the two are dropped at the end, so the
# cache holds only listed sessions, and a deleted log's entry goes.
function beginSessionCacheRound {
    $script:sessionCacheSeen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
}

function endSessionCacheRound {
    if ($null -eq $script:sessionCacheSeen) { return }
    foreach ($sid in @($script:sessionCache.Keys)) {
        if (-not $script:sessionCacheSeen.Contains($sid)) { $script:sessionCache.Remove($sid) }
    }
    $script:sessionCacheSeen = $null
}

# The model a session last ran with: what a resume would run, so the launch widget can show it. $null when its log
# doesn't say. Read through the harness's adapter (its registry entry's sessionModel), as getSessionInfos is. An info
# that the session cache returned has its model cached with it.
function getSessionModel([string] $harness, $info) {
    if (-not $info.path) { return $null }
    $descriptor = getHarnessDescriptor $harness
    if (-not $descriptor -or -not $descriptor.sessionModel) { return $null }
    $cached = if ($info.sid) { $script:sessionCache[$info.sid] }
    if (-not $cached -or -not [object]::ReferenceEquals($cached.info, $info)) { return & $descriptor.sessionModel $info.path }
    if (-not $cached.hasModel) {
        $cached.model    = & $descriptor.sessionModel $info.path
        $cached.hasModel = $true
    }
    return $cached.model
}

function getAvailablePlanFiles([string] $plansDir) {
    $base = normalizePath $plansDir
    return @(Get-ChildItem $plansDir -Filter '*.md' -File -Recurse |
        Where-Object {
            $rel      = (normalizePath $_.FullName).Substring($base.Length + 1)
            $baseName = [System.IO.Path]::GetFileNameWithoutExtension($_.Name)
            ($rel -notmatch '(^|/)(done|paused|waiting|later)/') -and ($baseName -notmatch '_(done|ref|background)$')
        } |
        Select-Object -ExpandProperty FullName |
        ForEach-Object { normalizePath $_ })
}

# A companion file (`_background`, `_ref`, `_evidence`) belongs beside its plan, and moves with it into the
# plan's done dir when the plan ends (the `end-plan` skill's step 3). One left behind shows up nowhere else: getAvailablePlanFiles filters
# the suffixes out, so pl's lists stay silent about it however long it sits there.
function getOrphanedCompanions([string] $plansDir) {
    if (-not (Test-Path -LiteralPath $plansDir)) { return @() }
    $base = normalizePath $plansDir
    # EnumerateFiles rather than Get-ChildItem: 8ms against 24ms over the plans tree (227 .md files as of
    # 2026-12), and this runs on every rebuild of the launcher's context.
    return @([System.IO.Directory]::EnumerateFiles($plansDir, '*.md', 'AllDirectories') |
        Where-Object { $_ -match '_(ref|background|evidence)\.md$' } |
        ForEach-Object { normalizePath $_ } |
        Where-Object {
            $rel = $_.Substring($base.Length + 1)
            if ($rel -match '(^|/)done/') { return $false }
            -not (Test-Path -LiteralPath ($_ -replace '_(ref|background|evidence)\.md$', '.md'))
        })
}

function openUntracked($db) {
    $plansDir = getPlansDir
    if (-not $plansDir) {
        Write-Host 'No plans directory configured — cannot open untracked plans.' -ForegroundColor Yellow
        $null = Read-Host 'Press Enter to return'
        return $false
    }
    $openPlans = @($db | ForEach-Object { $_.planFile })
    $available = @(getAvailablePlanFiles $plansDir |
        Where-Object { $_ -notin $openPlans })

    if ($available.Count -eq 0) {
        Write-Host 'No unopen plans found.' -ForegroundColor Yellow
        $null = Read-Host 'Press Enter to return'
        return $false
    }

    $base       = normalizePath $plansDir
    $maxNameLen = ($available | ForEach-Object { $_.Substring($base.Length + 1).Length } | Measure-Object -Maximum).Maximum
    $idx = pickFromList $available {
        param($p)
        $name  = (normalizePath $p).Substring($base.Length + 1)
        $title = getPlanTitle $p
        if ($title) { $name.PadRight($maxNameLen) + "  " + $title } else { $name }
    } 'Open plan'
    if ($null -eq $idx) { return $false }
    $planFile = $available[$idx]

    $entry = [pscustomobject]@{
        planFile   = $planFile
        cwd        = normalizePath $PWD.Path
        sessionIds = @()
        harness    = getDefaultHarness
    }
    attachSessionRecords @($entry) (Get-SessionRecords)
    $db.Add($entry)

    clearConsole
    return openProject $db $entry @()
}

function registerProject($db, $orphans, $liveSessionIds, $sessionHarness = @{}) {
    if ($orphans.Count -eq 0) {
        Write-Host 'No unregistered sessions.' -ForegroundColor Yellow
        $null = Read-Host 'Press Enter to return'
        return
    }

    $sidIdx = pickFromList $orphans { param($s) $s } 'Register — pick session'
    if ($null -eq $sidIdx) { return }
    $sid = $orphans[$sidIdx]
    $harness = if ($sessionHarness -and $sessionHarness[$sid]) { $sessionHarness[$sid] } else { getDefaultHarness }

    # Build plan list: tracked entries + untracked from plansDir
    $trackedPaths = @($db | ForEach-Object { $_.planFile })
    $allPlans     = [System.Collections.Generic.List[string]]::new()
    foreach ($e in $db) { $allPlans.Add($e.planFile) }
    $plansDir = getPlansDir
    if ($plansDir) {
        getAvailablePlanFiles $plansDir |
            Where-Object { $_ -notin $trackedPaths } |
            ForEach-Object { $allPlans.Add($_) }
    }

    if ($allPlans.Count -eq 0) {
        Write-Host 'No plans found.' -ForegroundColor Yellow
        $null = Read-Host 'Press Enter to return'
        return
    }

    $planIdx = pickFromList $allPlans { param($p) Split-Path $p -Leaf } 'Register — pick plan'
    if ($null -eq $planIdx) { return }
    $planFile = $allPlans[$planIdx]

    $entry = $db | Where-Object { $_.planFile -eq $planFile } | Select-Object -First 1
    if (-not $entry) {
        $entry = [pscustomobject]@{
            planFile   = $planFile
            cwd        = normalizePath $PWD.Path
            sessionIds = @()
            harness    = $harness
        }
        $entry | Add-Member -NotePropertyName state -NotePropertyValue (Get-PlanState -PlanFile $planFile).State
        $db.Add($entry)
    } else {
        $entry | Add-Member -NotePropertyName harness -NotePropertyValue $harness -Force
    }

    if ($sid -notin $entry.sessionIds) {
        $entry.sessionIds = @($entry.sessionIds) + @($sid)
    }
    $null = $liveSessionIds.Add($sid)
    $orphans.Remove($sid) | Out-Null
    saveDb $db $dbPath
}

# $onKey (optional): called as `& $onKey $items[$selected] $key` for every key the picker doesn't
# handle itself, to mutate the selected item in place — e.g. cycling a field shown in its label.
# It returns whether it changed anything, or 'select' to pick the selected item as Enter does.
# Callers that don't pass it get those keys as no-ops.
# $footerFn (optional): `& $footerFn $items[$selected]` gives lines shown under the list, re-derived on every render.
# $onSelect (optional): `& $onSelect $items[$selected]` when the selection moves to another item. It isn't called
# for the initial item: the caller sets up whatever that one needs before calling.
function pickFromList($items, $labelFn, $title, [int] $initialSelected = 0, $onKey = $null, $footerFn = $null, $onSelect = $null) {
    $selected = [Math]::Min([Math]::Max(0, $initialSelected), @($items).Count - 1)
    $labels   = @($items | ForEach-Object { & $labelFn $_ })

    while ($true) {
        clearConsole
        Write-Host "  $title" -ForegroundColor Cyan
        Write-Host ''
        $width = getConsoleWidth
        for ($i = 0; $i -lt $labels.Count; $i++) {
            $prefix = if ($i -eq $selected) { '→ ' } else { '  ' }
            $fg     = if ($i -eq $selected) { 'White' } else { 'Gray' }
            $label  = truncateLabel $labels[$i] ([Math]::Max(0, $width - $prefix.Length))
            Write-Host "$prefix$label" -ForegroundColor $fg
        }
        Write-Host ''
        if ($footerFn) {
            foreach ($line in @(& $footerFn $items[$selected])) { Write-Host $line -ForegroundColor DarkCyan }
        }
        Write-Host '  [↑↓] navigate  [Enter] select  [Esc] cancel' -ForegroundColor DarkCyan

        $key = readListKey
        $before = $selected
        switch ($key.Key) {
            'UpArrow'    { $selected = if ($selected -gt 0) { $selected - 1 } else { [Math]::Max(0, $labels.Count - 1) } }
            'DownArrow'  { $selected = if ($selected -lt ($labels.Count - 1)) { $selected + 1 } else { 0 } }
            'Enter'      { return $selected }
            'Escape'     { return $null }
            # Labels are only re-derived here, after a mutation — not on every render — so callers
            # whose label function does real work (e.g. openUntracked's file-reading getPlanTitle)
            # don't pay for it on every Up/Down keystroke, only when something actually changed.
            default      {
                if (-not $onKey) { break }
                $outcome = & $onKey $items[$selected] $key
                # String on the left: `$true -eq 'select'` coerces 'select' to a bool and holds.
                if ('select' -eq $outcome) { return $selected }
                if ($outcome) { $labels = @($items | ForEach-Object { & $labelFn $_ }) }
            }
        }
        if ($onSelect -and $selected -ne $before) { $null = & $onSelect $items[$selected] }
    }
}

# --- Db ---

# Every pl instance on the machine shares db.json, and each saves an in-memory db it loaded earlier, so a plain
# overwrite loses whatever another instance wrote in between (a plan it opened, a session it launched). saveDb merges
# instead: the db as this process last read or wrote it, per path, is the base each side's changes are measured from.
$script:dbBase = @{}

function loadDb([string] $path) {
    $entries = @(readDbFile $path)
    $script:dbBase[$path] = @($entries | ForEach-Object { projectDbEntry $_ })
    return $entries
}

function readDbFile([string] $path) {
    if (-not (Test-Path $path)) { return @() }
    # -AsHashtable so that `models` is one: launchRow and resetLaunchWidget index it by phase, which a
    # PSObject (what plain ConvertFrom-Json would give) answers with $null on a read and an error on a
    # write. The entries themselves are reprojected below, so only this field's type changes.
    $raw = Get-Content $path -Raw | ConvertFrom-Json -AsHashtable
    return @($raw | Where-Object { $_.planFile } | ForEach-Object {
        # Self-migrating: an old entry's single `model` becomes `models` with that model for every phase,
        # so each phase starts where it does today. `saveDb` writes only `models`.
        $models = if ($_.models) { $_.models }
                  elseif ($_.model) { @{ refine = $_.model; implement = $_.model; plan = $_.model; discuss = $_.model; review = $_.model } }
                  else { $null }
        [pscustomobject]@{
            planFile   = $_.planFile
            cwd        = $_.cwd
            sessionIds = @($_.sessionIds | Where-Object { $_ })
            harness    = if ($_.harness) { $_.harness } else { getDefaultHarness }
            models     = $models
        }
    })
}

# Writes $db merged with what another instance saved since this process's base (mergeDbEntries), and brings $db (when
# it's the launcher's List) to the merged result, so the next save measures from it. With no base for $path, the file
# is taken as the base: a plain overwrite.
function saveDb($db, [string] $path) {
    $null = New-Item -ItemType Directory -Path (Split-Path $path) -Force
    $ours   = @($db | ForEach-Object { projectDbEntry $_ })
    $theirs = @(readDbFile $path)
    $base   = if ($script:dbBase.ContainsKey($path)) { $script:dbBase[$path] } else { $theirs }
    $merged = mergeDbEntries $base $ours $theirs
    (ConvertTo-Json -InputObject @($merged) -Depth 5) | Set-Content $path -Encoding UTF8
    $script:dbBase[$path] = @($merged | ForEach-Object { projectDbEntry $_ })
    if ($db -is [System.Collections.Generic.List[object]]) { syncDbInMemory $db $merged }
}

# A copy of an entry's persisted fields; in-memory entries also carry display-only ones (updateEntryInfo).
function projectDbEntry($entry) {
    [pscustomobject]@{
        planFile   = $entry.planFile
        cwd        = $entry.cwd
        sessionIds = @($entry.sessionIds | Where-Object { $_ })
        harness    = if ($entry.harness) { $entry.harness } else { getDefaultHarness }
        # Per-phase remembered models: the model of the plan's last fresh launch in each phase,
        # which that phase's fresh row starts on (resetLaunchWidget).
        models     = if ($entry.models -is [hashtable]) { $entry.models.Clone() } else { $entry.models }
    }
}

# Pure: the three-way merge of db entries, keyed by plan file. An entry either side removed since $base is gone; one
# either side added is kept. Ours keep our order; theirs-only additions follow. Within an entry kept by both, session
# ids merge the same way (mergeDbSet), and each other field is ours if we changed it, else theirs.
function mergeDbEntries($base, $ours, $theirs) {
    $baseBy   = indexDbEntries $base
    $oursBy   = indexDbEntries $ours
    $theirsBy = indexDbEntries $theirs
    $merged   = [System.Collections.Generic.List[object]]::new()
    foreach ($o in $ours) {
        $key = getDbKey $o.planFile
        $t   = $theirsBy[$key]
        if ($t) { $merged.Add((mergeDbEntry $baseBy[$key] $o $t)) }
        elseif (-not $baseBy.ContainsKey($key)) { $merged.Add($o) }
    }
    foreach ($t in $theirs) {
        $key = getDbKey $t.planFile
        if (-not $oursBy.ContainsKey($key) -and -not $baseBy.ContainsKey($key)) { $merged.Add($t) }
    }
    return ,$merged.ToArray()
}

function mergeDbEntry($b, $o, $t) {
    [pscustomobject]@{
        planFile   = $o.planFile
        cwd        = pickDbField 'cwd' $b $o $t
        sessionIds = mergeDbSet $b.sessionIds $o.sessionIds $t.sessionIds
        harness    = pickDbField 'harness' $b $o $t
        models     = pickDbField 'models' $b $o $t
    }
}

# Ours when we changed it since the base (or there's no base entry: both sides added the plan), else theirs.
function pickDbField([string] $field, $b, $o, $t) {
    if (-not $b -or (getDbFieldText $o.$field) -ne (getDbFieldText $b.$field)) { return $o.$field }
    return $t.$field
}

# A field's value as text to compare, with a hashtable's keys sorted, since their order is arbitrary.
function getDbFieldText($value) {
    if ($value -is [System.Collections.IDictionary]) {
        $sorted = [ordered]@{}
        foreach ($k in @($value.Keys) | Sort-Object) { $sorted[$k] = $value[$k] }
        $value = $sorted
    }
    return ConvertTo-Json -InputObject $value -Compress -Depth 5
}

# Pure: the three-way merge of a set of strings, the same rule as mergeDbEntries': ours in our order, less what they
# removed since $base, then what they added.
function mergeDbSet($base, $ours, $theirs) {
    $b = @($base); $t = @($theirs)
    $merged = [System.Collections.Generic.List[string]]::new()
    foreach ($x in @($ours)) { if (($x -in $t -or $x -notin $b) -and -not $merged.Contains($x)) { $merged.Add($x) } }
    foreach ($x in $t) { if ($x -notin $b -and -not $merged.Contains($x)) { $merged.Add($x) } }
    return ,$merged.ToArray()
}

function indexDbEntries($entries) {
    $index = @{}
    foreach ($e in @($entries)) { if ($e) { $index[(getDbKey $e.planFile)] = $e } }
    return $index
}

function getDbKey([string] $planFile) { (normalizePath $planFile).ToLowerInvariant() }

# Brings the launcher's in-memory db to $merged, keeping each surviving entry's object (it carries the display fields)
# and showing an entry the other instance added as the rest are, until the next rebuild. A deleted plan's entry isn't
# shown, as loadLauncherDb drops it.
function syncDbInMemory($db, $merged) {
    $current = indexDbEntries $db
    $added   = [System.Collections.Generic.List[object]]::new()
    $db.Clear()
    foreach ($m in $merged) {
        $entry = $current[(getDbKey $m.planFile)]
        if ($entry) {
            foreach ($field in 'cwd', 'sessionIds', 'harness', 'models') {
                $entry | Add-Member -NotePropertyName $field -NotePropertyValue $m.$field -Force
            }
            $db.Add($entry)
        } elseif (Test-Path -LiteralPath $m.planFile) {
            $db.Add($m)
            $added.Add($m)
        }
    }
    if ($added.Count) {
        attachSessionRecords $added (Get-SessionRecords)
        attachEntryInfo $added
    }
}

# --- Process detection ---

# Thin wrapper (mockable in tests) over the process command-line query, parameterized by the registry's process image
# name (e.g. 'claude.exe') so every harness's scan shares this one implementation. Get-ProcessCommandLine (PratBase)
# reads them natively, much faster than a CIM query.
function getLiveHarnessProcs([string] $processName) {
    Get-ProcessCommandLine -Name ($processName -replace '\.exe$', '') |
        ForEach-Object { [pscustomobject]@{ CommandLine = $_.CommandLine } }
}

# Neither harness needs a hook: copilot's launcher always puts the session id on its own command
# line, and pl does the same for claude (fresh: --session-id, resume: --resume — see
# getFreshSessionArgs/getResumeArgs). Fresh copilot sessions also carry `-C <cwd>`; resumed copilot
# sessions and all claude sessions don't, so cwd stays $null for those. Each session can spawn more
# than one process sharing the same id (e.g. copilot's parent + fork), so dedup by id.
# $cmdlineFilter narrows matches to a substring of the command line — needed when a custom harness's
# liveProcessName is a generic interpreter (e.g. 'python.exe') that would otherwise false-match any
# unrelated process of that name carrying a --session-id/--resume-shaped argument.
function getLiveSessionRecords([string] $harness, [string] $processName, [string] $cmdlineFilter = $null) {
    $sidRx = '--(?:session-id|resume)[ =]([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})'
    $cwdRx = '\s-C\s+(\S+)'
    $seen    = @{}
    $records = [System.Collections.Generic.List[object]]::new()
    foreach ($proc in (getLiveHarnessProcs $processName)) {
        $cl = $proc.CommandLine
        if (-not $cl) { continue }
        if ($cmdlineFilter -and $cl -notlike "*$cmdlineFilter*") { continue }
        $m = [regex]::Match($cl, $sidRx)
        if (-not $m.Success) { continue }
        $sid = $m.Groups[1].Value
        if ($seen.ContainsKey($sid)) { continue }
        $seen[$sid] = $true
        $cwd = $null
        $cm = [regex]::Match($cl, $cwdRx)
        if ($cm.Success) { $cwd = $cm.Groups[1].Value }
        $records.Add(@{ session_id = $sid; cwd = $cwd; harness = $harness })
    }
    return ,@($records)
}

# Matches live-process records to db entries by session id, then (only when $allowCwdMatch, i.e.
# copilot — claude's command line carries no cwd, and pl-launched claude sessions don't need it)
# by cwd against a sole unoccupied entry. Unions into the shared liveSessionIds/orphans and stamps
# the resolved harness onto both the matched entry and $sessionHarness (session_id -> harness) so
# launch/resume pick the right harness later.
function resolveHarnessSessions($entries, $records, $liveSessionIds, $orphans, $sessionHarness, [bool] $allowCwdMatch) {
    $sidMap = @{}
    foreach ($entry in $entries) {
        foreach ($sid in (getEntrySessionIds $entry)) { $sidMap[$sid] = $entry }
    }

    $unmatched = [System.Collections.Generic.List[object]]::new()

    # Pass 1: sessions already tracked in the db by id.
    foreach ($rec in $records) {
        $sid = $rec.session_id
        if (-not $sid) { continue }
        if ($sidMap.ContainsKey($sid)) {
            $null = $liveSessionIds.Add($sid)
            $sidMap[$sid].harness = $rec.harness
            $sessionHarness[$sid] = $rec.harness
        } else {
            $unmatched.Add($rec)
        }
    }

    # Pass 2: cwd-match new sessions to a sole unoccupied entry; otherwise orphan.
    foreach ($rec in $unmatched) {
        $sid      = $rec.session_id
        $cwdEntry = $null
        if ($allowCwdMatch -and $rec.cwd) {
            $fileCwd    = normalizePath $rec.cwd
            $cwdMatches = @($entries | Where-Object { (normalizePath $_.cwd) -eq $fileCwd -and -not (isLive $_ $liveSessionIds) })
            if ($cwdMatches.Count -eq 1) { $cwdEntry = $cwdMatches[0] }
        }
        if ($cwdEntry) {
            $cwdEntry.sessionIds = @($cwdEntry.sessionIds) + @($sid)
            $cwdEntry.harness    = $rec.harness
        } else {
            $orphans.Add($sid) | Out-Null
        }
        $sessionHarness[$sid] = $rec.harness
        $null = $liveSessionIds.Add($sid)
    }
}

# The leading comma on each return prevents PowerShell from unrolling a single-element array to a
# bare scalar, which would later splat as individual characters.
# cl records the plan in the session's record (Invoke-AgentSession.ps1), which is where every reader finds it.
function getClExtraArgs([string] $harness, [string] $planFile, $userArgs) {
    $planArgs = if ($planFile) { @("-PlanFile:$(quoteClValue $planFile)") } else { @() }
    return ,(@("-Harness:$harness") + $planArgs + @($userArgs))
}

function getResumeArgs([string] $harness, [string] $sid) {
    if ($harness -eq 'copilot') { return ,@("--resume=$sid") }
    return ,@('--resume', $sid)
}

# --- Harness registry ---

# Only the harnesses the layers select (agentHarnesses.ps1). One that a layer describes but no layer
# selects is fully inactive: not offered, not live-scanned, not resumable.
# Memoized for pl's life (resetLauncherMemos): resolving it re-runs every layer's harnesses_*.ps1, ~11 ms, and a
# rebuild asks ~14 times. An edit to a registry file while pl runs takes a pl restart.
function getHarnessDescriptors {
    if ($null -eq $script:harnessDescriptorsMemo) { $script:harnessDescriptorsMemo = @(Get-AgentHarnessDescriptors) }
    return $script:harnessDescriptorsMemo
}

function getDefaultHarness {
    return @(getHarnessDescriptors)[0].name
}

# $null unless $harness is selected.
function getHarnessDescriptor([string] $harness) {
    return @(getHarnessDescriptors | Where-Object { $_.name -eq $harness }) | Select-Object -First 1
}

# Whether $descriptor can run a headless launch — the flag it declares (a harness-specific string,
# spelled only in the de-supplied registry) or nothing for one that can't. A harness with none can't
# be looped (see runBranchReviewRun).
function harnessSupportsHeadless($descriptor) {
    return [bool] $descriptor.headlessFlag
}

# The extra launch args a headless run needs, or none.
function getHeadlessArgs($descriptor) {
    if (-not $descriptor.headlessFlag) { return ,@() }
    return ,@($descriptor.headlessFlag)
}

# --- Model picker ---

# Thin wrapper over the optional de-specific model list command (mockable in tests). Bare-name
# invocation. Optional: non-de users and unlisted harnesses see no command on PATH, so this returns
# $null rather than throwing.
function tryInvokeAgentModelList {
    $cmd = Get-Command Get-AgentModelList -ErrorAction Ignore
    if (-not $cmd) { return $null }
    return & Get-AgentModelList
}

# The model list, read once per rebuild while one is in progress ($script:modelListMemo, set by buildLauncherContext
# and refreshIfChanged) and afresh otherwise. Not kept for pl's life: it's a file the user edits as models change,
# and a stale list would launch a model that's since been renamed.
function getModelTable {
    if ($null -eq $script:modelListMemo) { return tryInvokeAgentModelList }
    if (-not $script:modelListMemo.ContainsKey('table')) { $script:modelListMemo.table = tryInvokeAgentModelList }
    return $script:modelListMemo.table
}

# Cost-sorted model choices for $harness, plus a trailing <default> (model = $null — "no --model
# arg, let the harness apply its own default"). $null when the list command is absent or doesn't
# cover this harness — callers then skip the model field entirely.
function getModelList([string] $harness) {
    $table = getModelTable
    if (-not $table -or -not $table.ContainsKey($harness)) { return $null }
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($e in ($table[$harness].GetEnumerator() | Sort-Object { $_.Value.relativeCost })) {
        $list.Add([pscustomobject]@{ displayName = $e.Value.displayName; model = $e.Value.model; relativeCost = $e.Value.relativeCost })
    }
    $list.Add([pscustomobject]@{ displayName = '<default>'; model = $null; relativeCost = $null })
    return ,$list
}

# Wrapping (+1/-1) step through a list's indices.
function cycleIndex([int] $index, [int] $count, [int] $direction) {
    if ($count -le 0) { return 0 }
    return (($index + $direction) % $count + $count) % $count
}

# --- The launch widget ---

# The launch settings of a row: the harness and model a launch from it will use, and the plan's workflow. The
# picker shows it under its list (getLaunchWidgetLines), one widget for the whole picker, re-set on every move
# (resetLaunchWidget); the main screen gives each row its own (updateEntryInfo). A session row starts on the
# session's own harness and model, so Enter resumes it, and changing either makes Enter hand it off to a new
# session instead; the fresh row starts on the entry's harness and its remembered model. In the picker, moving
# discards a change, so returning to a session shows its own settings again.
function newLaunchWidget($entry, $db, [string] $workflow) {
    $workflowList = @('tick-tock', 'step-review', 'branch-review')
    return @{
        entry = $entry; db = $db
        workflowList = $workflowList; workflowIndex = getWorkflowIndex $workflowList $workflow
        harnessList = @((getHarnessPickerOptions).Values); harnessIndex = 0
        rowKind = $null; harness = $null; modelList = $null; modelIndex = 0
        ownHarness = $null; ownModel = $null; ownModelIndex = 0
    }
}

# An absent or unrecognized workflow is tick-tock (index 0), as endsRunAtPhaseBoundary reads it.
function getWorkflowIndex($workflowList, [string] $workflow) {
    return [Math]::Max(0, @($workflowList).IndexOf($workflow))
}

# A session row carries its own harness and model (`harness`, `model`: newSessionRow reads them from its log). The
# fresh row's own model is the plan's remembered model for its phase (`models[<phase>]`, from its last fresh launch
# in that phase).
function resetLaunchWidget($widget, $row) {
    $widget.rowKind = $row.kind
    if ($row.kind -eq 'session') {
        $widget.ownHarness = $row.harness
        $widget.ownModel   = $row.model
    } else {
        $widget.ownHarness = $widget.entry.harness
        $widget.ownModel   = if ($widget.entry.models) { $widget.entry.models[$row.phase] } else { $null }
    }
    setLaunchWidgetHarness $widget $widget.ownHarness
    $widget.ownModelIndex = $widget.modelIndex
}

# Points the widget at $harness and its model list. On a session row's own harness the model starts on the
# session's own; one the list lacks is appended as is (an unknown one as "(unknown model)", launching with no
# --model). On the fresh row it starts on the remembered model when the list has it. Otherwise on <default>.
function setLaunchWidgetHarness($widget, [string] $harness) {
    $widget.harness      = $harness
    $widget.harnessIndex = [Math]::Max(0, @($widget.harnessList).IndexOf($harness))
    $list = [System.Collections.Generic.List[object]]::new()
    $modelList = getModelList $harness
    if ($modelList) { $list.AddRange([object[]] @($modelList)) }
    $own = -1
    if ($widget.ownModel -and $harness -eq $widget.ownHarness) {
        for ($i = 0; $i -lt $list.Count; $i++) { if ($list[$i].model -eq $widget.ownModel) { $own = $i; break } }
    }
    if ($own -lt 0 -and $widget.rowKind -eq 'session' -and $harness -eq $widget.ownHarness) {
        $name = if ($widget.ownModel) { $widget.ownModel } else { '(unknown model)' }
        $list.Add([pscustomobject]@{ displayName = $name; model = $widget.ownModel; relativeCost = $null })
        $own = $list.Count - 1
    }
    $widget.modelIndex = if ($own -ge 0) { $own } else { [Math]::Max(0, $list.Count - 1) }
    $widget.modelList = if ($list.Count) { $list } else { $null }
}

# Whether a session row's settings differ from the session's own, which makes Enter a hand-off.
function launchWidgetChanged($widget) {
    return ($widget.harness -ne $widget.ownHarness) -or ($widget.modelIndex -ne $widget.ownModelIndex)
}

# The model a launch passes as --model; $null for none.
function getLaunchWidgetModel($widget) {
    if (-not $widget.modelList) { return $null }
    return $widget.modelList[$widget.modelIndex].model
}

function getLaunchWidgetLines($widget) {
    $action = if ($widget.rowKind -ne 'session') { 'start a fresh session' }
              elseif (launchWidgetChanged $widget) { 'hand off to a new session' }
              else { 'resume' }
    $keys = '[H] harness'
    if ($widget.modelList) { $keys = "‹ › model  $keys" }
    if ($widget.rowKind -eq 'session') { $keys += '  [N] hand off to a new session' }
    return @("  Enter: $action   $(getLaunchWidgetSettings $widget)   $keys", "  [W] workflow: $($widget.workflowList[$widget.workflowIndex])")
}

# The harness and model a launch would use, e.g. "claude: Opus (cost x5)"; the harness alone with no model list.
# Shown by the picker's widget and on the main screen's rows.
function getLaunchWidgetSettings($widget) {
    $settings = $widget.harness
    if ($widget.modelList) {
        $choice    = $widget.modelList[$widget.modelIndex]
        $settings += ": $($choice.displayName)"
        if ($choice.relativeCost) { $settings += " (cost x$($choice.relativeCost))" }
    }
    return $settings
}

# Cycles one of the widget's fields — 'model', 'workflow', or 'harness' — in place, and reports whether it moved.
# A field with no list (no model list, no harness options) is left alone.
function advanceWidgetField($widget, [string] $field, [int] $direction) {
    if (-not $widget["${field}List"]) { return $false }
    $widget["${field}Index"] = cycleIndex $widget["${field}Index"] @($widget["${field}List"]).Count $direction
    return $true
}

# pickFromList's $onKey for the launch picker. ←/→ cycle the widget's model; H its harness, with that harness's
# model list; W the plan's workflow (a plan-file write, prompting the commit grant on the transition into
# branch-review). On the fresh row H also writes the entry's harness; on a session row it's for this launch only,
# since the entry's harness is what the fresh row starts on. N on a session row picks it to hand off to a new
# session with the shown settings (see launchRow). No key picks the phase — Enter/P/D are separate keys on the
# outer list, chosen before the picker opens — but W moves it, since the workflow decides where a phase boundary
# hands back, so it re-derives the phase of $freshRow (the picker's fresh row, whichever row W was pressed on).
function handleLaunchRowKey($row, $key, $freshRow) {
    $widget = $row.widget
    switch ($key.Key) {
        'N' {
            if ($row.kind -eq 'session') {
                $row.handOff = $true
                return 'select'
            }
        }
        'LeftArrow'  { return (advanceWidgetField $widget 'model' -1) }
        'RightArrow' { return (advanceWidgetField $widget 'model' 1) }
        'W' {
            if (advanceWidgetField $widget 'workflow' 1) {
                writeWorkflow $widget.entry.planFile $widget.entry.cwd $widget.workflowList[$widget.workflowIndex]
                refreshFreshRowPhase $freshRow $widget.entry.planFile
                return $true
            }
        }
        'H' {
            if (advanceWidgetField $widget 'harness' 1) {
                setLaunchWidgetHarness $widget $widget.harnessList[$widget.harnessIndex]
                if ($row.kind -eq 'fresh') {
                    $widget.entry.harness = $widget.harness
                    saveDb $widget.db $dbPath
                }
                return $true
            }
        }
    }
    return $false
}

# Re-derives the fresh row's phase, which its label names and its launch dispatches into, after W wrote a new
# workflow. Reads the plan file back, so the state and the workflow it derives from come from one read — the
# write landed a moment ago (writeWorkflow), and the phase follows both (getLaunchAction).
function refreshFreshRowPhase($freshRow, [string] $planFile) {
    $freshRow.phase = getLaunchPhase (Get-PlanState -PlanFile $planFile) $freshRow.launchKey
}

# <default> (a null model) contributes no --model arg; any other model becomes @('--model', $model).
function getModelArgs([string] $model) {
    if ($model) { return ,@('--model', $model) }
    return ,@()
}

function isLive($entry, $liveSessionIds) {
    foreach ($sid in (getEntrySessionIds $entry)) {
        if ($sid -in $liveSessionIds) { return $true }
    }
    return $false
}

# --- Cross-machine visibility ---

function updatePresenceFile($db, [string] $syncPath) {
    $trackingDir = "$syncPath/.plan-tracking"
    $null = New-Item -ItemType Directory -Path $trackingDir -Force
    @{
        machine  = $env:COMPUTERNAME
        lastSeen = (Get-Date -Format 'o')
        plans    = @($db | ForEach-Object { $_.planFile })
    } | ConvertTo-Json | Set-Content "$trackingDir/$env:COMPUTERNAME.json" -Encoding UTF8
}

function getCrossMachineFlags([string] $syncPath) {
    if (-not $syncPath) { return @() }
    $trackingDir = "$syncPath/.plan-tracking"
    if (-not (Test-Path $trackingDir)) { return @() }
    $cutoff  = (Get-Date).AddDays(-7)
    $flagged = @()
    foreach ($file in Get-ChildItem $trackingDir -Filter '*.json' -ErrorAction Ignore) {
        if ($file.BaseName -eq $env:COMPUTERNAME) { continue }
        $other = Get-Content $file.FullName -Raw | ConvertFrom-Json -ErrorAction Ignore
        if (-not $other -or -not $other.plans) { continue }
        # If lastSeen is present and older than 7 days, treat as stale — skip.
        # Missing lastSeen (older format) is treated as recent for backward compatibility.
        $lastSeenDt = [datetime]::MinValue
        if ($other.lastSeen -and [datetime]::TryParse($other.lastSeen, [ref]$lastSeenDt) -and $lastSeenDt -lt $cutoff) { continue }
        $flagged += @($other.plans)
    }
    return $flagged
}

function getPlansDir {
    Import-Module "$home/prat/lib/PratBase/PratBase.psd1" -ErrorAction Ignore
    $configScript = Resolve-PratLibFile 'lib/agents/Get-PlansDir.ps1' -ErrorAction Ignore
    if ($configScript) { return & $configScript }
    return $null
}

function getSyncPath {
    if ($null -eq $script:syncPathConfigMemo) { $script:syncPathConfigMemo = readSyncPathConfig }
    if (-not $script:syncPathConfigMemo.configured) {
        return @{ path = $null; notice = 'No sync-backed path configured — cross-machine visibility unavailable. (Suppress with -NoSyncBackedWarning)' }
    }
    return checkSyncPath $script:syncPathConfigMemo.path
}

# The configured sync path, memoized for pl's life by getSyncPath (resetLauncherMemos): an edit to the config while pl
# runs takes a pl restart. Whether the path exists is checked on every rebuild (checkSyncPath).
function readSyncPathConfig {
    Import-Module "$home/prat/lib/PratBase/PratBase.psd1" -ErrorAction Ignore
    $configScript = Resolve-PratLibFile 'lib/agents/Get-PlanTrackingConfig.ps1' -ErrorAction Ignore
    if (-not $configScript) { return @{ configured = $false; path = $null } }
    return @{ configured = $true; path = (& $configScript) }
}

function checkSyncPath($path) {
    if (-not $path) { return @{ path = $null; notice = $null } }
    if (-not (Test-Path $path)) {
        return @{ path = $null; notice = "Configured sync path '$path' does not exist — cross-machine visibility unavailable." }
    }
    return @{ path = $path; notice = $null }
}

# --- Helpers ---

function getPlanTitle([string] $path) {
    $lines = @(Get-Content $path -TotalCount 40)
    $start = 0
    if ($lines.Count -gt 0 -and $lines[0] -eq '---') {
        $close = -1
        for ($i = 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -eq '---') { $close = $i; break }
        }
        if ($close -ge 0) { $start = $close + 1 }
    }
    if ($start -ge $lines.Count) { return '' }

    $heading = $lines[$start..($lines.Count - 1)] | Where-Object { $_ -match '^# ' } | Select-Object -First 1
    if ($heading) { return $heading -replace '^# ', '' }
    return ''
}

function normalizePath([string] $p) { $p -replace '\\', '/' }

if ($MyInvocation.InvocationName -ne '.') { main }
