BeforeDiscovery {
    . "$PSScriptRoot/Launch-Plan.ps1"
}

BeforeAll {
    Import-Module "$home/prat/lib/PratBase/PratBase.psd1" -Force
    . "$PSScriptRoot/Launch-Plan.ps1"

    # The harness layers with prat's real built-ins, and a stand-in for de's (per-machine) selection.
    # For `Mock Get-AgentHarnessContributions`.
    function harnessLayers([string[]] $selected, [hashtable] $harnesses = @{}) {
        @((& "$home/prat/lib/agents/harnesses_prat.ps1"), @{ selected = $selected; harnesses = $harnesses })
    }
}

# pl memoizes the registry, the sync-path config and session reads for its process's life (resetLauncherMemos). A
# Describe that mocks what's under a memo resets it in BeforeEach, and in AfterAll so its mocked values don't leak
# into later Describes. Pester has no root-level BeforeEach.
Describe "launcher memos" {
    BeforeEach { resetLauncherMemos }
    AfterAll { resetLauncherMemos }

    It "reads the harness registry once for pl's life" {
        Mock Get-AgentHarnessDescriptors { @(@{ name = 'h1' }, @{ name = 'h2' }) }

        $first  = getHarnessDescriptors
        $second = getHarnessDescriptors
        $one    = getHarnessDescriptor 'h2'

        @($first.name)  | Should -Be @('h1', 'h2')
        @($second.name) | Should -Be @('h1', 'h2')
        $one.name       | Should -Be 'h2'
        Should -Invoke Get-AgentHarnessDescriptors -Times 1 -Exactly
    }

    It "resolves the sync-path config once, but checks the path exists on every call" {
        $syncDir = "$((Get-Item 'TestDrive:\').FullName.TrimEnd('\'))/sync-memo"
        Mock readSyncPathConfig { @{ configured = $true; path = $syncDir } }

        (getSyncPath).path | Should -BeNullOrEmpty   # not there yet
        $null = New-Item -ItemType Directory $syncDir
        (getSyncPath).path | Should -Be $syncDir

        Should -Invoke readSyncPathConfig -Times 1 -Exactly
    }

    It "notes a missing sync-path config, once resolved" {
        Mock readSyncPathConfig { @{ configured = $false; path = $null } }

        $result = getSyncPath

        $result.path   | Should -BeNullOrEmpty
        $result.notice | Should -Match 'No sync-backed path configured'
    }

    It "reads the config script a layer provides, or reports none" {
        $config = "$((Get-Item 'TestDrive:\').FullName.TrimEnd('\'))/Get-PlanTrackingConfig.ps1"
        Set-Content $config "'C:/sync/here'"
        function Resolve-PratLibFile { }   # a PATH script: shadowed so it can be mocked
        Mock Resolve-PratLibFile { $config }

        $found = readSyncPathConfig

        $found.configured | Should -BeTrue
        $found.path       | Should -Be 'C:/sync/here'

        Mock Resolve-PratLibFile { $null }
        (readSyncPathConfig).configured | Should -BeFalse
    }

    It "loads pl's console type through the compiled-type cache" {
        $cacheDir = "$((Get-Item 'TestDrive:\').FullName.TrimEnd('\'))/compiledTypes"
        Mock Get-CompiledTypeCacheDir -ModuleName PratBase { $cacheDir }

        initLpConsoleType

        foreach ($method in 'GetStdHandle', 'GetConsoleMode', 'SetConsoleMode', 'SetConsoleCtrlHandler') {
            ('LpConsole' -as [type]).GetMethod($method) | Should -Not -BeNullOrEmpty
        }
        @(Get-ChildItem -LiteralPath $cacheDir -Filter 'LpConsole-*.dll') | Should -HaveCount 1
    }

    It "reads the model list once per rebuild, and afresh outside one" {
        Mock tryInvokeAgentModelList { @{ claude = @{ small = @{ displayName = 'Haiku'; model = 'h'; relativeCost = 1 } } } }
        Mock loadLauncherDb { [System.Collections.Generic.List[object]]::new() }
        Mock Get-SessionRecords { @{} }
        Mock saveDb { }
        Mock attachEntryInfo { $script:inRebuild = @((getModelList 'claude'), (getModelList 'claude')) }
        Mock getHarnessDescriptors { @() }
        Mock getPlansDir { 'C:/plans' }
        Mock getSyncPath { @{ path = $null; notice = $null } }
        Mock readRunReport { $null }

        $null = buildLauncherContext
        Should -Invoke tryInvokeAgentModelList -Times 1 -Exactly
        $script:inRebuild[1][0].model | Should -Be 'h'

        $null = getModelList 'claude'
        $null = getModelList 'claude'
        Should -Invoke tryInvokeAgentModelList -Times 3 -Exactly
    }
}

Describe "loadDb" {
    It "returns empty array when file doesn't exist" {
        @(loadDb "TestDrive:\nonexistent.json") | Should -HaveCount 0
    }

    It "returns entries with correct fields, ignoring a legacy state field" {
        $json = '[{"planFile":"C:/plans/foo.md","state":"ready","cwd":"C:/de","sessionIds":["abc"]}]'
        Set-Content "TestDrive:\db-load1.json" $json

        $result = loadDb "TestDrive:\db-load1.json"

        @($result)               | Should -HaveCount 1
        $result[0].planFile      | Should -Be "C:/plans/foo.md"
        $result[0].cwd           | Should -Be "C:/de"
        @($result[0].sessionIds) | Should -Be @("abc")
        $result[0].PSObject.Properties['state'] | Should -BeNull
    }

    It "returns empty sessionIds array when field is absent" {
        Set-Content "TestDrive:\db-load2.json" '[{"planFile":"p.md","state":"discussing","cwd":"C:/de"}]'

        $result = loadDb "TestDrive:\db-load2.json"

        @($result[0].sessionIds) | Should -HaveCount 0
    }

    It "skips entries with null planFile" {
        Set-Content "TestDrive:\db-load-null.json" '[{"planFile":null,"state":null,"cwd":null,"sessionIds":[]}]'

        $result = @(loadDb "TestDrive:\db-load-null.json")

        $result | Should -HaveCount 0
    }

    It "returns empty array when file contains null" {
        Set-Content "TestDrive:\db-load-nullfile.json" 'null'

        $result = @(loadDb "TestDrive:\db-load-nullfile.json")

        $result | Should -HaveCount 0
    }

    It "uses default harness when absent (legacy entries)" {
        Mock getDefaultHarness { return 'customtool' }

        Set-Content "TestDrive:\db-load-harness1.json" '[{"planFile":"p.md","cwd":"C:/de","sessionIds":[]}]'

        (loadDb "TestDrive:\db-load-harness1.json")[0].harness | Should -Be 'customtool'
    }

    It "preserves an explicit harness value" {
        Set-Content "TestDrive:\db-load-harness2.json" '[{"planFile":"p.md","cwd":"C:/de","sessionIds":[],"harness":"copilot"}]'

        (loadDb "TestDrive:\db-load-harness2.json")[0].harness | Should -Be 'copilot'
    }
}

Describe "saveDb / loadDb round-trip" {
    It "preserves all fields including multiple sessionIds" {
        $entries = @([pscustomobject]@{
            planFile   = "C:/plans/bar.md"
            cwd        = "C:/de"
            sessionIds = @("sid1", "sid2")
        })

        saveDb $entries "TestDrive:\rt.json"
        $result = loadDb "TestDrive:\rt.json"

        @($result)                 | Should -HaveCount 1
        $result[0].planFile        | Should -Be "C:/plans/bar.md"
        @($result[0].sessionIds)   | Should -Be @("sid1", "sid2")
    }

    It "does not persist a computed state property" {
        $entries = @([pscustomobject]@{planFile = "C:/plans/bar.md"; cwd = "C:/de"; sessionIds = @(); state = "ready-to-refine"})

        saveDb $entries "TestDrive:\rt-nostate.json"

        (Get-Content "TestDrive:\rt-nostate.json" -Raw) | Should -Not -Match 'state'
    }

    It "round-trips a List with entries" {
        $db = [System.Collections.Generic.List[object]]::new()
        $db.Add([pscustomobject]@{planFile = "C:/plans/foo.md"; cwd = "C:/de"; sessionIds = @()})

        saveDb $db "TestDrive:\rt-list.json"
        $result = loadDb "TestDrive:\rt-list.json"

        @($result)           | Should -HaveCount 1
        $result[0].planFile  | Should -Be "C:/plans/foo.md"
    }

    It "round-trips an empty db as an empty array" {
        $db = [System.Collections.Generic.List[object]]::new()

        saveDb $db "TestDrive:\rt-empty.json"
        $result = @(loadDb "TestDrive:\rt-empty.json")

        $result | Should -HaveCount 0
    }

    It "round-trips harness through saveDb/loadDb" {
        $entries = @([pscustomobject]@{planFile = "C:/plans/bar.md"; cwd = "C:/de"; sessionIds = @(); harness = "copilot"})

        saveDb $entries "TestDrive:\rt-harness.json"

        (loadDb "TestDrive:\rt-harness.json")[0].harness | Should -Be 'copilot'
    }

    It "drops a legacy launch count on the next save" {
        Set-Content "TestDrive:\rt-legacy-launches.json" '[{"planFile":"p.md","cwd":"C:/de","sessionIds":[],"launches":2,"launchesFor":"Step 3: c"}]'

        $db = loadDb "TestDrive:\rt-legacy-launches.json"
        saveDb $db "TestDrive:\rt-legacy-launches.json"

        $db[0].PSObject.Properties['launches'] | Should -BeNull
        (Get-Content "TestDrive:\rt-legacy-launches.json" -Raw) | Should -Not -Match 'launches'
        (loadDb "TestDrive:\rt-legacy-launches.json")[0].planFile | Should -Be 'p.md'
    }
    It "round-trips the remembered models; an entry without one loads as null" {
        $entries = @(
            [pscustomobject]@{planFile = "C:/plans/m.md"; cwd = "C:/de"; sessionIds = @(); harness = "claude"; models = @{refine = "opus-x"; implement = "local"}}
            [pscustomobject]@{planFile = "C:/plans/n.md"; cwd = "C:/de"; sessionIds = @(); harness = "claude"}
        )

        saveDb $entries "TestDrive:\rt-model.json"
        $result = loadDb "TestDrive:\rt-model.json"

        $result[0].models.refine    | Should -Be 'opus-x'
        $result[0].models.implement | Should -Be 'local'
        $result[1].models           | Should -BeNullOrEmpty
    }

    It "loadDb of an old-shape entry (with model) gives every phase that model" {
        Set-Content "TestDrive:\db-old-model.json" '[{"planFile":"p.md","cwd":"C:/de","sessionIds":[],"harness":"claude","model":"opus-x"}]'

        $result = loadDb "TestDrive:\db-old-model.json"

        $result[0].models.refine    | Should -Be 'opus-x'
        $result[0].models.implement | Should -Be 'opus-x'
        $result[0].models.plan      | Should -Be 'opus-x'
        $result[0].models.discuss   | Should -Be 'opus-x'
        $result[0].models.review    | Should -Be 'opus-x'
    }

    It "saveDb writes models, not model" {
        $entries = @([pscustomobject]@{planFile = "C:/plans/m.md"; cwd = "C:/de"; sessionIds = @(); harness = "claude"; models = @{refine = "opus-x"}})

        saveDb $entries "TestDrive:\rt-models-only.json"
        $raw = Get-Content "TestDrive:\rt-models-only.json" -Raw

        $raw | Should -Match '"models"'
        $raw | Should -Not -Match '"model":'
    }
}

Describe "loadLauncherDb" {
    It "drops entries whose planFile no longer exists" {
        $plansDir = ((New-Item -ItemType Directory "TestDrive:\plans-stale").FullName -replace '\\', '/').TrimEnd('/')
        Set-Content "$plansDir/alive.md" '# alive'
        @(
            @{planFile = "$plansDir/alive.md"; cwd = "C:/de"; sessionIds = @()}
            @{planFile = "$plansDir/deleted.md"; cwd = "C:/de"; sessionIds = @("sid-1")}
        ) | ConvertTo-Json | Set-Content "TestDrive:\db-stale.json"

        $db = loadLauncherDb "TestDrive:\db-stale.json"

        @($db.planFile) | Should -Be @("$plansDir/alive.md")
    }

    It "keeps an entry whose planFile contains glob characters" {
        $plansDir = ((New-Item -ItemType Directory "TestDrive:\plans-glob").FullName -replace '\\', '/').TrimEnd('/')
        Set-Content -LiteralPath "$plansDir/plan[1].md" '# glob'
        @(@{planFile = "$plansDir/plan[1].md"; cwd = "C:/de"; sessionIds = @()}) |
            ConvertTo-Json -AsArray | Set-Content "TestDrive:\db-glob.json"

        $db = loadLauncherDb "TestDrive:\db-glob.json"

        @($db.planFile) | Should -Be @("$plansDir/plan[1].md")
    }
}

Describe "attachEntryInfo" {
    BeforeAll {
        $script:attachRoot = ((New-Item -ItemType Directory "TestDrive:\plans-attach").FullName -replace '\\', '/').TrimEnd('/')

        function newAttachPlan([string] $name, [string] $state) {
            $path = "$script:attachRoot/$name.md"
            Set-Content $path @("# $name", "", "## Step 1: x")
            if ($state) { $null = Set-PlanState -PlanFile $path -State $state }
            return $path
        }
    }

    BeforeEach {
        Mock getSessionInfos { @() }
        Mock Get-SessionRecord { $null }
        Mock getSessionModel { $null }
        Mock tryInvokeAgentModelList { $null }
    }

    It "attaches frontmatter state; a plan without frontmatter gets null" {
        $db = @(
            [pscustomobject]@{planFile = (newAttachPlan 'with' 'ready-for-user-review'); cwd = "C:/de"; sessionIds = @()}
            [pscustomobject]@{planFile = (newAttachPlan 'without' $null); cwd = "C:/de"; sessionIds = @()}
        )

        attachEntryInfo $db

        $db[0].state | Should -Be 'ready-for-user-review'
        $db[1].state | Should -BeNullOrEmpty
    }

    It "attaches the frontmatter next-step pointer" {
        $plan = newAttachPlan 'pointer' 'ready-to-implement'
        $null = Set-PlanState -PlanFile $plan -First 'Step 1: x'
        $db = @([pscustomobject]@{planFile = $plan; cwd = "C:/de"; sessionIds = @()})

        attachEntryInfo $db

        $db[0].nextStep | Should -Be 'Step 1: x'
    }

    It "attaches Enter's target: resume the one unspent session, fresh with none, pick with several" {
        Mock getSessionInfos { param($sessionIds) @($sessionIds | Where-Object { $_ } | ForEach-Object {
            [pscustomobject]@{sid = $_; lastActive = Get-Date; summary = 's'}
        }) }
        Mock Get-SessionRecord { if ($SessionId -ne 'spent') { @{ steps = @('Step 1') } } }
        Mock getSessionModel { 'opus-x' }
        $db = @(
            [pscustomobject]@{planFile = (newAttachPlan 'one-unspent' 'ready-to-implement'); cwd = "C:/de"; sessionIds = @('sid-1', 'spent'); harness = 'claude'}
            [pscustomobject]@{planFile = (newAttachPlan 'all-spent' 'ready-to-implement'); cwd = "C:/de"; sessionIds = @('spent'); harness = 'claude'}
            [pscustomobject]@{planFile = (newAttachPlan 'no-session' 'ready-to-implement'); cwd = "C:/de"; sessionIds = @(); harness = 'claude'}
            [pscustomobject]@{planFile = (newAttachPlan 'two-unspent' 'ready-to-implement'); cwd = "C:/de"; sessionIds = @('sid-1', 'sid-2'); harness = 'claude'}
        )

        attachEntryInfo $db

        @($db.enterKind) | Should -Be @('resume', 'fresh', 'fresh', 'pick')
        $db[0].enterRow.kind     | Should -Be 'session'
        $db[0].enterRow.info.sid | Should -Be 'sid-1'
        $db[0].enterRow.model    | Should -Be 'opus-x'
        $db[0].enterRow.widget.ownModel | Should -Be 'opus-x'   # the widget is set up on the target row
        $db[1].enterRow.kind     | Should -Be 'fresh'
        $db[1].enterRow.widget.harness | Should -Be 'claude'
    }
    It "a handed-off session is spent, so Enter launches fresh even though its step is still open" {
        Mock getSessionInfos { param($sessionIds) @($sessionIds | Where-Object { $_ } | ForEach-Object {
            [pscustomobject]@{sid = $_; lastActive = (Get-Date).AddMinutes(1); summary = 's'}
        }) }
        Mock Get-SessionRecord { @{ steps = @('Step 1'); handedOff = '2026-12-07T10:00:00+00:00' } }
        $db = @(
            [pscustomobject]@{planFile = (newAttachPlan 'handed-off' 'ready-to-implement'); cwd = "C:/de"; sessionIds = @('sid-1'); harness = 'claude'}
        )

        attachEntryInfo $db

        $db[0].enterKind | Should -Be 'fresh'
    }

    It "attaches a legacy checkpointed plan's migrated state" {
        Mock getSessionInfos { @([pscustomobject]@{sid = 'sid-1'; lastActive = (Get-Date).AddMinutes(1); summary = 's'}) }
        Mock Get-SessionRecord { @{ steps = @('Step 1') } }
        $path = "$script:attachRoot/ckpt.md"
        Set-Content $path @("---", "current-unit:", "  first: `"Step 1: x`"", "  state: checkpointed", "---", "# ckpt", "", "## Step 1: x")
        $db = @([pscustomobject]@{planFile = $path; cwd = "C:/de"; sessionIds = @("sid-1")})

        attachEntryInfo $db

        $db[0].state     | Should -Be 'ready-to-implement'
        $db[0].enterKind | Should -Be 'resume'
    }
}

Describe "refreshIfChanged" {
    BeforeAll {
        $script:rfRoot = ((New-Item -ItemType Directory "TestDrive:\plans-refresh").FullName -replace '\\', '/').TrimEnd('/')
    }

    BeforeEach {
        Mock Get-SessionRecords { @{} }
        function newRefreshPlan([string] $name) {
            $path = "$script:rfRoot/$name.md"
            Set-Content $path "# $name"
            return $path
        }
        function newRefreshEntry([string] $path) {
            [pscustomobject]@{planFile = $path; cwd = "C:/de"; sessionIds = @()}
        }
        function newRefreshDb() {
            $db = [System.Collections.Generic.List[object]]::new()
            foreach ($p in $args) { $db.Add((newRefreshEntry $p)) }
            return $db
        }
    }

    It "initializes mtimes without flagging a change or updating" {
        Mock updateEntryInfo { }
        $a = newRefreshPlan 'a'; $b = newRefreshPlan 'b'
        $db = newRefreshDb $a $b

        refreshIfChanged $db | Should -BeFalse

        $db[0]._mt | Should -Not -BeNull
        $db[1]._mt | Should -Not -BeNull
        Should -Invoke updateEntryInfo -Times 0
    }

    It "updates only the entry whose plan file was touched, and reports the change once" {
        Mock updateEntryInfo { }
        $a = newRefreshPlan 'a'; $b = newRefreshPlan 'b'
        $db = newRefreshDb $a $b
        refreshIfChanged $db | Out-Null

        (Get-Item $b).LastWriteTime = (Get-Date).AddSeconds(60)
        refreshIfChanged $db | Should -BeTrue
        Should -Invoke updateEntryInfo -Times 1

        refreshIfChanged $db | Should -BeFalse
        Should -Invoke updateEntryInfo -Times 1
    }

    It "skips a missing plan file (no mtime recorded, no update)" {
        Mock updateEntryInfo { }
        $a = newRefreshPlan 'a'
        $db = newRefreshDb $a "$script:rfRoot/gone.md"   # does not exist

        refreshIfChanged $db | Should -BeFalse

        $db[1]._mt | Should -Be $null
        Should -Invoke updateEntryInfo -Times 0
    }

    It "refreshes a touched entry's frontmatter, leaving an untouched entry alone" {
        Mock getSessionInfos { @() }
        Mock tryInvokeAgentModelList { $null }
        $a = newRefreshPlan 'a'; $b = newRefreshPlan 'b'
        $null = Set-PlanState -PlanFile $a -State 'ready-to-refine'
        $null = Set-PlanState -PlanFile $b -State 'ready-to-refine'
        $db = newRefreshDb $a $b
        attachEntryInfo $db   # the context's initial read (buildLauncherContext does this)
        $db[0].state | Should -Be 'ready-to-refine'
        $db[1].state | Should -Be 'ready-to-refine'
        refreshIfChanged $db | Should -BeFalse   # first call: initializes mtimes, no change

        $null = Set-PlanState -PlanFile $b -State 'ready-to-implement'
        (Get-Item $b).LastWriteTime = (Get-Date).AddSeconds(60)
        refreshIfChanged $db | Should -BeTrue

        $db[1].state | Should -Be 'ready-to-implement'   # refreshed
        $db[0].state | Should -Be 'ready-to-refine'      # untouched, unchanged
    }
    It "re-reads the session records when a plan changed, before updating its entry" {
        Mock updateEntryInfo { $script:recordsWhenUpdated = $entry.sessionRecords }
        Mock Get-SessionRecords { @{ 'rec-1' = @{ planFile = $b; handedOff = 'now' } } }
        $a = newRefreshPlan 'a'; $b = newRefreshPlan 'b'
        $db = newRefreshDb $a $b
        refreshIfChanged $db | Out-Null
        Should -Invoke Get-SessionRecords -Times 0

        (Get-Item $b).LastWriteTime = (Get-Date).AddSeconds(60)
        refreshIfChanged $db | Should -BeTrue

        Should -Invoke Get-SessionRecords -Times 1 -Exactly
        $script:recordsWhenUpdated['rec-1'].handedOff | Should -Be 'now'
    }
}

Describe "buildLauncherContext" {
    It "includes the last run's report" {
        Mock loadLauncherDb { [System.Collections.Generic.List[object]]::new() }
        Mock Get-SessionRecords { @{} }
        Mock saveDb { }
        Mock attachEntryInfo { }
        Mock getHarnessDescriptors { @() }
        Mock getPlansDir { 'C:/plans' }
        Mock getSyncPath { @{ path = $null; notice = $null } }
        Mock readRunReport { [pscustomobject]@{ stepsClosed = @('Step 1: a','Step 2: b') } }

        @((buildLauncherContext).runReport.stepsClosed) | Should -Be @('Step 1: a','Step 2: b')
    }
    It "attaches the session records before the live scan, so a live record-only session makes its plan live" {
        $entry = [pscustomobject]@{planFile = 'C:/plans/a.md'; cwd = 'C:/de'; sessionIds = @(); harness = 'pi'}
        Mock loadLauncherDb { $db = [System.Collections.Generic.List[object]]::new(); $db.Add($entry); ,$db }
        Mock Get-SessionRecords { @{ 'rec-1' = @{ planFile = 'C:/plans/a.md' } } }
        Mock saveDb { }
        Mock attachEntryInfo { }
        Mock getHarnessDescriptors { @(@{ name = 'pi'; liveProcessName = 'python.exe' }) }
        Mock getLiveSessionRecords { ,@(@{ session_id = 'rec-1'; cwd = $null; harness = 'pi' }) }
        Mock getPlansDir { 'C:/plans' }
        Mock getSyncPath { @{ path = $null; notice = $null } }
        Mock readRunReport { $null }

        $ctx = buildLauncherContext

        $ctx.liveSessionIds        | Should -Contain 'rec-1'
        $ctx.orphans               | Should -Not -Contain 'rec-1'
        isLive $ctx.db[0] $ctx.liveSessionIds | Should -BeTrue
    }
    It "notices a companion file left behind by an ended plan, naming it" {
        Mock loadLauncherDb { [System.Collections.Generic.List[object]]::new() }
        Mock Get-SessionRecords { @{} }
        Mock saveDb { }
        Mock attachEntryInfo { }
        Mock getHarnessDescriptors { @() }
        Mock getPlansDir { 'C:/plans' }
        Mock getSyncPath { @{ path = $null; notice = $null } }
        Mock readRunReport { $null }
        Mock getOrphanedCompanions { @('C:/plans/ended_background.md') }

        $notices = @((buildLauncherContext).notices)

        $notices.Count | Should -Be 1
        $notices[0]    | Should -BeLike '*ended_background.md*'
    }
}

Describe "displayState" {
    It "shows the display label and next-step pointer when both are present" {
        $entry = [pscustomobject]@{state = 'ready-to-implement'; nextStep = 'Step 5: model picker'}
        displayState $entry | Should -Be 'coding: Step 5: model picker'
    }

    It "falls back to the display label alone when there is no pointer" {
        $entry = [pscustomobject]@{state = 'ready-to-refine'; nextStep = $null}
        displayState $entry | Should -Be 'refining'
    }

    It "shows a dash when neither state nor pointer is present" {
        $entry = [pscustomobject]@{state = $null; nextStep = $null}
        displayState $entry | Should -Be '-'
    }

    It "maps ready-for-user-review to reviewing" {
        $entry = [pscustomobject]@{state = 'ready-for-user-review'; nextStep = $null}
        displayState $entry | Should -Be 'reviewing'
    }
}

Describe "indexOfPlan" {
    BeforeAll {
        $script:idxDb = @(
            [pscustomobject]@{planFile = "C:/plans/a.md"; cwd = "C:/de"; sessionIds = @()}
            [pscustomobject]@{planFile = "C:/plans/b.md"; cwd = "C:/de"; sessionIds = @()}
        )
    }

    It "returns the index of the matching planFile" {
        indexOfPlan $script:idxDb "C:/plans/b.md" | Should -Be 1
    }

    It "returns 0 when the planFile is not in the list" {
        indexOfPlan $script:idxDb "C:/plans/gone.md" | Should -Be 0
    }

    It "returns 0 for a null planFile" {
        indexOfPlan $script:idxDb $null | Should -Be 0
    }
}

Describe "isLive" {
    It "returns true when entry has a session_id in the live set" {
        $entry = [pscustomobject]@{sessionIds = @("abc-123")}
        isLive $entry @("abc-123", "other-sid") | Should -BeTrue
    }

    It "returns false when entry has no session_ids in the live set" {
        $entry = [pscustomobject]@{sessionIds = @("abc-123")}
        isLive $entry @("other-sid") | Should -BeFalse
    }

    It "returns false when entry has no session_ids" {
        $entry = [pscustomobject]@{sessionIds = @()}
        isLive $entry @("abc-123") | Should -BeFalse
    }

    It "returns false when live set is empty" {
        $entry = [pscustomobject]@{sessionIds = @("abc-123")}
        isLive $entry @() | Should -BeFalse
    }
    It "counts a session whose record names the plan, though the db doesn't list it" {
        $entry = [pscustomobject]@{planFile = 'C:/plans/a.md'; sessionIds = @()}
        attachSessionRecords @($entry) @{ 'rec-1' = @{ planFile = 'C:/plans/a.md' } }

        isLive $entry @('rec-1') | Should -BeTrue
    }

    It "doesn't count a session that only relates the plan, which would refuse the plan's launches" {
        $entry = [pscustomobject]@{planFile = 'C:/plans/a.md'; sessionIds = @()}
        attachSessionRecords @($entry) @{ 'rel-1' = @{ planFile = 'C:/plans/o.md'; relatedPlans = @('C:/plans/a.md') } }

        isLive $entry @('rel-1') | Should -BeFalse
    }
}

Describe "closeEntry" {
    BeforeEach {
        $script:recDir = (New-Item -ItemType Directory "TestDrive:\close-$([guid]::NewGuid())").FullName
        Mock Get-SessionWorkstreamDir { $script:recDir }
        Mock Get-SessionRecordLegacyDirs { @() }
        $script:closeDbPath = Join-Path $script:recDir 'db.json'
        $script:own   = '11111111-1111-1111-1111-111111111111'
        $script:other = '22222222-2222-2222-2222-222222222222'
    }

    It "archives each of the entry's sessions, its db's and its records', then drops it and saves the db" {
        $a = [pscustomobject]@{ planFile = 'C:/plans/a.md'; cwd = 'C:/de'; sessionIds = @($script:own); harness = 'claude' }
        $b = [pscustomobject]@{ planFile = 'C:/plans/b.md'; cwd = 'C:/de'; sessionIds = @(); harness = 'claude' }
        $db = [System.Collections.Generic.List[object]]::new(); $db.Add($a); $db.Add($b)
        attachSessionRecords $db @{ $script:other = @{ planFile = 'C:/plans/a.md' } }

        closeEntry $db 0 $script:closeDbPath

        (Get-SessionRecord -SessionId $script:own -WorkstreamDir $script:recDir).lifecycle   | Should -Be 'archived'
        (Get-SessionRecord -SessionId $script:other -WorkstreamDir $script:recDir).lifecycle | Should -Be 'archived'
        @($db.planFile) | Should -Be @('C:/plans/b.md')
        @((loadDb $script:closeDbPath).planFile) | Should -Be @('C:/plans/b.md')
    }

    It "drops an entry with no sessions without writing any record" {
        $db = [System.Collections.Generic.List[object]]::new()
        $db.Add([pscustomobject]@{ planFile = 'C:/plans/a.md'; cwd = 'C:/de'; sessionIds = @(); harness = 'claude' })

        closeEntry $db 0 $script:closeDbPath

        $db.Count | Should -Be 0
        @(Get-ChildItem $script:recDir -Filter '*-*.json') | Should -HaveCount 0
        Test-Path $script:closeDbPath | Should -BeTrue
    }

    It "keeps the entry, and saves nothing, when archiving fails" {
        Mock Set-SessionLifecycle { throw 'sessionRecord.py archive failed' }
        $db = [System.Collections.Generic.List[object]]::new()
        $db.Add([pscustomobject]@{ planFile = 'C:/plans/a.md'; cwd = 'C:/de'; sessionIds = @($script:own); harness = 'claude' })

        { closeEntry $db 0 $script:closeDbPath } | Should -Throw '*archive failed*'

        $db.Count | Should -Be 1
        Test-Path $script:closeDbPath | Should -BeFalse
    }
}

Describe "session records" {
    Context "attachSessionRecords" {
        It "lists the db's sessions and every session whose record names the plan, in any spelling" {
            $a = [pscustomobject]@{planFile = 'C:/Plans/a.md'; sessionIds = @('db-1', 'db-2')}
            $b = [pscustomobject]@{planFile = 'C:/plans/b.md'; sessionIds = @()}
            $records = @{
                'db-1'  = @{ harness = 'pi' }
                'rec-1' = @{ planFile = 'c:\plans\A.md'; harness = 'claude' }
                'rec-2' = @{ planFile = 'C:/plans/other.md' }
                'rec-3' = @{ harness = 'pi' }
            }

            attachSessionRecords @($a, $b) $records

            @($a.sessionRecords.Keys | Sort-Object) | Should -Be @('db-1', 'db-2', 'rec-1')
            $a.sessionRecords['db-1'].harness       | Should -Be 'pi'
            $a.sessionRecords['db-2']               | Should -BeNullOrEmpty
            $b.sessionRecords.Count                 | Should -Be 0
        }

        It "doesn't put the record's sessions in db.json" {
            $entry = [pscustomobject]@{planFile = 'C:/plans/a.md'; cwd = 'C:/de'; sessionIds = @('db-1'); harness = 'pi'}
            attachSessionRecords @($entry) @{ 'rec-1' = @{ planFile = 'C:/plans/a.md' } }

            saveDb @($entry) 'TestDrive:\db-records.json'

            $saved = Get-Content 'TestDrive:\db-records.json' -Raw
            $saved | Should -Not -Match 'rec-1'
            $saved | Should -Not -Match 'sessionRecords'
        }

        It "attaches a session whose record relates the plan apart from the plan's own, in any spelling" {
            $a = [pscustomobject]@{planFile = 'C:/Plans/a.md'; sessionIds = @('db-1')}
            $records = @{
                'rel-1' = @{ planFile = 'C:/plans/other.md'; relatedPlans = @('c:\plans\A.md') }
                'rel-2' = @{ planFile = 'C:/plans/other.md'; relatedPlans = @('C:/plans/b.md') }
                'own-1' = @{ planFile = 'C:/plans/a.md'; relatedPlans = @('C:/plans/a.md') }
                'db-1'  = @{ planFile = 'C:/plans/other.md'; relatedPlans = @('C:/plans/a.md') }
            }

            attachSessionRecords @($a) $records

            @($a.relatedSessionRecords.Keys)                  | Should -Be @('rel-1')
            $a.relatedSessionRecords['rel-1'].planFile       | Should -Be 'C:/plans/other.md'
            @(getEntrySessionIds $a | Sort-Object)            | Should -Be @('db-1', 'own-1')
        }

        It "doesn't put the related sessions in db.json" {
            $entry = [pscustomobject]@{planFile = 'C:/plans/a.md'; cwd = 'C:/de'; sessionIds = @('db-1'); harness = 'pi'}
            attachSessionRecords @($entry) @{ 'rel-1' = @{ planFile = 'C:/plans/o.md'; relatedPlans = @('C:/plans/a.md') } }

            saveDb @($entry) 'TestDrive:\db-related.json'

            Get-Content 'TestDrive:\db-related.json' -Raw | Should -Not -Match 'rel-1'
        }
    }

    Context "getEntrySessionIds" {
        It "is the db's sessions, then the record-only ones, including one the db gained since the attach" {
            $entry = [pscustomobject]@{planFile = 'C:/plans/a.md'; sessionIds = @('db-1')}
            attachSessionRecords @($entry) @{ 'rec-1' = @{ planFile = 'C:/plans/a.md' } }
            $entry.sessionIds = @($entry.sessionIds) + @('new-1')

            @(getEntrySessionIds $entry) | Should -Be @('db-1', 'new-1', 'rec-1')
        }

        It "is the db's sessions for an entry with none attached" {
            @(getEntrySessionIds ([pscustomobject]@{sessionIds = @('db-1', '')})) | Should -Be @('db-1')
        }
    }

    Context "getSessionHarness and getSessionCwd" {
        BeforeEach {
            $entry = [pscustomobject]@{planFile = 'C:/plans/a.md'; cwd = 'C:/entry'; sessionIds = @('db-1', 'db-2'); harness = 'pi'}
            attachSessionRecords @($entry) @{
                'db-1'  = @{ harness = 'claude'; launchCwd = 'C:/launched' }
                'rec-1' = @{ planFile = 'C:/plans/a.md'; harness = 'copilot' }
            }
            Mock Get-SessionRecord { if ($SessionId -eq 'new-1') { @{ harness = 'copilot'; launchCwd = 'C:/new' } } }
        }

        It "are the record's" {
            getSessionHarness $entry 'db-1' | Should -Be 'claude'
            getSessionCwd     $entry 'db-1' | Should -Be 'C:/launched'
        }

        It "are the entry's for a session whose record lacks them, or that has none" {
            getSessionHarness $entry 'db-2'  | Should -Be 'pi'
            getSessionCwd     $entry 'db-2'  | Should -Be 'C:/entry'
            getSessionCwd     $entry 'rec-1' | Should -Be 'C:/entry'
            Should -Invoke Get-SessionRecord -Times 0
        }

        It "read the record directly for a session added since the attach" {
            getSessionHarness $entry 'new-1' | Should -Be 'copilot'
            getSessionCwd     $entry 'new-1' | Should -Be 'C:/new'
        }
    }

    Context "the sessions a plan's launch offers" {
        BeforeAll {
            $script:srRoot = ((New-Item -ItemType Directory "TestDrive:\plans-records").FullName -replace '\\', '/').TrimEnd('/')
        }
        BeforeEach {
            $script:plan = "$script:srRoot/p.md"
            Set-Content $script:plan @('# p', '', '## Step 1: x')
            $null = Set-PlanState -PlanFile $script:plan -State 'ready-to-implement'
            # Each harness's adapter finds only its own sessions' logs.
            $script:logs = @{ pi = @('db-1'); claude = @('rec-1') }
            Mock getSessionInfos { param($sessionIds, $harness) @($sessionIds | Where-Object { $_ -in $script:logs[$harness] } | ForEach-Object {
                [pscustomobject]@{ sid = $_; lastActive = (Get-Date).AddMinutes(1); summary = 's'; path = "C:/logs/$_.jsonl" }
            }) }
            Mock getSessionModel { $null }
            Mock tryInvokeAgentModelList { $null }
            Mock Get-SessionRecord { $null }
            Mock saveDb { }
            Mock Write-Host { }
            Mock clearConsole { }
            Mock launchCl { $script:launched = @{harness = $harness; cwd = $cwd; rest = @($args)}; return 0 }
            $script:entry = [pscustomobject]@{planFile = $script:plan; cwd = 'C:/entry'; sessionIds = @('db-1'); harness = 'pi'}
        }

        It "looks each session up through its own harness, a record-only one included" {
            attachSessionRecords @($script:entry) @{
                'db-1'  = @{ steps = @('Step 1') }
                'rec-1' = @{ planFile = $script:plan; harness = 'claude'; launchCwd = 'C:/rec'; steps = @('Step 1') }
            }

            $shown = getShownSessions $script:entry (Get-PlanState -PlanFile $script:plan)

            @($shown.info.sid | Sort-Object) | Should -Be @('db-1', 'rec-1')
            @($shown | Where-Object { -not $_.spent }).Count | Should -Be 2
        }

        It "resumes a record-only session with its own harness, in its own launch cwd" {
            attachSessionRecords @($script:entry) @{
                'rec-1' = @{ planFile = $script:plan; harness = 'claude'; launchCwd = 'C:/rec'; steps = @('Step 1') }
            }
            $db = [System.Collections.Generic.List[object]]::new(); $db.Add($script:entry)
            attachEntryInfo $db

            $script:entry.enterKind        | Should -Be 'resume'
            $script:entry.enterRow.harness | Should -Be 'claude'
            launchFromMain $db $script:entry @() | Should -BeTrue

            $script:launched.harness | Should -Be 'claude'
            $script:launched.cwd     | Should -Be 'C:/rec'
            $script:launched.rest    | Should -Contain 'rec-1'
        }

        It "lists a hand-off launched in another harness, which the db holds" {
            $script:entry.sessionIds = @('db-1', 'rec-1')
            attachSessionRecords @($script:entry) @{ 'rec-1' = @{ planFile = $script:plan; harness = 'claude' } }

            $shown = getShownSessions $script:entry (Get-PlanState -PlanFile $script:plan)

            @($shown.info.sid | Sort-Object) | Should -Be @('db-1', 'rec-1')
        }
    }

    Context "a session that relates the plan" {
        BeforeAll {
            $script:relRoot = ((New-Item -ItemType Directory "TestDrive:\plans-related").FullName -replace '\\', '/').TrimEnd('/')
        }
        BeforeEach {
            $script:plan = "$script:relRoot/p.md"
            Set-Content $script:plan @('# p', '', '## Step 1: x')
            $null = Set-PlanState -PlanFile $script:plan -State 'ready-to-implement'
            $script:logs = @{ pi = @('db-1', 'db-2', 'db-3', 'db-4'); claude = @('rel-1') }
            Mock getSessionInfos { param($sessionIds, $harness) @($sessionIds | Where-Object { $_ -in $script:logs[$harness] } | ForEach-Object {
                [pscustomobject]@{ sid = $_; lastActive = (Get-Date).AddMinutes(1); summary = 's'; path = "C:/logs/$_.jsonl" }
            }) }
            Mock getSessionModel { $null }
            Mock tryInvokeAgentModelList { $null }
            Mock Get-SessionRecord { $null }
            Mock saveDb { }
            Mock Write-Host { }
            Mock clearConsole { }
            Mock launchCl { $script:launched = @{harness = $harness; cwd = $cwd; planFile = $planFile; rest = @($args)}; return 0 }
            $script:entry = [pscustomobject]@{planFile = $script:plan; cwd = 'C:/entry'; sessionIds = @('db-1'); harness = 'pi'}
            # Its step label matches one of this plan's, which mustn't make it this plan's unspent session.
            $script:relRecord = @{ planFile = 'C:/plans/own.md'; relatedPlans = @($script:plan); harness = 'claude'
                                   launchCwd = 'C:/rel'; steps = @('Step 1') }
        }

        It "is shown after the plan's own sessions, marked related and spent, so Enter doesn't resume it" {
            attachSessionRecords @($script:entry) @{ 'rel-1' = $script:relRecord }

            $shown = getShownSessions $script:entry (Get-PlanState -PlanFile $script:plan)

            @($shown.info.sid)      | Should -Be @('db-1', 'rel-1')
            @($shown.related)       | Should -Be @($false, $true)
            $shown[1].spent         | Should -BeTrue
            (getEnterTarget $shown).kind | Should -Be 'fresh'
        }

        It "doesn't crowd out the plan's own 3 most recent sessions" {
            $script:entry.sessionIds = @('db-1', 'db-2', 'db-3', 'db-4')
            attachSessionRecords @($script:entry) @{ 'rel-1' = $script:relRecord }

            $shown = getShownSessions $script:entry (Get-PlanState -PlanFile $script:plan)

            @($shown | Where-Object { -not $_.related }).Count | Should -Be 3
            @($shown | Where-Object related).info.sid           | Should -Be 'rel-1'
        }

        It "is labelled [related] in the picker" {
            $info = [pscustomobject]@{ sid = 'rel-1-0000-long'; lastActive = [datetime]'2026-12-05 10:00'; summary = 'did things' }

            buildLaunchRowLabel @{ kind = 'session'; info = $info; related = $true } | Should -BeLike 'rel-1-00  `[related`]  2026-12-05 10:00*'
            buildLaunchRowLabel @{ kind = 'session'; info = $info }                  | Should -Not -BeLike '*related*'
        }

        It "resumes under its own plan, with its own harness and launch cwd" {
            attachSessionRecords @($script:entry) @{ 'rel-1' = $script:relRecord }
            $db = [System.Collections.Generic.List[object]]::new(); $db.Add($script:entry)
            $planState = Get-PlanState -PlanFile $script:plan
            $shown = getShownSessions $script:entry $planState
            $row = newSessionRow $script:entry $shown[1].info (newLaunchWidget $script:entry $db $planState.Workflow) -Related

            launchRow $db $script:entry $row 'implement' $planState | Should -BeTrue

            $script:launched.planFile | Should -Be 'C:/plans/own.md'
            $script:launched.harness  | Should -Be 'claude'
            $script:launched.cwd      | Should -Be 'C:/rel'
            $script:launched.rest     | Should -Contain 'rel-1'
        }

        It "resumes under this plan when its record names none of its own" {
            $script:relRecord.Remove('planFile')
            attachSessionRecords @($script:entry) @{ 'rel-1' = $script:relRecord }
            $db = [System.Collections.Generic.List[object]]::new(); $db.Add($script:entry)
            $planState = Get-PlanState -PlanFile $script:plan
            $info = [pscustomobject]@{ sid = 'rel-1'; lastActive = (Get-Date); summary = 's' }
            $row = newSessionRow $script:entry $info (newLaunchWidget $script:entry $db $planState.Workflow) -Related

            launchRow $db $script:entry $row 'implement' $planState | Should -BeTrue

            $script:launched.planFile | Should -Be $script:plan
            $script:launched.rest     | Should -Contain 'rel-1'
        }
    }
}

Describe "getLiveHarnessProcs" {
    It "returns an empty array when no process by that name is found" {
        Mock Get-ProcessCommandLine { }

        @(getLiveHarnessProcs 'copilot.exe') | Should -HaveCount 0
    }

    It "reads the processes by the registry's image name, without its .exe, and projects the command line" {
        Mock Get-ProcessCommandLine { if ($Name -eq 'claude') { [pscustomobject]@{ Id = 1; Name = 'claude'; CommandLine = 'claude.exe --session-id abc' } } }

        $result = @(getLiveHarnessProcs 'claude.exe')

        $result[0].CommandLine | Should -Be 'claude.exe --session-id abc'
    }
}

Describe "getLiveSessionRecords" {
    It "extracts session_id, cwd, and harness from a fresh copilot session cmdline" {
        Mock getLiveHarnessProcs { @([pscustomobject]@{ CommandLine = 'copilot.exe -C C:\roles\de --session-id 11111111-2222-3333-4444-555555555555 --add-dir C:\de' }) }

        $r = getLiveSessionRecords 'copilot' 'copilot.exe'

        $r.Count         | Should -Be 1
        $r[0].session_id | Should -Be '11111111-2222-3333-4444-555555555555'
        $r[0].cwd        | Should -Be 'C:\roles\de'
        $r[0].harness    | Should -Be 'copilot'
    }

    It "extracts session_id from a resumed (--resume=) copilot cmdline with no -C; cwd null" {
        Mock getLiveHarnessProcs { @([pscustomobject]@{ CommandLine = 'copilot.exe --stream off --resume=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee --add-dir C:\de' }) }

        $r = getLiveSessionRecords 'copilot' 'copilot.exe'

        $r[0].session_id | Should -Be 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
        $r[0].cwd        | Should -BeNullOrEmpty
    }

    It "extracts a claude session id from a --session-id cmdline; cwd null (claude carries none)" {
        Mock getLiveHarnessProcs { @([pscustomobject]@{ CommandLine = 'claude.exe --session-id 22222222-3333-4444-5555-666666666666 do the thing' }) }

        $r = getLiveSessionRecords 'claude' 'claude.exe'

        $r[0].session_id | Should -Be '22222222-3333-4444-5555-666666666666'
        $r[0].cwd        | Should -BeNullOrEmpty
        $r[0].harness    | Should -Be 'claude'
    }

    It "extracts a claude session id from a --resume cmdline (space-separated)" {
        Mock getLiveHarnessProcs { @([pscustomobject]@{ CommandLine = 'claude.exe --resume 33333333-4444-5555-6666-777777777777' }) }

        $r = getLiveSessionRecords 'claude' 'claude.exe'

        $r[0].session_id | Should -Be '33333333-4444-5555-6666-777777777777'
    }

    It "dedups the parent+fork processes that share a session id" {
        Mock getLiveHarnessProcs {
            @(
                [pscustomobject]@{ CommandLine = 'copilot.exe -C C:\roles\de --session-id 11111111-2222-3333-4444-555555555555' },
                [pscustomobject]@{ CommandLine = 'copilot.exe -C C:\roles\de --session-id 11111111-2222-3333-4444-555555555555' }
            )
        }

        (getLiveSessionRecords 'copilot' 'copilot.exe').Count | Should -Be 1
    }

    It "returns one record per distinct session" {
        Mock getLiveHarnessProcs {
            @(
                [pscustomobject]@{ CommandLine = 'copilot.exe -C C:\a --session-id 11111111-1111-1111-1111-111111111111' },
                [pscustomobject]@{ CommandLine = 'copilot.exe -C C:\b --session-id 22222222-2222-2222-2222-222222222222' }
            )
        }

        (getLiveSessionRecords 'copilot' 'copilot.exe').Count | Should -Be 2
    }

    It "skips a process cmdline with no session id" {
        Mock getLiveHarnessProcs { @([pscustomobject]@{ CommandLine = 'copilot.exe --help' }) }

        (getLiveSessionRecords 'copilot' 'copilot.exe').Count | Should -Be 0
    }

    It "returns an empty array when no processes are live" {
        Mock getLiveHarnessProcs { @() }

        (getLiveSessionRecords 'claude' 'claude.exe').Count | Should -Be 0
    }

    It "matches a custom-harness session cmdline (e.g. python.exe running a script) when a cmdlineFilter is given" {
        Mock getLiveHarnessProcs { @([pscustomobject]@{ CommandLine = 'python.exe "C:\tools\customtool\customtool.py" --session-id 44444444-5555-6666-7777-888888888888' }) }

        $r = getLiveSessionRecords 'customtool' 'python.exe' 'customtool.py'

        $r.Count         | Should -Be 1
        $r[0].session_id | Should -Be '44444444-5555-6666-7777-888888888888'
        $r[0].harness    | Should -Be 'customtool'
    }

    It "skips a python.exe cmdline that doesn't match the cmdlineFilter (an unrelated python process)" {
        Mock getLiveHarnessProcs { @([pscustomobject]@{ CommandLine = 'python.exe --session-id 44444444-5555-6666-7777-888888888888' }) }

        (getLiveSessionRecords 'customtool' 'python.exe' 'customtool.py').Count | Should -Be 0
    }
}

Describe "resolveHarnessSessions" {
    BeforeEach {
        $script:live       = [System.Collections.Generic.HashSet[string]]::new()
        $script:orphans    = [System.Collections.Generic.List[string]]::new()
        $script:harnessMap = @{}
    }

    It "marks a known session live by id and stamps entry+map harness" {
        $entry   = [pscustomobject]@{planFile='f.md'; cwd='C:/de'; sessionIds=@('sid-1'); harness='claude'}
        $records = @(@{ session_id='sid-1'; cwd=$null; harness='claude' })

        resolveHarnessSessions @($entry) $records $script:live $script:orphans $script:harnessMap $false

        $script:live                | Should -Contain 'sid-1'
        $entry.harness              | Should -Be 'claude'
        $script:harnessMap['sid-1'] | Should -Be 'claude'
    }

    It "cwd-matches a new session to the sole unoccupied entry when cwd-matching is allowed" {
        $entry   = [pscustomobject]@{planFile='f.md'; cwd='C:/de'; sessionIds=@(); harness='copilot'}
        $records = @(@{ session_id='new-sid'; cwd='C:/de'; harness='copilot' })

        resolveHarnessSessions @($entry) $records $script:live $script:orphans $script:harnessMap $true

        $entry.sessionIds | Should -Contain 'new-sid'
        $entry.harness    | Should -Be 'copilot'
        $script:live      | Should -Contain 'new-sid'
        $script:orphans   | Should -Not -Contain 'new-sid'
    }

    It "orphans a new session with a matching cwd when cwd-matching is disallowed (claude)" {
        $entry   = [pscustomobject]@{planFile='f.md'; cwd='C:/de'; sessionIds=@(); harness='claude'}
        $records = @(@{ session_id='new-sid'; cwd='C:/de'; harness='claude' })

        resolveHarnessSessions @($entry) $records $script:live $script:orphans $script:harnessMap $false

        $script:orphans      | Should -Contain 'new-sid'
        @($entry.sessionIds) | Should -HaveCount 0
    }

    It "treats a new session as orphan when no cwd matches" {
        $entry   = [pscustomobject]@{planFile='f.md'; cwd='C:/other'; sessionIds=@(); harness='copilot'}
        $records = @(@{ session_id='new-sid'; cwd='C:/de'; harness='copilot' })

        resolveHarnessSessions @($entry) $records $script:live $script:orphans $script:harnessMap $true

        $script:orphans               | Should -Contain 'new-sid'
        $script:harnessMap['new-sid'] | Should -Be 'copilot'
    }

    It "treats a session with null cwd as orphan when untracked" {
        $entry   = [pscustomobject]@{planFile='f.md'; cwd='C:/de'; sessionIds=@(); harness='copilot'}
        $records = @(@{ session_id='resumed-sid'; cwd=$null; harness='copilot' })

        resolveHarnessSessions @($entry) $records $script:live $script:orphans $script:harnessMap $true

        $script:orphans | Should -Contain 'resumed-sid'
    }

    It "does not cwd-match an entry already occupied by a live session" {
        $entry   = [pscustomobject]@{planFile='f.md'; cwd='C:/de'; sessionIds=@('live-1'); harness='copilot'}
        $records = @(@{ session_id='live-1'; cwd='C:/de'; harness='copilot' }, @{ session_id='new-sid'; cwd='C:/de'; harness='copilot' })

        resolveHarnessSessions @($entry) $records $script:live $script:orphans $script:harnessMap $true

        $script:orphans      | Should -Contain 'new-sid'
        @($entry.sessionIds) | Should -HaveCount 1
    }

    It "orphans a new session when cwd matches multiple entries" {
        $e1      = [pscustomobject]@{planFile='f1.md'; cwd='C:/de'; sessionIds=@(); harness='copilot'}
        $e2      = [pscustomobject]@{planFile='f2.md'; cwd='C:/de'; sessionIds=@(); harness='copilot'}
        $records = @(@{ session_id='new-sid'; cwd='C:/de'; harness='copilot' })

        resolveHarnessSessions @($e1,$e2) $records $script:live $script:orphans $script:harnessMap $true

        $script:orphans   | Should -Contain 'new-sid'
        @($e1.sessionIds) | Should -HaveCount 0
        @($e2.sessionIds) | Should -HaveCount 0
    }

    It "doesn't duplicate an already-present session id" {
        $entry   = [pscustomobject]@{planFile='f.md'; cwd='C:/de'; sessionIds=@('sid-1'); harness='claude'}
        $records = @(@{ session_id='sid-1'; cwd=$null; harness='claude' })

        resolveHarnessSessions @($entry) $records $script:live $script:orphans $script:harnessMap $false

        @($entry.sessionIds) | Should -HaveCount 1
    }
    It "marks a live session whose record names the plan live, not an orphan, and leaves the db alone" {
        $entry = [pscustomobject]@{planFile='C:/plans/f.md'; cwd='C:/de'; sessionIds=@(); harness='pi'}
        attachSessionRecords @($entry) @{ 'rec-1' = @{ planFile = 'C:/plans/f.md' } }
        $records = @(@{ session_id='rec-1'; cwd=$null; harness='pi' })

        resolveHarnessSessions @($entry) $records $script:live $script:orphans $script:harnessMap $false

        $script:live         | Should -Contain 'rec-1'
        $script:orphans      | Should -Not -Contain 'rec-1'
        @($entry.sessionIds) | Should -HaveCount 0
    }
}

Describe "openInEditor" {
    It "does nothing when Open-FileInEditor isn't on PATH" {
        Mock Get-Command { $null } -ParameterFilter { $Name -eq 'Open-FileInEditor' }

        { openInEditor 'C:/plans/foo.md' } | Should -Not -Throw
    }

    It "invokes Open-FileInEditor with the path when available" {
        $script:invoked = $null
        function Open-FileInEditor { param($p) $script:invoked = $p }

        openInEditor 'C:/plans/foo.md'

        $script:invoked | Should -Be 'C:/plans/foo.md'
    }
}

Describe "getResumeArgs" {
    It "claude uses space-separated --resume" {
        $r = getResumeArgs 'claude' 'sid-1'
        $r | Should -Be @('--resume', 'sid-1')
    }

    It "copilot uses the --resume=<id> form" {
        $r = getResumeArgs 'copilot' 'sid-1'
        $r | Should -Be @('--resume=sid-1')
    }

    It "any custom (non-copilot) harness uses space-separated --resume" {
        $r = getResumeArgs 'customtool' 'sid-1'
        $r | Should -Be @('--resume', 'sid-1')
    }
}

Describe "getDefaultHarness" {
    BeforeEach { resetLauncherMemos }
    AfterAll { resetLauncherMemos }
    It "returns the first selected harness" {
        Mock Get-AgentHarnessContributions { harnessLayers @('customtool', 'claude') }

        getDefaultHarness | Should -Be 'customtool'
    }

    It "returns the sole selected harness" {
        Mock Get-AgentHarnessContributions { harnessLayers @('claude') }

        getDefaultHarness | Should -Be 'claude'
    }
}

Describe "getHarnessDescriptor" {
    BeforeEach { resetLauncherMemos }
    AfterAll { resetLauncherMemos }
    It "returns a selected built-in with prefs's properties" {
        Mock Get-AgentHarnessContributions { harnessLayers @('claude') }

        (getHarnessDescriptor 'claude').liveProcessName | Should -Be 'claude.exe'
    }

    It "returns null for a built-in no layer selects" {
        Mock Get-AgentHarnessContributions { harnessLayers @('claude') }

        getHarnessDescriptor 'pi' | Should -BeNullOrEmpty
    }
}

Describe "getHarnessDescriptors" {
    BeforeEach { resetLauncherMemos }
    AfterAll { resetLauncherMemos }
    It "includes the selected harnesses in selection order, with a higher layer's own harness" {
        Mock Get-AgentHarnessContributions { harnessLayers @('customtool', 'claude') @{ customtool = @{ pickerKey = 'X' } } }

        @((getHarnessDescriptors).name) | Should -Be @('customtool', 'claude')
    }
}

Describe "harnessSupportsHeadless" {
    It "true for a descriptor declaring a headless flag" {
        harnessSupportsHeadless @{ name = 'myharness'; headlessFlag = '--headless' } | Should -BeTrue
    }

    It "false for a descriptor with none" {
        harnessSupportsHeadless @{ name = 'claude' } | Should -BeFalse
    }

    It "false for a null descriptor (unregistered harness)" {
        harnessSupportsHeadless $null | Should -BeFalse
    }
}

Describe "getHeadlessArgs" {
    It "returns the descriptor's own flag" {
        $r = getHeadlessArgs @{ headlessFlag = '--headless' }
        $r | Should -Be @('--headless')
    }

    It "returns nothing for a descriptor with no flag" {
        $r = getHeadlessArgs @{ name = 'claude' }
        $r.Count | Should -Be 0
    }

    It "returns nothing for a null descriptor" {
        $r = getHeadlessArgs $null
        $r.Count | Should -Be 0
    }
}

Describe "getClExtraArgs" {
    It "claude prepends -Harness:claude" {
        $r = getClExtraArgs 'claude' $null @('a', 'b')
        $r | Should -Be @('-Harness:claude', 'a', 'b')
    }

    It "copilot prepends -Harness:copilot" {
        $r = getClExtraArgs 'copilot' $null @('a', 'b')
        $r | Should -Be @('-Harness:copilot', 'a', 'b')
    }

    It "claude with no user args yields just -Harness:claude" {
        $r = getClExtraArgs 'claude' $null @()
        $r | Should -Be @('-Harness:claude')
    }

    It "passes the plan as a quoted -PlanFile token, after the harness" {
        $r = getClExtraArgs 'claude' 'C:/plans/my plan.md' @('a')
        $r | Should -Be @('-Harness:claude', '-PlanFile:"C:/plans/my plan.md"', 'a')
    }
}

Describe "buildClCommandLine" {
    It "passes a flag token through and quotes a value token" {
        buildClCommandLine @('-Harness:claude', 'do the thing') | Should -Be '& cl -Harness:claude "do the thing"'
    }

    It "leaves a pre-quoted colon-form token intact, so a multi-value parameter arrives as one token" {
        buildClCommandLine @('-CommitRepo:"C:/repos/myrepo","C:/repos/myotherrepo"') |
            Should -Be '& cl -CommitRepo:"C:/repos/myrepo","C:/repos/myotherrepo"'
    }

    It "doubles a quote inside a value" {
        buildClCommandLine @('say "hi"') | Should -Be '& cl "say ""hi"""'
    }

    It "is a bare cl call when there are no args" {
        buildClCommandLine @() | Should -Be '& cl'
    }
}

Describe "buildChildCommand" {
    It "runs the cursor guard, then cl, then the exit propagation" {
        Mock getCursorGuardScript { 'GUARD' }

        buildChildCommand @('-Harness:claude', 'do the thing') |
            Should -Be 'GUARD; & cl -Harness:claude "do the thing"; exit $LASTEXITCODE'
    }

    It "-Unattended: passes it through to getCursorGuardScript" {
        Mock getCursorGuardScript { '' }

        buildChildCommand @() -Unattended

        Should -Invoke getCursorGuardScript -ParameterFilter { $Unattended -eq $true }
    }

    # The reason the trailing exit exists: pwsh adopts $LASTEXITCODE as its own exit code only when
    # the -EncodedCommand script ends on a native command, so a harness that fails inside cl reaches
    # pl as a clean 0, and pl's next redraw wipes whatever the harness printed.
    It "gives the child pwsh the exit code of a native command run inside cl" {
        Mock getCursorGuardScript { '$null = 1' }
        $cmd = 'function cl { pwsh -NoProfile -Command "exit 3" }; ' + (buildChildCommand @())
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))

        $proc = Start-Process pwsh -ArgumentList @('-NoLogo', '-NoProfile', '-EncodedCommand', $encoded) `
            -NoNewWindow -PassThru -Wait

        $proc.ExitCode | Should -Be 3
    }
}

Describe "resolveCommitRepoPath" {
    It "resolves a bare name as a prat repo id" {
        Mock Get-PratRepoRoot { 'C:\repos\myrepo' } -ParameterFilter { $id -eq 'myrepo' }

        resolveCommitRepoPath 'myrepo' | Should -Be 'C:/repos/myrepo'
    }

    It "returns null for an id the repo index doesn't know" {
        Mock Get-PratRepoRoot { $null }

        resolveCommitRepoPath 'nosuchrepo' | Should -BeNullOrEmpty
    }

    It "takes an entry containing a separator as a path" {
        Mock Get-PratRepoRoot { throw 'a path should not be looked up as an id' }

        resolveCommitRepoPath 'C:\repos\myrepo' | Should -Be 'C:/repos/myrepo'
    }

    It "expands a leading ~" {
        Mock Get-PratRepoRoot { throw 'a path should not be looked up as an id' }

        resolveCommitRepoPath '~/myrepo' | Should -Be (normalizePath "$home/myrepo")
    }
}

Describe "getRepoBranch" {
    BeforeAll {
        $script:bareDir = (New-Item -ItemType Directory "TestDrive:\not-a-repo").FullName
        if (& git -C $script:bareDir rev-parse --git-dir 2>$null) {
            throw "TestDrive sits inside a git repo, so the no-working-tree case can't be exercised here."
        }
        $script:repoDir = (New-Item -ItemType Directory "TestDrive:\a-repo").FullName
        & git -C $script:repoDir init --initial-branch=myfeature *> $null
    }

    It "returns the checked-out branch" {
        getRepoBranch $script:repoDir | Should -Be 'myfeature'
    }

    It "returns null where there is no git working tree" {
        getRepoBranch $script:bareDir | Should -BeNullOrEmpty
    }
}
Describe "repoHasBranch" {
    BeforeAll {
        $script:branchRepo = (New-Item -ItemType Directory "TestDrive:\branch-repo").FullName
        & git -C $script:branchRepo init --initial-branch=main *> $null
        & git -C $script:branchRepo config user.email 'test@example.com' *> $null
        & git -C $script:branchRepo config user.name 'Test' *> $null
        & git -C $script:branchRepo commit --allow-empty -m seed *> $null
        & git -C $script:branchRepo branch 'topic/sub' *> $null
        $script:branchBareDir = (New-Item -ItemType Directory "TestDrive:\branch-not-a-repo").FullName
    }

    It "finds a branch that exists" {
        repoHasBranch $script:branchRepo 'topic/sub' | Should -BeTrue
    }

    It "does not find a branch that doesn't exist" {
        repoHasBranch $script:branchRepo 'feature' | Should -BeFalse
    }

    It "does not mistake a branch below a name for the name itself" {
        # `for-each-ref refs/heads/topic` matches refs/heads/topic/sub as well, so the match is on the whole name.
        repoHasBranch $script:branchRepo 'topic' | Should -BeFalse
    }

    It "returns false where there is no git working tree" {
        repoHasBranch $script:branchBareDir 'main' | Should -BeFalse
    }
}


Describe "resolveCommitGrant" {
    BeforeEach {
        Mock Get-PratRepoRoot { "C:/repos/$id" }
        Mock getRepoBranch { 'feature' }
        Mock repoHasBranch { $false }
    }

    It "returns null when the plan declares no grant" {
        resolveCommitGrant ([pscustomobject]@{ CommitBranch = $null; CommitRepos = @() }) | Should -BeNullOrEmpty
    }

    It "resolves every repo, with no problems when each has the branch checked out" {
        $grant = resolveCommitGrant ([pscustomobject]@{ CommitBranch = 'feature'; CommitRepos = @('myrepo', 'myotherrepo') })

        $grant.branch      | Should -Be 'feature'
        @($grant.repoPaths) | Should -Be @('C:/repos/myrepo', 'C:/repos/myotherrepo')
        @($grant.problems)  | Should -HaveCount 0
    }

    It "reports the repo that is on another branch" {
        Mock getRepoBranch { if ($repoPath -like '*myotherrepo*') { 'someoneelses' } else { 'feature' } }

        $grant = resolveCommitGrant ([pscustomobject]@{ CommitBranch = 'feature'; CommitRepos = @('myrepo', 'myotherrepo') })

        @($grant.problems) | Should -HaveCount 1
        $grant.problems[0] | Should -BeLike '*myotherrepo*'
        $grant.problems[0] | Should -BeLike "*someoneelses*"
    }

    It "treats a repo on main without the branch as pending, not a problem" {
        # The grant still holds: the session creates the branch there before it commits.
        Mock getRepoBranch { if ($repoPath -like '*myotherrepo*') { 'main' } else { 'feature' } }

        $grant = resolveCommitGrant ([pscustomobject]@{ CommitBranch = 'feature'; CommitRepos = @('myrepo', 'myotherrepo') })

        @($grant.problems) | Should -HaveCount 0
        @($grant.pending)  | Should -Be @('C:/repos/myotherrepo')
    }

    It "reports a repo on main whose branch exists but isn't checked out" {
        # Nothing to create, so the fix is a checkout, which is the user's.
        Mock getRepoBranch { 'main' }
        Mock repoHasBranch { $true }

        $grant = resolveCommitGrant ([pscustomobject]@{ CommitBranch = 'feature'; CommitRepos = @('myrepo') })

        @($grant.problems) | Should -HaveCount 1
        $grant.problems[0] | Should -BeLike '*myrepo*'
        @($grant.pending)  | Should -HaveCount 0
    }

    It "reports a repo that isn't a git working tree at all" {
        Mock getRepoBranch { $null }

        $grant = resolveCommitGrant ([pscustomobject]@{ CommitBranch = 'feature'; CommitRepos = @('myrepo') })

        @($grant.problems) | Should -HaveCount 1
        $grant.problems[0] | Should -BeLike '*C:/repos/myrepo*'
    }

    It "reports an entry no repo id resolves" {
        Mock Get-PratRepoRoot { $null }

        $grant = resolveCommitGrant ([pscustomobject]@{ CommitBranch = 'feature'; CommitRepos = @('nosuchrepo') })

        @($grant.problems)  | Should -HaveCount 1
        $grant.problems[0]  | Should -BeLike '*nosuchrepo*'
        @($grant.repoPaths) | Should -HaveCount 0
    }

    It "reports a grant that names no repos" {
        $grant = resolveCommitGrant ([pscustomobject]@{ CommitBranch = 'feature'; CommitRepos = @() })

        @($grant.problems) | Should -HaveCount 1
        $grant.problems[0] | Should -BeLike '*no repos*'
    }
}

Describe "getCommitGrantArgs" {
    It "renders the branch and the repo list as two pre-quoted tokens" {
        $r = getCommitGrantArgs @{ branch = 'feature'; repoPaths = @('C:/repos/myrepo', 'C:/repos/myotherrepo'); problems = @() }

        $r | Should -Be @('-CommitBranch:"feature"', '-CommitRepo:"C:/repos/myrepo","C:/repos/myotherrepo"')
    }

    It "renders a single repo" {
        $r = getCommitGrantArgs @{ branch = 'feature'; repoPaths = @('C:/repos/myrepo'); problems = @() }

        $r | Should -Be @('-CommitBranch:"feature"', '-CommitRepo:"C:/repos/myrepo"')
    }

    It "renders nothing when the grant has a problem" {
        $r = getCommitGrantArgs @{ branch = 'feature'; repoPaths = @('C:/repos/myrepo'); problems = @('on main') }

        @($r) | Should -HaveCount 0
    }

    It "renders nothing when there is no grant" {
        @(getCommitGrantArgs $null) | Should -HaveCount 0
    }
}

Describe "getLaunchCommitGrantArgs" {
    BeforeAll {
        $script:grantPlansRoot = ((New-Item -ItemType Directory "TestDrive:\plans-grant").FullName -replace '\\', '/').TrimEnd('/')

        # commit-grant is hand-declared frontmatter — Set-PlanState carries the block but never writes it.
        function newGrantPlan([string] $name, [string] $branch, [string] $repos) {
            $path = "$script:grantPlansRoot/$name.md"
            $lines = @('---', 'current-unit:', '  first: "Step 1: first"', '  state: ready-to-implement')
            if ($branch) { $lines += @('commit-grant:', "  branch: `"$branch`"", "  repos: $repos") }
            Set-Content $path ($lines + @('---', "# $name", '', '## Step 1: first'))
            return $path
        }
    }

    BeforeEach {
        Mock Write-Host { }
        Mock Read-Host { '' }
        Mock Get-PratRepoRoot { "C:/repos/$id" }
        Mock getRepoBranch { 'feature' }
        Mock repoHasBranch { $false }
    }

    It "passes the grant the plan declares, without pausing" {
        $plan = newGrantPlan 'granted' 'feature' '[myrepo, myotherrepo]'

        getLaunchCommitGrantArgs $plan | Should -Be @('-CommitBranch:"feature"', '-CommitRepo:"C:/repos/myrepo","C:/repos/myotherrepo"')
        Should -Invoke Read-Host -Times 0
    }

    It "drops the whole grant, and pauses, when one repo is on another branch" {
        Mock getRepoBranch { if ($repoPath -like '*myotherrepo*') { 'someoneelses' } else { 'feature' } }
        $plan = newGrantPlan 'wrong-branch' 'feature' '[myrepo, myotherrepo]'

        @(getLaunchCommitGrantArgs $plan) | Should -HaveCount 0
        Should -Invoke Read-Host -Times 1
        Should -Invoke Write-Host -ParameterFilter { $Object -like '*myotherrepo*' }
    }

    It "keeps the grant, and pauses, for a repo that still needs the branch created" {
        # The pause is the only way the line is read at all: the launcher clears the console next.
        Mock getRepoBranch { if ($repoPath -like '*myotherrepo*') { 'main' } else { 'feature' } }
        $plan = newGrantPlan 'pending' 'feature' '[myrepo, myotherrepo]'

        getLaunchCommitGrantArgs $plan | Should -Be @('-CommitBranch:"feature"', '-CommitRepo:"C:/repos/myrepo","C:/repos/myotherrepo"')
        Should -Invoke Read-Host -Times 1
        Should -Invoke Write-Host -ParameterFilter { $Object -like '*myotherrepo*' }
    }

    It "passes nothing, and doesn't pause, for a plan with no grant" {
        $plan = newGrantPlan 'ungranted' $null $null

        @(getLaunchCommitGrantArgs $plan) | Should -HaveCount 0
        Should -Invoke Read-Host -Times 0
        Should -Invoke getRepoBranch -Times 0
    }

    It "-NoPause: still warns about a refused grant, but never reads the console" {
        Mock getRepoBranch { if ($repoPath -like '*myotherrepo*') { 'someoneelses' } else { 'feature' } }
        $plan = newGrantPlan 'wrong-branch-nopause' 'feature' '[myrepo, myotherrepo]'

        @(getLaunchCommitGrantArgs $plan -NoPause) | Should -HaveCount 0
        Should -Invoke Read-Host -Times 0
        Should -Invoke Write-Host -ParameterFilter { $Object -like '*myotherrepo*' }
    }

    It "-NoPause: still renders the grant for a pending branch, without reading the console" {
        Mock getRepoBranch { if ($repoPath -like '*myotherrepo*') { 'main' } else { 'feature' } }
        $plan = newGrantPlan 'pending-nopause' 'feature' '[myrepo, myotherrepo]'

        getLaunchCommitGrantArgs $plan -NoPause | Should -Be @('-CommitBranch:"feature"', '-CommitRepo:"C:/repos/myrepo","C:/repos/myotherrepo"')
        Should -Invoke Read-Host -Times 0
    }
}

Describe "commitGrantRefusedReason" {
    BeforeAll {
        $script:refusedPlansRoot = ((New-Item -ItemType Directory "TestDrive:\plans-grant-refused").FullName -replace '\\', '/').TrimEnd('/')

        function newRefusedGrantPlan([string] $name, [string] $branch, [string] $repos) {
            $path = "$script:refusedPlansRoot/$name.md"
            $lines = @('---', 'current-unit:', '  first: "Step 1: first"', '  state: ready-to-implement')
            if ($branch) { $lines += @('commit-grant:', "  branch: `"$branch`"", "  repos: $repos") }
            Set-Content $path ($lines + @('---', "# $name", '', '## Step 1: first'))
            return $path
        }
    }

    BeforeEach {
        Mock Get-PratRepoRoot { "C:/repos/$id" }
        Mock getRepoBranch { 'feature' }
        Mock repoHasBranch { $false }
    }

    It "refuses a plan with no grant declared — branch-review can't commit without one" {
        $plan = newRefusedGrantPlan 'none' $null $null
        commitGrantRefusedReason $plan | Should -Be 'no commit grant declared'
    }

    It "null for a grant every repo qualifies for" {
        $plan = newRefusedGrantPlan 'ok' 'feature' '[myrepo]'
        commitGrantRefusedReason $plan | Should -BeNullOrEmpty
    }

    It "null for a grant only pending a branch create — the session can still make progress" {
        Mock getRepoBranch { 'main' }
        $plan = newRefusedGrantPlan 'pending' 'feature' '[myrepo]'
        commitGrantRefusedReason $plan | Should -BeNullOrEmpty
    }

    It "names the problem for a refused grant" {
        Mock getRepoBranch { 'someoneelses' }
        $plan = newRefusedGrantPlan 'refused' 'feature' '[myrepo]'
        commitGrantRefusedReason $plan | Should -Match 'someoneelses'
    }
}

Describe "getModelList" {
    It "returns null when the model-list command is absent" {
        Mock tryInvokeAgentModelList { $null }

        getModelList 'claude' | Should -BeNullOrEmpty
    }

    It "returns null when the harness key is absent from the table" {
        Mock tryInvokeAgentModelList { @{ claude = @{ small = @{ displayName = 'Haiku'; model = 'Haiku'; relativeCost = 1 } } } }

        getModelList 'copilot' | Should -BeNullOrEmpty
    }

    It "returns a cost-sorted list with <default> appended" {
        Mock tryInvokeAgentModelList {
            @{ claude = @{
                large  = @{ displayName = 'Opus';   model = 'Opus';   relativeCost = 5 }
                small  = @{ displayName = 'Haiku';  model = 'Haiku';  relativeCost = 1 }
                medium = @{ displayName = 'Sonnet'; model = 'Sonnet'; relativeCost = 3 }
            } }
        }

        $list = getModelList 'claude'

        @($list.displayName) | Should -Be @('Haiku', 'Sonnet', 'Opus', '<default>')
        $list[-1].model      | Should -BeNullOrEmpty
    }
}

Describe "cycleIndex" {
    It "advances forward" {
        cycleIndex 0 3 1 | Should -Be 1
    }

    It "wraps forward past the end" {
        cycleIndex 2 3 1 | Should -Be 0
    }

    It "moves backward" {
        cycleIndex 2 3 -1 | Should -Be 1
    }

    It "wraps backward past the start" {
        cycleIndex 0 3 -1 | Should -Be 2
    }

    It "stays at 0 for an empty list, rather than dividing by zero" {
        cycleIndex 0 0 1 | Should -Be 0
    }
}

Describe "advanceWidgetField" {
    It "advances the named field's index, wrapping, and reports the mutation" {
        $widget = @{ modelList = @(1, 2, 3); modelIndex = 2 }

        $changed = advanceWidgetField $widget 'model' 1

        $widget.modelIndex | Should -Be 0
        $changed           | Should -BeTrue
    }

    It "cycles any named field the same way, not just 'model'" {
        $widget = @{ fooList = @(1, 2); fooIndex = 0 }

        advanceWidgetField $widget 'foo' 1

        $widget.fooIndex | Should -Be 1
    }

    It "is a no-op for a field with no list" {
        $widget = @{ modelList = $null; modelIndex = 0 }

        $changed = advanceWidgetField $widget 'model' 1

        $widget.modelIndex | Should -Be 0
        $changed           | Should -BeFalse
    }
}

Describe "launch widget" {
    BeforeAll {
        $script:widgetPlansRoot = ((New-Item -ItemType Directory "TestDrive:\plans-widget").FullName -replace '\\', '/').TrimEnd('/')

        # mytool's list has the session's model; claude's doesn't. Costs give a deterministic order.
        function widgetModelTable {
            @{
                mytool   = @{ local = @{ displayName = 'Local'; model = 'local';  relativeCost = 0 }
                            opus  = @{ displayName = 'Opus';  model = 'opus-x'; relativeCost = 5 } }
                claude = @{ sonnet = @{ displayName = 'Sonnet'; model = 'Sonnet'; relativeCost = 2 } }
            }
        }

        function newWidget([string] $entryHarness = 'mytool', [string] $workflow = 'step-review') {
            $entry = [pscustomobject]@{ planFile = "$script:widgetPlansRoot/w.md"; cwd = 'C:/de'; sessionIds = @(); harness = $entryHarness }
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
            return newLaunchWidget $entry $db $workflow
        }

        function sessionRow($widget, [string] $model, [string] $harness = 'mytool') {
            return @{ kind = 'session'; info = [pscustomobject]@{ sid = 'sid-1' }; harness = $harness; model = $model; widget = $widget }
        }
        function freshRow($widget) { return @{ kind = 'fresh'; phase = 'implement'; widget = $widget } }
    }

    BeforeEach {
        Mock tryInvokeAgentModelList { widgetModelTable }
        Mock getHarnessPickerOptions { [ordered]@{ P = 'mytool'; C = 'claude' } }
        Mock saveDb { }
        Mock launchCl { 0 }
        Mock clearRunReport { }
        Mock showLaunchError { }
    }

    It "on the fresh row: the entry's harness, on the default model" {
        $widget = newWidget 'claude'

        resetLaunchWidget $widget (freshRow $widget)

        $widget.harness            | Should -Be 'claude'
        getLaunchWidgetModel $widget | Should -BeNullOrEmpty
        $widget.modelList[$widget.modelIndex].displayName | Should -Be '<default>'
    }

    It "on the fresh row: the plan's remembered model for its phase, when the harness's list has it" {
        $widget = newWidget 'mytool'
        $widget.entry | Add-Member models @{implement = 'opus-x'} -Force

        resetLaunchWidget $widget (freshRow $widget)

        getLaunchWidgetModel $widget | Should -Be 'opus-x'
    }

    It "on the fresh row: <default> when the remembered model for its phase isn't in the harness's list" {
        $widget = newWidget 'claude'
        $widget.entry | Add-Member models @{implement = 'opus-x'} -Force

        resetLaunchWidget $widget (freshRow $widget)

        getLaunchWidgetModel $widget | Should -BeNullOrEmpty
        @($widget.modelList.displayName) | Should -Be @('Sonnet', '<default>')   # not appended, as a session's own is
    }
    It "the fresh row for each phase starts on that phase's model, and on <default> with none" -TestCases @(
        @{ phase = 'refine';    models = @{refine = 'opus-x'};    expected = 'opus-x' }
        @{ phase = 'implement'; models = @{implement = 'opus-x'}; expected = 'opus-x' }
        @{ phase = 'plan';      models = @{plan = 'opus-x'};      expected = 'opus-x' }
        @{ phase = 'discuss';   models = @{discuss = 'opus-x'};   expected = 'opus-x' }
        @{ phase = 'review';    models = @{review = 'opus-x'};    expected = 'opus-x' }
        @{ phase = 'implement'; models = @{refine = 'opus-x'};    expected = $null }
        @{ phase = 'implement'; models = $null;                   expected = $null }
    ) {
        param($phase, $models, $expected)
        $widget = newWidget 'mytool'
        if ($models) { $widget.entry | Add-Member models $models -Force }
        $row = @{ kind = 'fresh'; phase = $phase; widget = $widget }

        resetLaunchWidget $widget $row

        getLaunchWidgetModel $widget | Should -Be $expected
    }

    It "a fresh implement launch records models.implement and leaves models.refine alone" {
        $plan  = "$script:widgetPlansRoot/w.md"
        Set-Content $plan @('# w', '', '## Step 1: first')
        $null  = Set-PlanState -PlanFile $plan -State 'ready-to-implement'
        $entry = [pscustomobject]@{ planFile = $plan; cwd = 'C:/de'; sessionIds = @(); harness = 'mytool' }
        $entry | Add-Member models @{refine = 'opus-x'} -Force
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        $widget = newLaunchWidget $entry $db 'tick-tock'
        $row    = @{ kind = 'fresh'; phase = 'implement'; widget = $widget }
        resetLaunchWidget $widget $row
        # Pick the local model (index 0)
        $widget.modelIndex = 0

        $null = launchRow $db $entry $row 'implement' (Get-PlanState -PlanFile $plan)

        $entry.models.implement | Should -Be 'local'
        $entry.models.refine    | Should -Be 'opus-x'
    }

    # The second and later launches for a plan read the entry back from db.json, where ConvertFrom-Json
    # makes `models` a PSObject. Both sites index it by phase, which a PSObject can't do.
    It "the fresh row's model comes from the remembered models of an entry loaded from the db file" {
        $plan = "$script:widgetPlansRoot/w-loaded-read.md"
        Set-Content $plan @('# w', '', '## Step 1: first')
        Set-Content "TestDrive:\db-models-loaded-read.json" `
            "[{""planFile"":""$plan"",""cwd"":""C:/de"",""sessionIds"":[],""harness"":""mytool"",""models"":{""refine"":""opus-x""}}]"
        $entry  = (loadDb "TestDrive:\db-models-loaded-read.json")[0]
        $db     = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        $widget = newLaunchWidget $entry $db 'tick-tock'

        resetLaunchWidget $widget @{ kind = 'fresh'; phase = 'refine'; widget = $widget }

        getLaunchWidgetModel $widget | Should -Be 'opus-x'
    }

    It "a fresh launch records its phase's model on an entry loaded from the db file" {
        $plan  = "$script:widgetPlansRoot/w-loaded-write.md"
        Set-Content $plan @('# w', '', '## Step 1: first')
        $null  = Set-PlanState -PlanFile $plan -State 'ready-to-implement'
        Set-Content "TestDrive:\db-models-loaded-write.json" `
            "[{""planFile"":""$plan"",""cwd"":""C:/de"",""sessionIds"":[],""harness"":""mytool"",""models"":{""refine"":""opus-x""}}]"
        $entry  = (loadDb "TestDrive:\db-models-loaded-write.json")[0]
        $db     = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        $widget = newLaunchWidget $entry $db 'tick-tock'
        $row    = @{ kind = 'fresh'; phase = 'implement'; widget = $widget }
        resetLaunchWidget $widget $row
        # Pick the local model (index 0)
        $widget.modelIndex = 0

        $null = launchRow $db $entry $row 'implement' (Get-PlanState -PlanFile $plan)

        $entry.models.implement | Should -Be 'local'
        $entry.models.refine    | Should -Be 'opus-x'
    }

    It "an unrecognized workflow is tick-tock, as endsRunAtPhaseBoundary reads it" {
        $widget = newWidget 'mytool' 'bogus'

        $widget.workflowList[$widget.workflowIndex] | Should -Be 'tick-tock'
    }

    It "on a session row: the session's own harness and model, so Enter resumes" {
        $widget = newWidget 'mytool'

        resetLaunchWidget $widget (sessionRow $widget 'opus-x')

        $widget.harness              | Should -Be 'mytool'
        getLaunchWidgetModel $widget | Should -Be 'opus-x'
        launchWidgetChanged $widget  | Should -BeFalse
        (getLaunchWidgetLines $widget)[0] | Should -BeLike '*Enter: resume*mytool: Opus*'
    }

    It "a session model the list doesn't have shows raw, and launches as is" {
        $widget = newWidget 'claude'

        resetLaunchWidget $widget (sessionRow $widget 'claude-opus-9' 'claude')

        getLaunchWidgetModel $widget      | Should -Be 'claude-opus-9'
        (getLaunchWidgetLines $widget)[0] | Should -BeLike '*claude: claude-opus-9*'
    }

    It "a session whose log names no model shows it as unknown, and launches with no --model" {
        $widget = newWidget 'claude'

        resetLaunchWidget $widget (sessionRow $widget $null 'claude')

        getLaunchWidgetModel $widget      | Should -BeNullOrEmpty
        (getLaunchWidgetLines $widget)[0] | Should -BeLike '*unknown*'
    }

    It "changing the model on a session row turns Enter into a hand-off" {
        $widget = newWidget 'mytool'
        $row    = sessionRow $widget 'local'
        resetLaunchWidget $widget $row

        handleLaunchRowKey $row ([pscustomobject]@{Key = 'RightArrow'}) | Should -BeTrue

        getLaunchWidgetModel $widget      | Should -Be 'opus-x'
        launchWidgetChanged $widget       | Should -BeTrue
        (getLaunchWidgetLines $widget)[0] | Should -BeLike '*Enter: hand off to a new session*'

        handleLaunchRowKey $row ([pscustomobject]@{Key = 'LeftArrow'}) | Should -BeTrue
        launchWidgetChanged $widget | Should -BeFalse
    }

    It "H on a session row switches harness and model list for this launch, leaving the entry's harness alone" {
        $widget = newWidget 'mytool'
        $row    = sessionRow $widget 'opus-x'
        resetLaunchWidget $widget $row

        handleLaunchRowKey $row ([pscustomobject]@{Key = 'H'}) | Should -BeTrue

        $widget.harness                      | Should -Be 'claude'
        @($widget.modelList.displayName)     | Should -Be @('Sonnet', '<default>')
        launchWidgetChanged $widget          | Should -BeTrue
        $widget.entry.harness                | Should -Be 'mytool'
        Should -Invoke saveDb -Times 0 -Exactly
    }

    It "H back to the session's own harness restores its own model, so Enter resumes again" {
        $widget = newWidget 'mytool'
        $row    = sessionRow $widget 'opus-x'
        resetLaunchWidget $widget $row

        handleLaunchRowKey $row ([pscustomobject]@{Key = 'H'})
        handleLaunchRowKey $row ([pscustomobject]@{Key = 'H'})

        getLaunchWidgetModel $widget | Should -Be 'opus-x'
        launchWidgetChanged $widget  | Should -BeFalse
    }

    It "H on the fresh row persists the harness to the entry, with the new harness's models" {
        $widget = newWidget 'mytool'
        $row    = freshRow $widget
        resetLaunchWidget $widget $row

        handleLaunchRowKey $row ([pscustomobject]@{Key = 'H'}) | Should -BeTrue

        $widget.entry.harness            | Should -Be 'claude'
        @($widget.modelList.displayName) | Should -Be @('Sonnet', '<default>')
        Should -Invoke saveDb -Times 1 -Exactly
    }

    It "moving to another row discards a change" {
        $widget = newWidget 'mytool'
        $row    = sessionRow $widget 'local'
        resetLaunchWidget $widget $row
        handleLaunchRowKey $row ([pscustomobject]@{Key = 'RightArrow'})

        resetLaunchWidget $widget (freshRow $widget)
        resetLaunchWidget $widget $row

        getLaunchWidgetModel $widget | Should -Be 'local'
    }

    It "W cycles the plan's workflow, writes it, and shows it on its own line" {
        $plan = "$script:widgetPlansRoot/w.md"
        Set-Content $plan @('# w', '', '## Step 1: first')
        $widget = newWidget 'mytool' 'tick-tock'
        $row    = freshRow $widget
        resetLaunchWidget $widget $row

        handleLaunchRowKey $row ([pscustomobject]@{Key = 'W'}) $row | Should -BeTrue

        (Get-PlanState -PlanFile $plan).Workflow | Should -Be 'step-review'
        (getLaunchWidgetLines $widget)[1]        | Should -Be '  [W] workflow: step-review'
    }

    It "W into branch-review also prompts for and writes the commit grant" {
        $plan = "$script:widgetPlansRoot/w.md"
        Set-Content $plan @('# w', '', '## Step 1: first')
        $widget = newWidget 'mytool' 'step-review'
        $row    = freshRow $widget
        resetLaunchWidget $widget $row
        Mock getRepoBranch { 'myBranch' }
        Mock Read-Host { param($Prompt) if ($Prompt -match 'Branch') { '' } else { 'de, prat' } }

        handleLaunchRowKey $row ([pscustomobject]@{Key = 'W'}) $row

        (Get-PlanState -PlanFile $plan).CommitBranch | Should -Be 'myBranch'
    }

    It "offers N only on a session row" {
        $widget = newWidget 'mytool'
        resetLaunchWidget $widget (freshRow $widget)
        (getLaunchWidgetLines $widget)[0] | Should -Not -BeLike '*`[N`]*'
        (getLaunchWidgetLines $widget)[0] | Should -BeLike '*Enter: start a fresh session*'

        resetLaunchWidget $widget (sessionRow $widget 'local')
        (getLaunchWidgetLines $widget)[0] | Should -BeLike '*`[N`] hand off to a new session*'
    }

    It "names a priced model's cost, and no cost for the default model" {
        $widget = newWidget 'mytool'
        resetLaunchWidget $widget (sessionRow $widget 'opus-x')
        (getLaunchWidgetLines $widget)[0] | Should -BeLike '*Opus (cost x5)*'

        resetLaunchWidget $widget (freshRow $widget)
        (getLaunchWidgetLines $widget)[0] | Should -Not -BeLike '*cost*'
    }

    It "a harness with no model list shows the harness alone, and ←/→ do nothing" {
        Mock tryInvokeAgentModelList { $null }
        $widget = newWidget 'mytool'
        $row    = freshRow $widget
        resetLaunchWidget $widget $row

        handleLaunchRowKey $row ([pscustomobject]@{Key = 'RightArrow'}) | Should -BeFalse
        getLaunchWidgetModel $widget      | Should -BeNullOrEmpty
        (getLaunchWidgetLines $widget)[0] | Should -BeLike '*Enter: start a fresh session   mytool   *'
    }
}

Describe "handleLaunchRowKey" {
    It "N on a session row marks it to hand off to a new session, and selects it" {
        $row = @{ kind = 'session'; info = [pscustomobject]@{ sid = 'sid-1' }; widget = @{} }

        handleLaunchRowKey $row ([pscustomobject]@{Key = 'N'}) | Should -Be 'select'
        $row.handOff | Should -BeTrue
    }

    It "N on the fresh row does nothing: there's no session to hand off" {
        $row = @{ kind = 'fresh'; widget = @{} }

        handleLaunchRowKey $row ([pscustomobject]@{Key = 'N'}) | Should -BeFalse
        $row.ContainsKey('handOff') | Should -BeFalse
    }

    It "ignores any other key" {
        $row = @{ kind = 'fresh'; widget = @{ modelList = @(1, 2); modelIndex = 0 } }

        handleLaunchRowKey $row ([pscustomobject]@{Key = 'X'}) | Should -BeFalse
        $row.widget.modelIndex | Should -Be 0
    }
}

Describe "getCursorGuardScript" {
    It "checks the console cursor position and offers a pause to read startup output" {
        $script = getCursorGuardScript

        $script | Should -Match 'CursorLeft'
        $script | Should -Match 'CursorTop'
        $script | Should -Match 'Read-Host'
    }

    It "-Unattended: no pause, since nobody is at the console to answer it" {
        getCursorGuardScript -Unattended | Should -Be ''
    }
}

Describe "getModelArgs" {
    It "returns no args for a null model (<default>)" {
        $r = getModelArgs $null
        $r.Count | Should -Be 0
    }

    It "returns --model <name> for a chosen model" {
        $r = getModelArgs 'Opus'
        $r | Should -Be @('--model', 'Opus')
    }
}

Describe "pickFromList" {
    BeforeEach {
        Mock Write-Host { }
        Mock clearConsole { }
        Mock getConsoleWidth { 200 }
    }

    It "unhandled keys are no-ops when no onKey is supplied" {
        $keys = [System.Collections.Generic.Queue[object]]::new()
        $keys.Enqueue([pscustomobject]@{Key = 'LeftArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'RightArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'Enter'})
        Mock readListKey { $keys.Dequeue() }

        $result = pickFromList @('a', 'b') { param($i) $i }

        $result | Should -Be 0
    }

    It "does not re-invoke the label function on Up/Down navigation (no wasted work for expensive labels)" {
        $keys = [System.Collections.Generic.Queue[object]]::new()
        $keys.Enqueue([pscustomobject]@{Key = 'DownArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'UpArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'Enter'})
        Mock readListKey { $keys.Dequeue() }
        $script:labelCalls = 0
        $labelFn = { param($i) $script:labelCalls++; $i }

        pickFromList @('a', 'b') $labelFn

        $script:labelCalls | Should -Be 2   # once per item, computed once up front — not per render
    }

    It "invokes onKey with the selected item and the key, for a key it doesn't handle itself" {
        $keys = [System.Collections.Generic.Queue[object]]::new()
        $keys.Enqueue([pscustomobject]@{Key = 'RightArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'I'})
        $keys.Enqueue([pscustomobject]@{Key = 'Enter'})
        Mock readListKey { $keys.Dequeue() }
        $calls = [System.Collections.Generic.List[object]]::new()
        $onKey = { param($item, $key) $calls.Add(@{item = $item; key = $key.Key}); $false }
        $item = @{ n = 'x' }

        $result = pickFromList @($item) { param($i) $i.n } 'title' 0 $onKey

        $result        | Should -Be 0
        $calls.Count   | Should -Be 2
        $calls[0].key  | Should -Be 'RightArrow'
        $calls[1].key  | Should -Be 'I'
    }

    It "does not hand the picker's own keys to onKey" {
        $keys = [System.Collections.Generic.Queue[object]]::new()
        $keys.Enqueue([pscustomobject]@{Key = 'DownArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'UpArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'Enter'})
        Mock readListKey { $keys.Dequeue() }
        $calls = [System.Collections.Generic.List[object]]::new()
        $onKey = { param($item, $key) $calls.Add($key.Key); $false }

        pickFromList @('a', 'b') { param($i) $i } 'title' 0 $onKey

        $calls.Count | Should -Be 0
    }

    It "recomputes labels when onKey reports a mutation, so it shows before Enter" {
        $keys = [System.Collections.Generic.Queue[object]]::new()
        $keys.Enqueue([pscustomobject]@{Key = 'RightArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'Enter'})
        Mock readListKey { $keys.Dequeue() }
        $script:writes = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { param($Object) $script:writes.Add([string]$Object) }
        $item = [pscustomobject]@{ n = 0 }
        $onKey = { param($i, $k) $i.n += 1; $true }

        pickFromList @($item) { param($i) "n=$($i.n)" } 'title' 0 $onKey

        ($script:writes -join '|') | Should -Match 'n=1'
    }

    It "leaves labels alone when onKey reports no mutation" {
        $keys = [System.Collections.Generic.Queue[object]]::new()
        $keys.Enqueue([pscustomobject]@{Key = 'RightArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'Enter'})
        Mock readListKey { $keys.Dequeue() }
        $script:labelCalls = 0
        $onKey = { param($i, $k) $false }

        pickFromList @('a', 'b') { param($i) $script:labelCalls++; $i } 'title' 0 $onKey

        $script:labelCalls | Should -Be 2   # the up-front pass only
    }

    It "Escape returns null" {
        Mock readListKey { [pscustomobject]@{Key = 'Escape'} }

        pickFromList @('a', 'b') { param($i) $i } | Should -BeNullOrEmpty
    }

    It "truncates a label wider than the console instead of letting it wrap" {
        Mock getConsoleWidth { 10 }
        Mock readListKey { [pscustomobject]@{Key = 'Enter'} }
        $script:writes = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { param($Object) $script:writes.Add([string]$Object) }

        pickFromList @('0123456789012345') { param($i) $i }

        ($script:writes -join '|') | Should -Not -Match '0123456789012345'
        ($script:writes -join '|') | Should -Match '…'
    }

    It "Down then Up navigates, wrapping past the start" {
        $keys = [System.Collections.Generic.Queue[object]]::new()
        $keys.Enqueue([pscustomobject]@{Key = 'DownArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'UpArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'UpArrow'})   # wraps to the last item
        $keys.Enqueue([pscustomobject]@{Key = 'Enter'})
        Mock readListKey { $keys.Dequeue() }

        $result = pickFromList @('a', 'b') { param($i) $i }

        $result | Should -Be 1
    }

    It "Down past the last item wraps to the first" {
        $keys = [System.Collections.Generic.Queue[object]]::new()
        $keys.Enqueue([pscustomobject]@{Key = 'DownArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'DownArrow'})   # wraps to the first item
        $keys.Enqueue([pscustomobject]@{Key = 'Enter'})
        Mock readListKey { $keys.Dequeue() }

        pickFromList @('a', 'b') { param($i) $i } | Should -Be 0
    }
    It "returns the selected index when onKey answers 'select', as Enter does" {
        $keys = [System.Collections.Generic.Queue[object]]::new()
        $keys.Enqueue([pscustomobject]@{Key = 'DownArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'C'})
        Mock readListKey { $keys.Dequeue() }
        $onKey = { param($i, $k) if ($k.Key -eq 'C') { 'select' } else { $false } }

        pickFromList @('a', 'b', 'c') { param($i) $i } 'title' 0 $onKey | Should -Be 1
    }

    It "renders the caller's footer for the selected item, below the list, on every render" {
        $keys = [System.Collections.Generic.Queue[object]]::new()
        $keys.Enqueue([pscustomobject]@{Key = 'DownArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'Enter'})
        Mock readListKey { $keys.Dequeue() }
        $script:writes = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { param($Object) $script:writes.Add([string]$Object) }

        pickFromList @('a', 'b') { param($i) $i } 'title' 0 $null { param($i) "footer for $i" } | Out-Null

        $script:writes | Should -Contain 'footer for a'
        $script:writes | Should -Contain 'footer for b'
        $script:writes.IndexOf('footer for a') | Should -BeGreaterThan $script:writes.IndexOf('  b')
    }

    It "calls onSelect with the newly selected item when the selection moves, not when it stays" {
        $keys = [System.Collections.Generic.Queue[object]]::new()
        $keys.Enqueue([pscustomobject]@{Key = 'DownArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'UpArrow'})
        $keys.Enqueue([pscustomobject]@{Key = 'Enter'})
        $keys.Enqueue([pscustomobject]@{Key = 'DownArrow'})   # the one-item list: wraps onto itself
        $keys.Enqueue([pscustomobject]@{Key = 'Enter'})
        Mock readListKey { $keys.Dequeue() }
        # Not `$selected`: the hook runs inside pickFromList, whose own $selected would shadow it.
        $visited = [System.Collections.Generic.List[object]]::new()

        pickFromList @('a', 'b') { param($i) $i } 'title' 0 $null $null { param($i) $visited.Add($i) } | Out-Null
        pickFromList @('only') { param($i) $i } 'title' 0 $null $null { param($i) $visited.Add($i) } | Out-Null

        @($visited) | Should -Be @('b', 'a')
    }
}

Describe "truncateLabel" {
    It "returns the label unchanged when it fits" {
        truncateLabel 'abc' 10 | Should -Be 'abc'
    }

    It "truncates and appends an ellipsis when over width, capped at the given width" {
        $r = truncateLabel '0123456789' 5
        $r        | Should -Be '0123…'
        $r.Length | Should -Be 5
    }

    It "hard-truncates with no room for an ellipsis when width is 1" {
        truncateLabel 'abcdef' 1 | Should -Be 'a'
    }

    It "returns an empty string when width is 0 or less" {
        truncateLabel 'abcdef' 0  | Should -Be ''
        truncateLabel 'abcdef' -1 | Should -Be ''
    }
}

Describe "buildRowFields" {
    It "splits a row into two lines: identity (name) on line 1, state/next-step on line 2" {
        $entry = [pscustomobject]@{planFile = 'C:/plans/a.md'; enterKind = 'fresh'; state = 'ready-to-refine'; nextStep = 'Step 9: the launch UI'}

        $f = buildRowFields $entry $false $false $false 10 200

        $f.nameField | Should -Match 'a\.md'
        $f.nameField | Should -Not -Match 'Step 9'
        $f.detail    | Should -Match 'refining'
        $f.detail    | Should -Match 'Step 9'
    }

    It "puts the cross-machine flag on its own field, kept off the name line" {
        $entry = [pscustomobject]@{planFile = 'C:/plans/a.md'; enterKind = 'fresh'; state = 'ready-to-refine'; nextStep = 'Step 1: x'}

        $f = buildRowFields $entry $false $false $true 50 200

        $f.nameField  | Should -Not -Match 'other-machine'
        $f.crossField | Should -Match 'other-machine'
    }

    It "leaves both lines unchanged when the row fits the console width" {
        $entry = [pscustomobject]@{planFile = 'C:/plans/a.md'; enterKind = 'fresh'; state = 'ready-to-refine'; nextStep = 'Step 1: x'}

        $f = buildRowFields $entry $false $false $false 10 200

        $f.nameField | Should -Match 'a\.md'
        $f.detail    | Should -Match 'Step 1'
        $f.detail    | Should -Not -Match '…'
    }

    It "truncates name and detail independently so each line stays within the width" {
        $entry = [pscustomobject]@{planFile = 'C:/plans/a-very-long-plan-file-name-indeed.md'; enterKind = 'fresh'; state = 'ready-to-implement'; nextStep = 'Step 42: another very long next step name'}

        $f = buildRowFields $entry $false $false $false 50 30

        # Line 1 = prefix(2) + status(10) + nameField; line 2 = indent(12) + detail.
        ($f.prefix.Length + $f.status.Length + $f.nameField.Length) | Should -BeLessOrEqual 30
        ($f.indent.Length + $f.detail.Length)                       | Should -BeLessOrEqual 30
        $f.nameField | Should -Match '…'
        $f.detail    | Should -Match '…'
    }
    It "the marker names what Enter does: <expected>" -TestCases @(
        @{ kind = 'fresh';  live = $false; changed = $false; expected = '[fresh]' }
        @{ kind = 'resume'; live = $false; changed = $false; expected = '[resume]' }
        @{ kind = 'resume'; live = $false; changed = $true;  expected = '[hand off]' }
        @{ kind = 'pick';   live = $false; changed = $false; expected = '[pick]' }
        @{ kind = 'resume'; live = $true;  changed = $false; expected = '[live]' }
    ) {
        param($kind, $live, $changed, $expected)
        $widget = @{ harness = 'h'; ownHarness = 'h'; modelIndex = [int] $changed; ownModelIndex = 0; modelList = $null }
        $entry  = [pscustomobject]@{planFile = 'C:/plans/a.md'; enterKind = $kind; enterRow = @{ kind = 'x'; widget = $widget }}

        $f = buildRowFields $entry $false $live $false 10 200

        $f.status.TrimEnd() | Should -Be $expected
        $f.status.Length    | Should -Be 10
    }

    It "shows the model Enter would launch with after the name, and none on a pick row" {
        Mock tryInvokeAgentModelList { @{ claude = @{ large = @{ displayName = 'Opus'; model = 'opus-x'; relativeCost = 5 } } } }
        $entry  = [pscustomobject]@{planFile = 'C:/plans/a.md'; harness = 'claude'; models = @{implement = 'opus-x'}; enterKind = 'fresh'}
        $widget = newLaunchWidget $entry $null 'tick-tock'
        $entry | Add-Member enterRow @{ kind = 'fresh'; phase = 'implement'; widget = $widget }
        resetLaunchWidget $widget $entry.enterRow

        $f = buildRowFields $entry $false $false $false 10 200
        $f.modelField | Should -Match 'claude: Opus'
        $f.nameField  | Should -Not -Match 'Opus'

        $entry.enterKind = 'pick'
        (buildRowFields $entry $false $false $false 10 200).modelField | Should -BeNullOrEmpty
    }

    It "truncates the model field to what's left of line 1" {
        $widget = @{ harness = 'a-very-long-harness-name'; modelList = $null }
        $entry  = [pscustomobject]@{planFile = 'C:/plans/a.md'; enterKind = 'fresh'; enterRow = @{ kind = 'fresh'; widget = $widget }}

        $f = buildRowFields $entry $false $false $false 10 30

        ($f.prefix.Length + $f.status.Length + $f.nameField.Length + $f.modelField.Length) | Should -BeLessOrEqual 30
    }
}


Describe "updatePresenceFile" {
    It "writes a presence file with current machine's plan files" {
        $syncDir = "TestDrive:\presence-write"
        $null = New-Item -ItemType Directory $syncDir
        $db = @([pscustomobject]@{planFile = "C:/plans/mine.md"; state = "ready"; cwd = "C:/de"; sessionIds = @()})

        updatePresenceFile $db $syncDir

        $ownFile = "$syncDir/.plan-tracking/$env:COMPUTERNAME.json"
        Test-Path $ownFile           | Should -BeTrue
        $data = Get-Content $ownFile -Raw | ConvertFrom-Json
        $data.plans                  | Should -Contain "C:/plans/mine.md"
        $data.machine                | Should -Be $env:COMPUTERNAME
    }
}

Describe "getCrossMachineFlags" {
    It "returns empty when syncPath is null" {
        getCrossMachineFlags $null | Should -HaveCount 0
    }

    It "flags a plan that appears on another machine" {
        $syncDir = "TestDrive:\cross-flags1"
        $null = New-Item -ItemType Directory "$syncDir/.plan-tracking" -Force
        @{machine = "other-pc"; plans = @("C:/plans/foo.md")} | ConvertTo-Json |
            Set-Content "$syncDir/.plan-tracking/other-pc.json"

        $flags = getCrossMachineFlags $syncDir

        $flags | Should -Contain "C:/plans/foo.md"
    }

    It "doesn't flag a plan not present on any other machine" {
        $syncDir = "TestDrive:\cross-flags2"
        $null = New-Item -ItemType Directory "$syncDir/.plan-tracking" -Force
        @{machine = "other-pc"; plans = @("C:/plans/something-else.md")} | ConvertTo-Json |
            Set-Content "$syncDir/.plan-tracking/other-pc.json"

        $flags = getCrossMachineFlags $syncDir

        $flags | Should -Not -Contain "C:/plans/not-there.md"
    }

    It "does not read own machine file as cross-machine" {
        $syncDir = "TestDrive:\cross-flags3"
        $null = New-Item -ItemType Directory "$syncDir/.plan-tracking" -Force
        # Write a presence file named after THIS machine
        @{machine = $env:COMPUTERNAME; plans = @("C:/plans/own.md")} | ConvertTo-Json |
            Set-Content "$syncDir/.plan-tracking/$env:COMPUTERNAME.json"

        $flags = getCrossMachineFlags $syncDir

        $flags | Should -Not -Contain "C:/plans/own.md"
    }

    It "ignores entries whose lastSeen is older than 7 days" {
        $syncDir = "TestDrive:\cross-stale"
        $null = New-Item -ItemType Directory "$syncDir/.plan-tracking" -Force
        @{machine = "other-pc"; plans = @("C:/plans/stale.md"); lastSeen = (Get-Date).AddDays(-8).ToString('o')} |
            ConvertTo-Json | Set-Content "$syncDir/.plan-tracking/other-pc.json"

        $flags = getCrossMachineFlags $syncDir

        $flags | Should -Not -Contain "C:/plans/stale.md"
    }

    It "includes entries whose lastSeen is within 7 days" {
        $syncDir = "TestDrive:\cross-recent"
        $null = New-Item -ItemType Directory "$syncDir/.plan-tracking" -Force
        @{machine = "other-pc"; plans = @("C:/plans/recent.md"); lastSeen = (Get-Date).AddDays(-1).ToString('o')} |
            ConvertTo-Json | Set-Content "$syncDir/.plan-tracking/other-pc.json"

        $flags = getCrossMachineFlags $syncDir

        $flags | Should -Contain "C:/plans/recent.md"
    }
}

Describe "checkSyncPath" {
    It "returns path when it exists" {
        $dir = "TestDrive:\sync-exists"
        $null = New-Item -ItemType Directory $dir

        $result = checkSyncPath (Resolve-Path $dir).Path

        $result.path   | Should -Not -BeNullOrEmpty
        $result.notice | Should -BeNullOrEmpty
    }

    It "returns null path and notice when path does not exist" {
        $result = checkSyncPath "TestDrive:\sync-missing"

        $result.path   | Should -BeNull
        $result.notice | Should -Not -BeNullOrEmpty
    }

    It "returns null path and no notice when path is null" {
        $result = checkSyncPath $null

        $result.path   | Should -BeNull
        $result.notice | Should -BeNullOrEmpty
    }
}

Describe "openProject" {
    BeforeAll {
        $script:plansRoot = ((New-Item -ItemType Directory "TestDrive:\plans-open").FullName -replace '\\', '/').TrimEnd('/')

        # Creates a plan file with one step heading; $state $null leaves it without frontmatter.
        function newPlan([string] $name, [string] $state) {
            $path = "$script:plansRoot/$name.md"
            Set-Content $path @("# $name", "", "## Step 1: first")
            if ($state) { $null = Set-PlanState -PlanFile $path -State $state }
            return $path
        }

        function newDb($entry) {
            $db = [System.Collections.Generic.List[object]]::new()
            $db.Add($entry)
            return ,$db
        }

        function newEntry([string] $planFile, [string[]] $sessionIds = @(), [string] $harness = 'claude') {
            return [pscustomobject]@{planFile = $planFile; cwd = "C:/de"; sessionIds = $sessionIds; harness = $harness}
        }

        function newInfo([string] $sid, [datetime] $lastActive) {
            return [pscustomobject]@{sid = $sid; lastActive = $lastActive; summary = "summary of $sid"}
        }
    }

    AfterAll { resetLauncherMemos }
    BeforeEach {
        resetLauncherMemos
        Mock saveDb { }
        Mock Write-Host { }
        Mock clearConsole { }
        Mock Read-Host { "" }
        Mock getSessionInfos { @() }
        Mock Get-SessionRecord { $null }   # no session has a record unless a test gives it one
        Mock tryInvokeAgentModelList { $null }
        Mock pickFromList { return 0 }   # selects the sole fresh row by default now that fresh launches route through the picker too
        $script:launched = $null
        Mock launchCl {
            $script:launched = @{harness = $harness; cwd = $cwd; planFile = $planFile; rest = @($args)}
            return 0
        }
    }

    It "live entry: does not launch, returns false" {
        $entry = newEntry (newPlan 'live' 'ready-to-implement') @("live-sid")
        $db    = newDb $entry

        $result = openProject $db $entry @("live-sid")

        $result | Should -BeFalse
        Should -Invoke launchCl -Times 0
    }

    It "ready-to-implement + no sessions: fresh launch with do-the-next-step prompt" {
        $plan  = newPlan 'rti' 'ready-to-implement'
        $entry = newEntry $plan
        $db    = newDb $entry

        $result = openProject $db $entry @()

        $result                   | Should -BeTrue
        $script:launched.planFile | Should -Be $plan
        $script:launched.rest     | Should -Contain "Please do the next step in $plan"
    }

    It "ready-to-refine + no sessions: fresh launch with the refine-the-next-step prompt" {
        $plan  = newPlan 'rtp' 'ready-to-refine'
        $entry = newEntry $plan
        $db    = newDb $entry

        openProject $db $entry @()

        $script:launched.rest     | Should -Contain "Please refine the next step in $plan"
    }

    It "ready-to-refine in step-review: the prompt asks for the implementation too" {
        # workflow is declared by hand — Set-PlanState carries the key but never writes it.
        $plan = "$script:plansRoot/rtp-sr.md"
        Set-Content $plan @("---", "current-unit:", "  first: `"Step 1: first`"", "  state: ready-to-refine",
                            "workflow: step-review", "---", "# rtp-sr", "", "## Step 1: first")
        $entry = newEntry $plan
        $db    = newDb $entry

        openProject $db $entry @()

        $script:launched.rest     | Should -Contain "Please refine (if needed) and implement the next step in $plan"
    }

    It "ready-for-user-review + no sessions: fresh launch with the review prompt" {
        $plan  = newPlan 'cc' 'ready-for-user-review'
        $entry = newEntry $plan
        $db    = newDb $entry

        openProject $db $entry @()

        $script:launched.rest | Should -Contain ('The plan, ' + $plan + ", is in ready-for-user-review state. Please read the plan, check you know where the recent context is, e.g. the last session and which commits in repos, then wait for the user's prompt.")
    }

    It "no frontmatter, but the file has steps: treated as ready-to-refine" {
        $plan  = newPlan 'bare' $null
        $entry = newEntry $plan
        $db    = newDb $entry

        openProject $db $entry @()

        $script:launched.rest     | Should -Contain "Please refine the next step in $plan"
    }

    It "fresh launch: updates cwd and saves db" {
        $entry = newEntry (newPlan 'cwd' 'ready-to-implement')
        $entry.cwd = "C:/old"
        $db    = newDb $entry

        openProject $db $entry @()

        $entry.cwd | Should -Be (normalizePath $PWD.Path)
        Should -Invoke saveDb -Times 1
    }

    It "legacy checkpointed plan: reads as an implement launch, writes the migrated state, keeps old sessions" {
        $plan  = newPlan 'ckpt' $null
        Set-Content $plan @("---", "current-unit:", "  first: `"Step 1: first`"", "  state: checkpointed", "---", "# ckpt", "", "## Step 1: first")
        $entry = newEntry $plan @("old-sid")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'old-sid' (Get-Date)) }
        Mock Get-SessionRecord { @{ steps = @('Step 1') } }
        $script:pickerInitial = $null
        Mock pickFromList { $script:pickerInitial = $initialSelected; return 0 }   # the fresh row, first

        $result = openProject $db $entry @()

        $result                               | Should -BeTrue
        $script:pickerInitial                 | Should -Be 1        # the session's step is still in the plan, so it (below the fresh row) is the default
        (Get-PlanState -PlanFile $plan).State | Should -Be 'ready-to-implement'
        $script:launched.rest                 | Should -Contain "Please do the next step in $plan"
        @($entry.sessionIds)                  | Should -Contain "old-sid"   # kept, alongside the new fresh session id
    }

    It "one resumable session: picker offers the session plus a start-fresh row" {
        $plan  = newPlan 'res1' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        $script:pickerItems = $null
        Mock pickFromList { $script:pickerItems = $items; return 1 }

        $result = openProject $db $entry @()

        $result                     | Should -BeTrue
        @($script:pickerItems)      | Should -HaveCount 2
        $script:pickerItems[0].kind | Should -Be 'fresh'
        $script:launched.rest       | Should -Contain "--resume"
        $script:launched.rest       | Should -Contain "sid-1"
        @($entry.sessionIds)        | Should -Be @("sid-1")    # not clobbered
    }

    It "picking the start-fresh row launches fresh with the state's prompt" {
        $plan  = newPlan 'res-fresh-pick' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock pickFromList { return 0 }    # the fresh row, first

        $result = openProject $db $entry @()

        $result                   | Should -BeTrue
        $script:launched.rest     | Should -Contain "Please do the next step in $plan"
        $script:launched.rest     | Should -Not -Contain "--resume"
        @($entry.sessionIds)      | Should -Contain "sid-1"   # kept, alongside the new fresh session id
    }

    It "default picker selection: the most recent session that isn't spent, else the fresh row (<case>)" -TestCases @(
        @{ case = 'most recent unspent';         records = @{ 'sid-1' = @('Step 1'); 'sid-2' = @('Step 1') }; ExpectedInitial = 1 }
        @{ case = 'most recent spent';           records = @{ 'sid-1' = @('Step 0'); 'sid-2' = @('Step 1') }; ExpectedInitial = 2 }
        @{ case = 'all spent';                   records = @{ 'sid-1' = @('Step 0'); 'sid-2' = @() };         ExpectedInitial = 0 }
    ) {
        param($records, $ExpectedInitial)
        $plan  = newPlan "res-default-$($case -replace ' ', '-')" 'ready-to-implement'
        $entry = newEntry $plan @("sid-1", "sid-2")
        $db    = newDb $entry
        Mock getSessionInfos { @((newInfo 'sid-1' (Get-Date).AddMinutes(2)), (newInfo 'sid-2' (Get-Date).AddMinutes(1))) }
        Mock Get-SessionRecord { @{ steps = $records[$SessionId] } }
        $script:pickerInitial = $null
        Mock pickFromList { $script:pickerInitial = $initialSelected; return $null }

        $null = openProject $db $entry @()

        $script:pickerInitial | Should -Be $ExpectedInitial
    }

    It "default picker selection in a review state: the fresh row when the sessions are spent (<state>)" -TestCases @(
        @{ state = 'ready-for-user-review' }
        @{ state = 'ready-for-refined-step-review' }
    ) {
        param($state)
        $plan  = newPlan "res-default-review-$state" $state
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock Get-SessionRecord { @{ steps = @('Step 0') } }
        $script:pickerInitial = $null
        Mock pickFromList { $script:pickerInitial = $initialSelected; return $null }

        $null = openProject $db $entry @()

        $script:pickerInitial | Should -Be 0
    }

    It "default picker selection: not a session that another moved the step on from (abandoned before the state change)" {
        $plan  = newPlan 'res-default-superseded' 'ready-to-implement'   # stamps state-changed now
        $entry = newEntry $plan @("sid-old", "sid-new")
        $db    = newDb $entry
        Mock getSessionInfos { @((newInfo 'sid-old' (Get-Date).AddHours(-1)), (newInfo 'sid-new' (Get-Date).AddMinutes(1))) }
        Mock Get-SessionRecord { @{ steps = @('Step 1') } }   # both worked on the step
        $script:pickerInitial = $null
        Mock pickFromList { $script:pickerInitial = $initialSelected; return $null }

        $null = openProject $db $entry @()

        $script:pickerInitial | Should -Be 1   # sid-new; sid-old (row 2) was last active before the state change
    }

    It "a fresh launch writes nothing to the plan file, and adds one session id" {
        $plan  = newPlan 'launch-count' 'ready-to-implement'
        $entry = newEntry $plan
        $db    = newDb $entry
        $planBefore = (Get-Content $plan -Raw)

        openProject $db $entry @()

        (Get-Content $plan -Raw) | Should -Be $planBefore
        @($entry.sessionIds)  | Should -HaveCount 1   # one fresh session id, not one per getFreshSessionArgs call
    }

    It "a clean resume leaves the db and the plan file alone" {
        $plan  = newPlan 'resume-save' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock pickFromList { return 1 }   # the session row
        $planBefore = (Get-Content $plan -Raw)

        openProject $db $entry @()

        $script:launched.rest    | Should -Contain "--resume"
        Should -Invoke saveDb -Times 0
        (Get-Content $plan -Raw) | Should -Be $planBefore
    }

    It "resumes for ready-to-refine and ready-for-user-review too when sessions exist" -TestCases @(
        @{ State = 'ready-to-refine' }
        @{ State = 'ready-for-user-review' }
    ) {
        param($State)
        $plan  = newPlan "res-$State" $State
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock pickFromList { return 1 }   # the session row

        openProject $db $entry @()

        $script:launched.rest | Should -Contain "--resume"
    }

    It "multiple sessions: picker shows at most the 3 most recent plus start-fresh; picked one is resumed" {
        $plan  = newPlan 'res-multi' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1", "sid-2", "sid-3", "sid-4")
        $db    = newDb $entry
        Mock getSessionInfos { @(
            newInfo 'sid-1' (Get-Date '2026-06-04')
            newInfo 'sid-2' (Get-Date '2026-06-03')
            newInfo 'sid-3' (Get-Date '2026-06-02')
            newInfo 'sid-4' (Get-Date '2026-06-01')
        ) }
        $script:pickerItems = $null
        Mock pickFromList { $script:pickerItems = $items; return 2 }   # sid-2, the second session row

        openProject $db $entry @()

        @($script:pickerItems) | Should -HaveCount 4
        @($script:pickerItems | Where-Object { $_.kind -eq 'session' }).info.sid | Should -Be @("sid-1", "sid-2", "sid-3")
        $script:launched.rest  | Should -Contain "sid-2"
        @($entry.sessionIds)   | Should -HaveCount 4    # not clobbered
    }

    It "picker title identifies the plan (filename and plan title)" {
        $plan  = newPlan 'titled' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        $script:pickerTitle = $null
        Mock pickFromList { $script:pickerTitle = $title; return $null }

        $null = openProject $db $entry @()

        $script:pickerTitle | Should -Match ([regex]::Escape((Split-Path $plan -Leaf)))
        $script:pickerTitle | Should -Match 'titled'
    }

    It "picker canceled: returns false without launching" {
        $plan  = newPlan 'res-cancel' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1", "sid-2")
        $db    = newDb $entry
        Mock getSessionInfos { @((newInfo 'sid-1' (Get-Date)), (newInfo 'sid-2' (Get-Date))) }
        Mock pickFromList { return $null }

        $result = openProject $db $entry @()

        $result | Should -BeFalse
        Should -Invoke launchCl -Times 0
    }

    It "sessions in db but none resumable (no jsonl): falls back to fresh launch" {
        $plan  = newPlan 'res-gone' 'ready-to-implement'
        $entry = newEntry $plan @("gone-sid")
        $db    = newDb $entry

        openProject $db $entry @()

        $script:launched.rest     | Should -Contain "Please do the next step in $plan"
    }

    It "resume refused (the session log never moved): removes only the failed sid, keeps the rest, returns true" {
        $plan  = newPlan 'res-fail' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1", "sid-2")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date).AddMinutes(-5)) }
        Mock pickFromList { return 1 }   # the session row
        Mock launchCl { return 1 }

        $result = openProject $db $entry @()

        $result              | Should -BeTrue
        @($entry.sessionIds) | Should -Be @("sid-2")
        Should -Invoke saveDb -Times 1
    }

    # The session worth resuming is exactly the one that ran for a while and then died, so a non-zero
    # exit alone must not cost it its place in the plan.
    It "resume that ran and then failed: keeps the sid" {
        $plan  = newPlan 'res-ran-then-failed' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1", "sid-2")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date).AddMinutes(1)) }
        Mock pickFromList { return 1 }   # the session row
        Mock launchCl { return 1 }

        $result = openProject $db $entry @()

        $result              | Should -BeTrue
        @($entry.sessionIds) | Should -Be @("sid-1", "sid-2")
    }

    It "fresh launch failure still returns true (TUI refreshes)" {
        $entry = newEntry (newPlan 'fresh-fail' 'ready-to-implement')
        $db    = newDb $entry
        Mock launchCl { return 1 }

        $result = openProject $db $entry @()

        $result | Should -BeTrue
    }

    It "fresh launch: passes the entry's harness through to launchCl" {
        $entry = newEntry (newPlan 'harness-fresh' 'ready-to-implement') @() 'copilot'
        $db    = newDb $entry

        openProject $db $entry @()

        $script:launched.harness | Should -Be 'copilot'
    }

    It "copilot harness resume: uses the combined --resume=<id> arg" {
        $plan  = newPlan 'res-copilot' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1") 'copilot'
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock pickFromList { return 1 }   # the session row

        openProject $db $entry @()

        $script:launched.harness  | Should -Be 'copilot'
        $script:launched.rest     | Should -Contain "--resume=sid-1"
    }

    It "claude harness resume: uses the space-separated --resume <id> args" {
        $plan  = newPlan 'res-claude' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1") 'claude'
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock pickFromList { return 1 }   # the session row

        openProject $db $entry @()

        $script:launched.rest     | Should -Contain "--resume"
        $script:launched.rest     | Should -Contain "sid-1"
    }

    It "no sessions: routes through the picker with a single fresh row (not a direct launch)" {
        $plan  = newPlan 'fresh-picker' 'ready-to-implement'
        $entry = newEntry $plan
        $db    = newDb $entry
        $script:pickerItems = $null
        Mock pickFromList { $script:pickerItems = $items; return 0 }

        $result = openProject $db $entry @()

        $result                     | Should -BeTrue
        @($script:pickerItems)      | Should -HaveCount 1
        $script:pickerItems[0].kind | Should -Be 'fresh'
    }

    It "every row carries the one widget, set up on the entry, the db and the plan's workflow" {
        $plan  = newPlan 'fresh-carries' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1") 'other'
        $db    = newDb $entry
        Mock Get-AgentHarnessContributions { harnessLayers @('customtool', 'other') @{ customtool = @{ pickerKey = 'C' }; other = @{ pickerKey = 'O' } } }
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        $script:pickerItems = $null
        Mock pickFromList { $script:pickerItems = $items; return $null }

        openProject $db $entry @()

        $widget = $script:pickerItems[1].widget
        $script:pickerItems[0].widget | Should -Be $widget
        $widget.entry | Should -Be $entry
        $widget.db    | Should -Be $db
        @($widget.workflowList) | Should -Be @('tick-tock', 'step-review', 'branch-review')
        $widget.workflowIndex   | Should -Be 0   # absent workflow counts as tick-tock
        @($widget.harnessList)  | Should -Be @('customtool', 'other')
        # Non-zero index: a missing IndexOf (leaving $null, which the guard would mask to 0) must fail this.
        $widget.harnessIndex    | Should -Be 1
    }

    It "the widget starts on the initially selected row" {
        $plan  = newPlan 'widget-initial' 'ready-to-implement'
        $entry = newEntry $plan
        $db    = newDb $entry
        Mock tryInvokeAgentModelList { @{ claude = @{
            small = @{ displayName = 'Haiku'; model = 'Haiku'; relativeCost = 1 }
            large = @{ displayName = 'Opus';  model = 'Opus';  relativeCost = 5 }
        } } }
        $script:pickerItems = $null
        Mock pickFromList { $script:pickerItems = $items; return $null }

        openProject $db $entry @()

        $widget = $script:pickerItems[0].widget
        $widget.harness                  | Should -Be 'claude'
        @($widget.modelList.displayName) | Should -Be @('Haiku', 'Opus', '<default>')
        $widget.modelIndex               | Should -Be 2
    }

    It "hands the picker the widget's lines as its footer, and resets the widget on each move" {
        $plan  = newPlan 'widget-wiring' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        $script:pickerArgs = $null
        Mock pickFromList { $script:pickerArgs = @{ items = $items; footerFn = $footerFn; onSelect = $onSelect }; return $null }

        openProject $db $entry @()

        $items = $script:pickerArgs.items
        & $script:pickerArgs.onSelect $items[0]
        (& $script:pickerArgs.footerFn $items[0])[0] | Should -BeLike '*Enter: start a fresh session*'
        & $script:pickerArgs.onSelect $items[1]
        (& $script:pickerArgs.footerFn $items[1])[0] | Should -BeLike '*Enter: resume*'
    }

    It "picking a non-default model passes --model through to launchCl before the prompt" {
        $plan  = newPlan 'model-pick' 'ready-to-implement'
        $entry = newEntry $plan
        $db    = newDb $entry
        Mock tryInvokeAgentModelList { @{ claude = @{
            large = @{ displayName = 'Opus'; model = 'Opus'; relativeCost = 5 }
        } } }
        Mock pickFromList {
            $items[0].widget.modelIndex = 0   # cycle away from <default> to Opus
            return 0
        }

        openProject $db $entry @()

        $script:launched.rest[0]  | Should -Be '--model'
        $script:launched.rest[1]  | Should -Be 'Opus'
        $script:launched.rest     | Should -Contain "Please do the next step in $plan"
    }

    It "picking the default model omits --model" {
        $plan  = newPlan 'model-default' 'ready-to-implement'
        $entry = newEntry $plan
        $db    = newDb $entry
        Mock tryInvokeAgentModelList { @{ claude = @{
            large = @{ displayName = 'Opus'; model = 'Opus'; relativeCost = 5 }
        } } }
        Mock pickFromList { return 0 }   # the widget starts on <default>

        openProject $db $entry @()

        $script:launched.rest     | Should -Contain "Please do the next step in $plan"
        $script:launched.rest     | Should -Not -Contain '--model'
    }

    It "harness with no model list: no --model arg" {
        $plan  = newPlan 'model-none' 'ready-to-implement'
        $entry = newEntry $plan
        $db    = newDb $entry

        openProject $db $entry @()

        $script:launched.rest | Should -Not -Contain '--model'
        $script:launched.rest | Should -Contain "Please do the next step in $plan"
    }

    It "a session row carries the session's own harness and model, read from its log" {
        $plan  = newPlan 'session-model' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock getSessionModel { if ($info.sid -eq 'sid-1' -and $harness -eq 'claude') { 'Opus' } }
        $script:pickerItems = $null
        Mock pickFromList { $script:pickerItems = $items; return $null }

        openProject $db $entry @()

        $script:pickerItems[1].harness | Should -Be 'claude'
        $script:pickerItems[1].model   | Should -Be 'Opus'
    }

    It "a session row with its settings changed hands off to a new session, with those settings" {
        $plan  = newPlan 'session-changed' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock tryInvokeAgentModelList { @{ claude = @{ large = @{ displayName = 'Opus'; model = 'Opus'; relativeCost = 5 } } } }
        Mock pickFromList { $items[1].widget.modelIndex = 0; return 1 }   # the session row, its model changed to Opus

        openProject $db $entry @()

        $script:launched.rest | Should -Not -Contain '--resume'
        $script:launched.rest | Should -Contain '-ContinuedFrom:"sid-1"'
        $i = [array]::IndexOf([object[]]$script:launched.rest, '--model')
        $script:launched.rest[$i + 1] | Should -Be 'Opus'
    }

    It "a session row's harness change launches the hand-off in that harness" {
        $plan  = newPlan 'session-harness' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1") 'claude'
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock pickFromList { setLaunchWidgetHarness $items[1].widget 'customtool'; return 1 }

        openProject $db $entry @()

        $script:launched.harness | Should -Be 'customtool'
        $script:launched.rest    | Should -Contain '-ContinuedFrom:"sid-1"'
        $entry.harness           | Should -Be 'claude'
    }

    It "the fresh row's label names the phase, and the next-step pointer" {
        $plan = "$script:plansRoot/phase-full.md"
        Set-Content $plan @("---", "current-unit:", "  first: `"Step 1: first`"", "  state: ready-to-implement",
                            "workflow: branch-review", "---", "# phase-full", "", "## Step 1: first")
        $entry = newEntry $plan
        $db    = newDb $entry
        $script:pickerItems = $null
        Mock pickFromList { $script:pickerItems = $items; return $null }

        openProject $db $entry @()

        $script:pickerItems[0].phase    | Should -Be 'implement'
        $script:pickerItems[0].nextStep | Should -Be 'Step 1: first'
    }

    It "a workflow changed in the picker reaches the launch prompt" {
        $plan  = newPlan 'widget-workflow' 'ready-to-refine'   # tick-tock
        $entry = newEntry $plan
        $db    = newDb $entry
        Mock pickFromList { & $onKey $items[0] ([pscustomobject]@{Key = 'W'}); return 0 }   # → step-review

        openProject $db $entry @()

        $script:launched.rest | Should -Contain "Please refine (if needed) and implement the next step in $plan"
    }

    It "a workflow changed in the picker moves the phase the launch dispatches into" {
        # ready-for-refined-step-review is the user's checkpoint under tick-tock (phase 'review'), and a
        # step to implement under the two workflows that carry on past it - so W moves the phase itself,
        # not just the prompt's wording. The key goes through the picker's own handler, as the user's does.
        $plan  = newPlan 'workflow-phase' 'ready-for-refined-step-review'   # tick-tock
        $entry = newEntry $plan
        $db    = newDb $entry
        Mock pickFromList {
            & $onKey $items[0] ([pscustomobject]@{Key = 'W'})   # → step-review
            & $onKey $items[0] ([pscustomobject]@{Key = 'W'})   # → branch-review
            return 0
        }

        openProject $db $entry @()

        $script:launched.rest | Should -Contain "Please do the next step in $plan"
    }

    It "a workflow changed in the picker moves the fresh row's phase, which its label names" {
        $plan  = newPlan 'workflow-phase-label' 'ready-for-refined-step-review'   # tick-tock
        $entry = newEntry $plan
        $db    = newDb $entry
        $script:pickerItems = $null
        Mock pickFromList {
            & $onKey $items[0] ([pscustomobject]@{Key = 'W'})   # → step-review
            $script:pickerItems = $items
            return $null
        }

        openProject $db $entry @()

        $script:pickerItems[0].phase | Should -Be 'implement'
    }

    It "a skeleton with no steps: the plan intent, because there is no next step to refine" {
        $plan = "$script:plansRoot/skeleton.md"
        Set-Content $plan @("# skeleton", "", "notes, no steps yet")
        $entry = newEntry $plan
        $db    = newDb $entry

        openProject $db $entry @()

        $script:launched.rest | Should -Contain "Please work out what the steps should be in $plan"
    }

    It "hands the picker a label function and a key handler wired to the fresh row" {
        $plan  = newPlan 'picker-wiring' 'ready-to-implement'
        $entry = newEntry $plan
        $db    = newDb $entry
        $script:pickerItems   = $null
        $script:pickerLabelFn = $null
        $script:pickerOnKey   = $null
        Mock pickFromList {
            $script:pickerItems   = $items
            $script:pickerLabelFn = $labelFn
            $script:pickerOnKey   = $onKey
            return 0
        }

        openProject $db $entry @()

        $freshRow = $script:pickerItems[0]
        (& $script:pickerLabelFn $freshRow) | Should -Match 'implement'
        (& $script:pickerOnKey $freshRow ([pscustomobject]@{Key = 'X'})) | Should -BeFalse
    }

    It "P key: fresh launch always offers the plan prompt, regardless of state" {
        $plan  = newPlan 'p-key' 'ready-to-implement'
        $entry = newEntry $plan
        $db    = newDb $entry

        openProject $db $entry @() 'P'

        $script:launched.rest | Should -Contain "Please work out what the steps should be in $plan"
    }

    It "P key: still offers to resume when sessions exist, like Enter" {
        $plan  = newPlan 'p-key-resume' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock pickFromList { return 1 }   # the session row

        openProject $db $entry @() 'P'

        $script:launched.rest | Should -Contain "--resume"
    }

    It "D key: fresh launch always offers the discuss prompt, regardless of state" {
        $plan  = newPlan 'd-key' 'ready-to-implement'
        $entry = newEntry $plan
        $db    = newDb $entry

        openProject $db $entry @() 'D'

        $script:launched.rest | Should -Contain "Let's discuss the plan, $plan. Please read it and then wait for my questions"
    }

    It "D key: never resumes, even when sessions exist - it's a way to talk, not to continue the work" {
        $plan  = newPlan 'd-key-no-resume' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        $script:pickerItems = $null
        Mock pickFromList { $script:pickerItems = $items; return 0 }

        openProject $db $entry @() 'D'

        @($script:pickerItems)      | Should -HaveCount 1
        $script:pickerItems[0].kind | Should -Be 'fresh'
        $script:launched.rest       | Should -Not -Contain "--resume"
    }

    It "branch-review + headless-capable harness: Enter's fresh dispatch hands off to the run instead of a single launch" {
        $plan = "$script:plansRoot/br-loop.md"
        Set-Content $plan @('---', 'current-unit:', '  first: "Step 1: first"', '  state: ready-to-implement',
                             'workflow: branch-review', 'automatable: *', '---', '# br-loop', '', '## Step 1: first')
        $entry = newEntry $plan
        $db    = newDb $entry
        Mock getHarnessDescriptor { @{ name = 'claude'; headlessFlag = '--x' } }
        $script:ranLoop = $false
        Mock runBranchReviewRun { $script:ranLoop = $true }

        $result = openProject $db $entry @()

        $result           | Should -BeTrue
        $script:ranLoop   | Should -BeTrue
        Should -Invoke launchCl -Times 0
    }

    It "branch-review but the harness declares no headless flag: single launch as usual" {
        $plan = "$script:plansRoot/br-noloop.md"
        Set-Content $plan @('---', 'current-unit:', '  first: "Step 1: first"', '  state: ready-to-implement',
                             'workflow: branch-review', 'automatable: *', '---', '# br-noloop', '', '## Step 1: first')
        $entry = newEntry $plan
        $db    = newDb $entry
        Mock getHarnessDescriptor { @{ name = 'claude' } }

        openProject $db $entry @()

        $script:launched.rest | Should -Contain "Please do the next step in $plan"
    }

    It "branch-review + headless-capable harness but the step is not automatable: single launch, not a run" {
        # An absent `automatable` field means nothing is automatable — Enter hand-holds one design
        # step interactively instead of refusing or spinning up an unattended run.
        $plan = "$script:plansRoot/br-noauto.md"
        Set-Content $plan @('---', 'current-unit:', '  first: "Step 1: first"', '  state: ready-to-implement',
                             'workflow: branch-review', '---', '# br-noauto', '', '## Step 1: first')
        $entry = newEntry $plan
        $db    = newDb $entry
        Mock getHarnessDescriptor { @{ name = 'claude'; headlessFlag = '--x' } }
        $script:ranLoop = $false
        Mock runBranchReviewRun { $script:ranLoop = $true }

        $result = openProject $db $entry @()

        $result           | Should -BeTrue
        $script:ranLoop   | Should -BeFalse
        Should -Invoke launchCl -Times 1
    }

    It "clears the run report once a row is picked, whatever it launches" {
        $plan  = newPlan 'clear-report' 'ready-to-implement'
        $entry = newEntry $plan
        $db    = newDb $entry
        $script:reportCleared = $false
        Mock clearRunReport { $script:reportCleared = $true }

        openProject $db $entry @()

        $script:reportCleared | Should -BeTrue
    }
    It "N on a session row: a new session it hands off to, with the session's own model" {
        $plan  = newPlan 'continue' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        $info  = newInfo 'sid-1' (Get-Date)
        $info | Add-Member path 'C:/logs/sid-1.jsonl'
        Mock getSessionInfos { @($info) }
        Mock getSessionModel { 'Opus' }
        Mock Get-SessionRecord { @{ steps = @('Step 1') } }   # unspent: the picker starts on it, the widget on its settings
        Mock tryInvokeAgentModelList { @{ claude = @{ large = @{ displayName = 'Opus'; model = 'Opus'; relativeCost = 5 } } } }
        Mock pickFromList { $items[1].handOff = $true; return 1 }

        $result = openProject $db $entry @()

        $result               | Should -BeTrue
        $script:launched.planFile | Should -Be $plan
        $script:launched.rest | Should -Not -Contain '--resume'
        $script:launched.rest | Should -Contain '-ContinuedFrom:"sid-1"'
        $script:launched.rest | Should -Contain (getContinuePrompt 'sid-1' $plan 'C:/logs/sid-1.jsonl')
        $i = [array]::IndexOf([object[]]$script:launched.rest, '--model')
        $script:launched.rest[$i + 1] | Should -Be 'Opus'
        $j = [array]::IndexOf([object[]]$script:launched.rest, '--session-id')
        $newSid = $script:launched.rest[$j + 1]
        $newSid               | Should -Not -Be 'sid-1'
        @($entry.sessionIds)  | Should -Be @('sid-1', $newSid)
        $entry.cwd            | Should -Be (normalizePath $PWD.Path)
    }

    It "N on a branch-review plan: a single launch, never the unattended run" {
        $plan = "$script:plansRoot/continue-br.md"
        Set-Content $plan @('---', 'current-unit:', '  first: "Step 1: first"', '  state: ready-to-implement',
                             'workflow: branch-review', 'automatable: *', '---', '# continue-br', '', '## Step 1: first')
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock getHarnessDescriptor { @{ name = 'claude'; headlessFlag = '--x' } }
        Mock runBranchReviewRun { }
        Mock pickFromList { $items[1].handOff = $true; return 1 }

        openProject $db $entry @()

        Should -Invoke runBranchReviewRun -Times 0
        $script:launched.rest | Should -Contain '-ContinuedFrom:"sid-1"'
    }

    It "through the real picker: a model changed on a session row, after moving away and back, reaches the hand-off" {
        $plan  = newPlan 'continue-keys' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }   # no log path: the session's own model is unknown
        Mock Get-SessionRecord { @{ steps = @('Step 1') } }      # unspent, so the picker starts on it
        Mock tryInvokeAgentModelList { @{ claude = @{ large = @{ displayName = 'Opus'; model = 'Opus'; relativeCost = 5 } } } }
        Mock getConsoleWidth { 200 }
        $realPicker = ${function:pickFromList}   # the real picker, under BeforeEach's mock
        Mock pickFromList { & $realPicker @PesterBoundParameters }
        $keys = [System.Collections.Generic.Queue[object]]::new()
        # Starts on the session row (second). Down wraps to the fresh row (first); change its model, then Up (which resets
        # the widget to the session's own), change it there, and Enter.
        foreach ($k in 'DownArrow', 'RightArrow', 'UpArrow', 'RightArrow', 'Enter') { $keys.Enqueue([pscustomobject]@{Key = $k}) }
        Mock readListKey { $keys.Dequeue() }

        openProject $db $entry @()

        $script:launched.rest | Should -Contain '-ContinuedFrom:"sid-1"'
        $i = [array]::IndexOf([object[]]$script:launched.rest, '--model')
        $i                            | Should -BeGreaterOrEqual 0
        $script:launched.rest[$i + 1] | Should -Be 'Opus'
    }

    It "Enter on a session row with its own settings resumes it, with no --model" {
        $plan  = newPlan 'resume-own' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock getSessionModel { 'Opus' }
        Mock tryInvokeAgentModelList { @{ claude = @{ large = @{ displayName = 'Opus'; model = 'Opus'; relativeCost = 5 } } } }
        Mock pickFromList { return 1 }   # the session row

        openProject $db $entry @()

        $script:launched.rest | Should -Contain '--resume'
        $script:launched.rest | Should -Not -Contain '--model'
        $script:launched.rest | Should -Not -Contain '-ContinuedFrom:"sid-1"'
    }
    It "a fresh launch remembers its model on the entry, the default model as null (<modelIndex>)" -TestCases @(
        @{ modelIndex = 0; expected = 'Opus' }
        @{ modelIndex = 1; expected = $null }
    ) {
        param($modelIndex, $expected)
        $plan  = newPlan "remember-$modelIndex" 'ready-to-implement'
        $entry = newEntry $plan
        $entry | Add-Member models @{implement = 'stale'} -Force
        $db    = newDb $entry
        Mock tryInvokeAgentModelList { @{ claude = @{ large = @{ displayName = 'Opus'; model = 'Opus'; relativeCost = 5 } } } }
        Mock pickFromList { $items[0].widget.modelIndex = $modelIndex; return 0 }

        openProject $db $entry @()

        $entry.models.implement | Should -Be $expected
        Should -Invoke saveDb -Times 1
    }

    It "a resume leaves the remembered model alone" {
        $plan  = newPlan 'remember-resume' 'ready-to-implement'
        $entry = newEntry $plan @("sid-1")
        $entry | Add-Member models @{implement = 'Opus'} -Force
        $db    = newDb $entry
        Mock getSessionInfos { @(newInfo 'sid-1' (Get-Date)) }
        Mock getSessionModel { 'local' }
        Mock pickFromList { return 1 }   # the session row

        openProject $db $entry @()

        $script:launched.rest | Should -Contain '--resume'
        $entry.models.implement | Should -Be 'Opus'
    }
}

Describe "getEnterTarget" {
    BeforeAll {
        function shown([string] $sid, [bool] $spent) { @{ info = [pscustomobject]@{ sid = $sid }; spent = $spent } }
    }

    It "fresh when no session is shown" {
        (getEnterTarget @()).kind | Should -Be 'fresh'
    }

    It "fresh when every shown session is spent" {
        (getEnterTarget @((shown 'a' $true), (shown 'b' $true))).kind | Should -Be 'fresh'
    }

    It "resumes the one unspent session, wherever it is in the list" {
        $target = getEnterTarget @((shown 'a' $true), (shown 'b' $false), (shown 'c' $true))

        $target.kind     | Should -Be 'resume'
        $target.info.sid | Should -Be 'b'
    }

    It "picks when several are unspent: which to resume is the user's call" {
        (getEnterTarget @((shown 'a' $false), (shown 'b' $false))).kind | Should -Be 'pick'
    }
}

Describe "main screen" {
    BeforeAll {
        $script:mainRoot = ((New-Item -ItemType Directory "TestDrive:\plans-main").FullName -replace '\\', '/').TrimEnd('/')

        function newMainPlan([string] $name, [string] $state = 'ready-to-implement') {
            $path = "$script:mainRoot/$name.md"
            Set-Content $path @("# $name", "", "## Step 1: first")
            $null = Set-PlanState -PlanFile $path -State $state
            return $path
        }

        # An entry with its main-screen info attached, as buildLauncherContext leaves it. $unspent are the sessions
        # whose record names the plan's step; $spent have none.
        function newMainEntry([string] $plan, [string[]] $unspent = @(), [string[]] $spent = @()) {
            $script:unspentIds = $unspent
            $entry = [pscustomobject]@{ planFile = $plan; cwd = 'C:/de'; sessionIds = @($unspent + $spent); harness = 'claude' }
            $db = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
            attachEntryInfo $db
            return $entry
        }
    }

    BeforeEach {
        Mock saveDb { }
        Mock Write-Host { }
        Mock clearConsole { }
        Mock Read-Host { "" }
        Mock getSessionInfos { param($sessionIds) @($sessionIds | Where-Object { $_ } | ForEach-Object {
            [pscustomobject]@{ sid = $_; lastActive = (Get-Date).AddMinutes(1); summary = 's'; path = "C:/logs/$_.jsonl" }
        }) }
        Mock Get-SessionRecord { if ($SessionId -in $script:unspentIds) { @{ steps = @('Step 1') } } }
        Mock getSessionModel { 'local' }
        Mock tryInvokeAgentModelList { @{ claude = @{
            local = @{ displayName = 'Local'; model = 'local'; relativeCost = 0 }
            large = @{ displayName = 'Opus';  model = 'Opus';  relativeCost = 5 }
        } } }
        Mock openProject { $script:openedPicker = $true; return $true }
        $script:openedPicker = $false
        $script:launched = $null
        Mock launchCl {
            $script:launched = @{harness = $harness; cwd = $cwd; planFile = $planFile; rest = @($args)}
            return 0
        }
    }

    Context "launchFromMain" {
        It "fresh: launches into the state's phase with the row's model, without the picker" {
            $plan  = newMainPlan 'main-fresh'
            $entry = newMainEntry $plan
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
            cycleEntryModel $entry 1 | Should -BeTrue   # <default> → Local (the list wraps)

            launchFromMain $db $entry @() | Should -BeTrue

            $script:openedPicker  | Should -BeFalse
            $script:launched.rest | Should -Contain "Please do the next step in $plan"
            $i = [array]::IndexOf([object[]]$script:launched.rest, '--model')
            $script:launched.rest[$i + 1] | Should -Be 'local'
            $entry.models.implement       | Should -Be 'local'
        }

        It "resume: resumes the one unspent session, with no --model" {
            $plan  = newMainPlan 'main-resume'
            $entry = newMainEntry $plan @('sid-1') @('sid-0')
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)

            launchFromMain $db $entry @() | Should -BeTrue

            $script:launched.rest | Should -Contain '--resume'
            $script:launched.rest | Should -Contain 'sid-1'
            $script:launched.rest | Should -Not -Contain '--model'
        }

        It "a model changed on a resume row hands the session off to a new one, and says so" {
            $plan  = newMainPlan 'main-continue'
            $entry = newMainEntry $plan @('sid-1')
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
            cycleEntryModel $entry 1 | Should -BeTrue   # local → Opus

            (buildRowFields $entry $true $false $false 10 200).status.TrimEnd() | Should -Be '[hand off]'
            launchFromMain $db $entry @() | Should -BeTrue

            $script:launched.rest | Should -Not -Contain '--resume'
            $script:launched.rest | Should -Contain '-ContinuedFrom:"sid-1"'
            $i = [array]::IndexOf([object[]]$script:launched.rest, '--model')
            $script:launched.rest[$i + 1] | Should -Be 'Opus'
        }

        It "-HandOff hands the resume row's session off to a new one, with its own model" {
            $plan  = newMainPlan 'main-n'
            $entry = newMainEntry $plan @('sid-1')
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)

            launchFromMain $db $entry @() -HandOff | Should -BeTrue

            $script:launched.rest | Should -Contain '-ContinuedFrom:"sid-1"'
            $script:launched.rest | Should -Contain (getContinuePrompt 'sid-1' $plan 'C:/logs/sid-1.jsonl')
            $i = [array]::IndexOf([object[]]$script:launched.rest, '--model')
            $script:launched.rest[$i + 1] | Should -Be 'local'
        }

        It "several unspent sessions: opens the picker instead" {
            $entry = newMainEntry (newMainPlan 'main-pick') @('sid-1', 'sid-2')
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)

            launchFromMain $db $entry @() | Should -BeTrue

            $script:openedPicker | Should -BeTrue
            Should -Invoke launchCl -Times 0
        }

        It "a live entry goes to openProject, which refuses it" {
            $entry = newMainEntry (newMainPlan 'main-live') @('sid-1')
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)

            $null = launchFromMain $db $entry @('sid-1')

            $script:openedPicker | Should -BeTrue
            Should -Invoke launchCl -Times 0
        }

        It "the phase comes from the plan as it is now, not as the row last read it" {
            $plan  = newMainPlan 'main-phase' 'ready-to-implement'
            $entry = newMainEntry $plan
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
            $null  = Set-PlanState -PlanFile $plan -State 'ready-to-refine'

            $null = launchFromMain $db $entry @()

            $script:launched.rest | Should -Contain "Please refine the next step in $plan"
        }

        It "the workflow comes from the plan as it is now, too" {
            $plan  = newMainPlan 'main-workflow' 'ready-to-refine'   # tick-tock
            $entry = newMainEntry $plan
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
            $null  = Set-PlanState -PlanFile $plan -Workflow 'step-review'

            $null = launchFromMain $db $entry @()

            $script:launched.rest | Should -Contain "Please refine (if needed) and implement the next step in $plan"
        }
    }

    Context "cycleEntryModel" {
        It "does nothing on a pick row: the picker decides there" {
            $entry = newMainEntry (newMainPlan 'cycle-pick') @('sid-1', 'sid-2')

            cycleEntryModel $entry 1 | Should -BeFalse
        }

        It "does nothing on a live row, and shows no model there: Enter and C refuse a live plan" {
            $entry = newMainEntry (newMainPlan 'cycle-live') @('sid-1')
            $before = $entry.enterRow.widget.modelIndex

            cycleEntryModel $entry 1 $true | Should -BeFalse

            $entry.enterRow.widget.modelIndex | Should -Be $before
            (buildRowFields $entry $true $true $false 10 200).modelField | Should -BeNullOrEmpty
        }

        It "a fresh row starts on the plan's remembered model" {
            $plan  = newMainPlan 'cycle-remembered'
            $script:unspentIds = @()
            $entry = [pscustomobject]@{ planFile = $plan; cwd = 'C:/de'; sessionIds = @(); harness = 'claude'; models = @{implement = 'Opus'} }
            updateEntryInfo $entry

            getLaunchWidgetModel $entry.enterRow.widget | Should -Be 'Opus'
        }
    }

    Context "getHandOffRefusal" {
        It "<case>" -TestCases @(
            @{ case = 'nothing to refuse on a resume row'; kind = 'resume'; pattern = $null }
            @{ case = 'no session on a fresh row';         kind = 'fresh';  pattern = '*no session to hand off*' }
            @{ case = 'several sessions on a pick row';    kind = 'pick';   pattern = '*Tab*' }
        ) {
            param($kind, $pattern)
            $msg = getHandOffRefusal ([pscustomobject]@{ enterKind = $kind })
            if ($pattern) { $msg | Should -BeLike $pattern } else { $msg | Should -BeNullOrEmpty }
        }
    }
    Context "renderList" {
        BeforeEach {
            Mock getConsoleWidth { 200 }
            $script:written = [System.Collections.Generic.List[string]]::new()
            Mock Write-Host { $script:written.Add([string] $Object) }
        }

        It "shows each row's marker, name and Enter's model, and the keys that act on them" {
            $entry = newMainEntry (newMainPlan 'render-me') @('sid-1')
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)

            renderList $db 0 @() @() @() @() 'oops'

            $out = $script:written -join '|'
            $out | Should -BeLike '*`[resume`]*render-me.md*claude: Local*'
            $out | Should -BeLike '*✗ oops*'
            $legend = @($script:written | Where-Object { $_ -match '^  \[' })
            $legend | Should -Be @(
                '  [↑↓] navigate              [M] move               [Enter] launch'
                '  [Tab] sessions & options   [N] hand off           [P] plan         [D] discuss   [C] close   [V] view file'
                '  [‹ ›] model                [W] workflow           [S] state        [H] harness'
                '  [O] open another plan      [R] register session'
                '  [Q] quit'
            )
            Should -Invoke clearConsole -Times 1
        }
    }
    Context "moveEntry" {
        BeforeAll {
            function abcDb {
                $db = [System.Collections.Generic.List[object]]::new()
                foreach ($n in 'a', 'b', 'c') { $db.Add([pscustomobject]@{ planFile = $n }) }
                return ,$db
            }
        }

        It "moves the entry <direction> and returns its new index" -TestCases @(
            @{ direction = -1; index = 1; expectedIndex = 0; expectedOrder = @('b', 'a', 'c') }
            @{ direction = 1;  index = 1; expectedIndex = 2; expectedOrder = @('a', 'c', 'b') }
        ) {
            param($direction, $index, $expectedIndex, $expectedOrder)
            $db = abcDb

            moveEntry $db $index $direction | Should -Be $expectedIndex

            @($db.planFile) | Should -Be $expectedOrder
        }

        It "stays put at either end, rather than wrapping" -TestCases @(
            @{ index = 0; direction = -1 }
            @{ index = 2; direction = 1 }
        ) {
            param($index, $direction)
            $db = abcDb

            moveEntry $db $index $direction | Should -Be $index

            @($db.planFile) | Should -Be @('a', 'b', 'c')
        }
    }

    Context "renderList while moving" {
        BeforeEach {
            Mock getConsoleWidth { 200 }
            $script:written = [System.Collections.Generic.List[string]]::new()
            Mock Write-Host { $script:written.Add([string] $Object) }
        }

        It "marks the moving row and shows only the move keys" {
            $entry = newMainEntry (newMainPlan 'render-move')
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)

            renderList $db 0 @() @() @() @() $null $null $true

            $script:written | Should -Contain '↕ '
            $out = $script:written -join '|'
            $out | Should -BeLike '*`[↑↓`] move*'
            $out | Should -Not -BeLike '*`[Tab`]*'
        }

        It "offers M among the normal keys" {
            $entry = newMainEntry (newMainPlan 'render-nomove')
            $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)

            renderList $db 0 @() @() @() @() $null

            ($script:written -join '|') | Should -BeLike '*`[M`] move*'
            ($script:written -join '|') | Should -Not -BeLike '*Moving the selected plan*'
        }
    }
    Context "formatKeyLegend" {
        It "pads each column to its widest cell, so columns line up across rows of different lengths" {
            $lines = formatKeyLegend @(
                ,@('[A] a', '[B] bbbb', '[C] c')
                ,@('[D] dddddd', '[E] e')
                ,@('[F] f')
            )

            $lines | Should -Be @(
                '  [A] a        [B] bbbb   [C] c'
                '  [D] dddddd   [E] e'
                '  [F] f'
            )
        }
    }
}

Describe "parseAutomatableSteps" {
    It "returns null for an absent value" {
        parseAutomatableSteps $null | Should -BeNullOrEmpty
    }

    It "returns true for a star" {
        parseAutomatableSteps '*' | Should -BeTrue
    }

    It "expands a range" {
        @((parseAutomatableSteps '16-19') | Sort-Object) | Should -Be @(16,17,18,19)
    }

    It "parses a list of numbers" {
        @((parseAutomatableSteps '16, 19') | Sort-Object) | Should -Be @(16,19)
    }

    It "expands a mixed range-and-number list" {
        @((parseAutomatableSteps '16-19, 21') | Sort-Object) | Should -Be @(16,17,18,19,21)
    }

    It "expands a single-element range to one number" {
        @(parseAutomatableSteps '16-16') | Should -Be @(16)
    }
}

Describe "stepIsAutomatable" {
    It "false when the field is absent" {
        stepIsAutomatable $null 'Step 1: a' | Should -BeFalse
    }

    It "true for a star, whatever the step" {
        stepIsAutomatable '*' 'Step 99: z' | Should -BeTrue
    }

    It "true when the step number is in the set" {
        stepIsAutomatable '16-19' 'Step 17: b' | Should -BeTrue
    }

    It "false when the step number is outside the set" {
        stepIsAutomatable '16-19' 'Step 20: b' | Should -BeFalse
    }

    It "false for a heading with no Step N prefix, under a specific set" {
        stepIsAutomatable '16-19' 'No number here' | Should -BeFalse
    }
}

Describe "isBranchReviewLoopable" {
    BeforeEach {
        Mock getHarnessDescriptor { @{ name = 'myharness'; headlessFlag = '--headless' } }
    }

    It "true for a fresh branch-review dispatch into refine, on a headless-capable harness" {
        isBranchReviewLoopable 'branch-review' 'refine' 'myharness' '*' 'Step 1: a' | Should -BeTrue
    }

    It "true for implement too" {
        isBranchReviewLoopable 'branch-review' 'implement' 'myharness' '16-19' 'Step 17: b' | Should -BeTrue
    }

    It "false outside branch-review" {
        isBranchReviewLoopable 'step-review' 'implement' 'myharness' '*' 'Step 1: a' | Should -BeFalse
    }

    It "false for the plan/review phases — P and D fix those regardless of workflow" {
        isBranchReviewLoopable 'branch-review' 'plan'   'myharness' '*' 'Step 1: a' | Should -BeFalse
        isBranchReviewLoopable 'branch-review' 'review' 'myharness' '*' 'Step 1: a' | Should -BeFalse
    }

    It "false for a harness with no headless flag" {
        Mock getHarnessDescriptor { @{ name = 'claude' } }
        isBranchReviewLoopable 'branch-review' 'implement' 'claude' '*' 'Step 1: a' | Should -BeFalse
    }

    It "false when the current step is not automatable" {
        isBranchReviewLoopable 'branch-review' 'implement' 'myharness' '16-19' 'Step 20: c' | Should -BeFalse
    }

    It "false when the field is absent — nothing is automatable" {
        isBranchReviewLoopable 'branch-review' 'implement' 'myharness' $null 'Step 1: a' | Should -BeFalse
    }
}

Describe "planFrontmatterProgressed" {
    BeforeAll {
        function newState([hashtable] $overrides = @{}) {
            $base = @{ State = 'ready-to-implement'; First = 'Step 1: a'; Last = 'Step 1: a'
                       Workflow = 'branch-review'; CommitBranch = 'feature'; Refined = @(); CommitRepos = @() }
            foreach ($k in $overrides.Keys) { $base[$k] = $overrides[$k] }
            return [pscustomobject] $base
        }
    }

    It "false when nothing changed" {
        $a = newState
        $b = newState
        planFrontmatterProgressed $a $b | Should -BeFalse
    }

    It "true when the pointer moved" {
        $a = newState
        $b = newState @{ First = 'Step 2: b'; Last = 'Step 2: b' }
        planFrontmatterProgressed $a $b | Should -BeTrue
    }

    It "true when the state changed with the pointer held" {
        $a = newState @{ State = 'ready-to-refine' }
        $b = newState @{ State = 'ready-to-implement' }
        planFrontmatterProgressed $a $b | Should -BeTrue
    }

    It "true when the refined list changed" {
        $a = newState @{ Refined = @() }
        $b = newState @{ Refined = @('Step 2: b') }
        planFrontmatterProgressed $a $b | Should -BeTrue
    }

    It "true when a step closed even though the pointer moved — the wrap's own signal" {
        $a = newState @{ StepHeadings = @('Step 1: a','Step 2: b') }
        $b = newState @{ First = 'Step 2: b'; Last = 'Step 2: b'; StepHeadings = @('Step 2: b') }
        planFrontmatterProgressed $a $b | Should -BeTrue
    }
}

Describe "getStepsClosedByRun" {
    It "lists the steps that left the plan between two reads" {
        @(getStepsClosedByRun @('Step 1: a','Step 2: b','Step 3: c') @('Step 3: c')) |
            Should -Be @('Step 1: a','Step 2: b')
    }

    It "empty when nothing closed" {
        @(getStepsClosedByRun @('Step 1: a','Step 2: b') @('Step 1: a','Step 2: b')) | Should -Be @()
    }

    It "lists every step when the run closed the whole plan" {
        @(getStepsClosedByRun @('Step 1: a','Step 2: b') @()) |
            Should -Be @('Step 1: a','Step 2: b')
    }

    It "empty when the run closed nothing because the plan was already gone" {
        @(getStepsClosedByRun @() @()) | Should -Be @()
    }

    It "matches step ids, not exact headings" {
        @(getStepsClosedByRun @('Step 1: a','Step 2: b') @('Step 2: b')) |
            Should -Be @('Step 1: a')
    }

    It "ignores a step that was re-added (not a close)" {
        @(getStepsClosedByRun @('Step 1: a','Step 2: b') @('Step 2: b','Step 1: a')) | Should -Be @()
    }
}

Describe "getPreflightStopReason" {
    It "stops when the plan file is gone" {
        getPreflightStopReason $false $true 'implement' 0 0.0 | Should -Match 'plan finished'
    }

    It "distinguishes a finished plan from the review checkpoint: a plan with no steps left is done" {
        getPreflightStopReason $true $false 'implement' 0 0.0 | Should -Match 'plan finished'
    }

    It "stops at the review checkpoint when steps still remain — that is the user's checkpoint, not the end" {
        getPreflightStopReason $true $true 'review' 0 0.0 | Should -Match 'review'
    }

    It "stops at the 50-launch budget" {
        getPreflightStopReason $true $true 'implement' 50 0.0 | Should -Match '50-launch'
    }

    It "stops at the 12-hour budget" {
        getPreflightStopReason $true $true 'implement' 0 12.0 | Should -Match '12-hour'
    }

    It "null when none of the above" {
        getPreflightStopReason $true $true 'implement' 49 11.9 | Should -BeNullOrEmpty
    }
}

Describe "getPostflightStopReason" {
    It "stops on a non-zero exit code" {
        getPostflightStopReason 1 $true | Should -Match 'exited with code 1'
    }

    It "stops when the step made no progress" {
        getPostflightStopReason 0 $false | Should -Match 'no progress'
    }

    It "null when the step succeeded and progress was made" {
        getPostflightStopReason 0 $true | Should -BeNullOrEmpty
    }

    It "a non-zero exit outranks a stalled read — the crash is the more useful reason" {
        getPostflightStopReason 1 $false | Should -Match 'exited with code 1'
    }

    It "names the timed-out session and outranks both a crash and a stall" {
        $code = getLaunchTimeoutCode
        $reason = getPostflightStopReason $code $false 'sid-timed' $code
        $reason | Should -Match 'timed out'
        $reason | Should -Match 'sid-timed'
    }

    It "treats a real exit code as a crash, not a timeout, when the sentinel is not the code" {
        # the sentinel is only a timeout when it is the timeout code — a normal crash is not
        $reason = getPostflightStopReason 1 $true 'sid-x' (getLaunchTimeoutCode)
        $reason | Should -Match 'exited with code 1'
    }
}
Describe "launch timeout config" {
    It "caps an unattended launch at the per-launch budget and leaves an interactive one uncapped" {
        getLaunchTimeoutSeconds -Unattended | Should -Be (3 * 60 * 60)
        getLaunchTimeoutSeconds        | Should -Be 0
    }

    It "the timeout code is distinct from any exit code a child can carry" {
        # a child's exit code is 0..65535, or 1 from a launch that never started; the sentinel must
        # sit outside that range so the loop can tell a kill-for-timeout apart from a real crash
        $code = getLaunchTimeoutCode
        $code | Should -BeLessThan 0
        $code | Should -BeGreaterOrEqual -2147483648
    }
}

Describe "waitLaunchProcess" {
    It "returns the child's real exit code when it exits before the cap" {
        $proc = Start-Process pwsh -ArgumentList '-NoLogo','-NoProfile','-c','exit 7' -PassThru -NoNewWindow
        $code = waitLaunchProcess $proc 30
        $code | Should -Be 7
        $proc.HasExited | Should -BeTrue
    }

    It "waits for a normal exit when the cap is unset (an interactive launch)" {
        $proc = Start-Process pwsh -ArgumentList '-NoLogo','-NoProfile','-c','exit 3' -PassThru -NoNewWindow
        $code = waitLaunchProcess $proc 0
        $code | Should -Be 3
    }

    It "returns the timeout sentinel and kills the launched tree when the child outlives the cap" {
        # A grandchild writes a marker only after its own short sleep — if the tree-kill fails to
        # reach it, the marker appears once that sleep elapses, so its absence proves the kill was
        # a tree-kill, not just a kill of the direct child.
        $id     = [guid]::NewGuid().ToString('N')
        $tdir   = ((Get-Item "TestDrive:\").FullName -replace '\\', '/').TrimEnd('/')
        $marker = "$tdir/gd-$id.txt"
        $grand  = "$tdir/gd-$id.ps1"; Set-Content $grand "Start-Sleep 4; Set-Content '$marker' 'done'"
        $child  = "$tdir/ch-$id.ps1"; Set-Content $child "Start-Process pwsh -ArgumentList '-NoLogo','-NoProfile','-File','$grand' -NoNewWindow | Out-Null; Start-Sleep 30"
        $proc = Start-Process pwsh -ArgumentList '-NoLogo','-NoProfile','-File',$child -PassThru -NoNewWindow
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $code = waitLaunchProcess $proc 2
        $sw.Stop()

        $code | Should -Be (getLaunchTimeoutCode)
        $proc.HasExited | Should -BeTrue
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 25   # bounded by the cap, not the 30s child
        Start-Sleep 4   # past the grandchild's 4s sleep; a surviving grandchild would have written
        (Test-Path $marker) | Should -BeFalse
    }
}
Describe "run report round-trip" {
    BeforeEach {
        $script:reportPath = "TestDrive:\report-$([guid]::NewGuid().ToString('N')).json"
    }

    It "reads back what was written" {
        $report = newRunReport 'C:/plans/foo.md' @('Step 1: a','Step 2: b') 'hit the 50-launch budget' 'sid-9'
        writeRunReport $report $script:reportPath

        $read = readRunReport $script:reportPath

        $read.planFile      | Should -Be 'C:/plans/foo.md'
        @($read.stepsClosed) | Should -Be @('Step 1: a','Step 2: b')
        $read.stopReason     | Should -Be 'hit the 50-launch budget'
        $read.lastSessionId  | Should -Be 'sid-9'
    }

    It "null when no report file exists" {
        readRunReport $script:reportPath | Should -BeNullOrEmpty
    }

    It "clearRunReport removes it" {
        writeRunReport (newRunReport 'C:/plans/foo.md' 1 'stopped' 'sid-1') $script:reportPath
        clearRunReport $script:reportPath
        readRunReport $script:reportPath | Should -BeNullOrEmpty
    }

    It "clearRunReport is a no-op when nothing is there" {
        { clearRunReport $script:reportPath } | Should -Not -Throw
    }
}

Describe "getRunReportLines" {
    It "empty for no report" {
        @(getRunReportLines $null) | Should -HaveCount 0
    }

    It "names the plan, the closed steps, the stop reason and the last session" {
        $report = newRunReport 'C:/plans/foo.md' @('Step 1: a','Step 2: b') 'hit the 50-launch budget' 'sid-9'
        $lines  = (getRunReportLines $report) -join "`n"

        $lines | Should -Match 'foo\.md'
        $lines | Should -Match 'closed Step 1, Step 2'
        $lines | Should -Match 'hit the 50-launch budget'
        $lines | Should -Match 'sid-9'
    }

    It "says 'no steps closed' when the run closed none" {
        $report = newRunReport 'C:/plans/foo.md' @() 'hit the 50-launch budget' 'sid-9'
        (getRunReportLines $report) -join "`n" | Should -Match 'no steps closed'
    }

    It "names a single closed step by number only" {
        $report = newRunReport 'C:/plans/foo.md' @('Step 4: do the thing') 'stopped' 'sid-1'
        (getRunReportLines $report) -join "`n" | Should -Match 'closed Step 4'
    }

    It "renders a report that predates the steps-closed field as 'no steps closed'" {
        # a report written by an older pl has no stepsClosed property at all
        $report = [pscustomobject]@{ planFile = 'C:/plans/foo.md'; stopReason = 'stopped'; lastSessionId = 'sid-1' }
        (getRunReportLines $report) -join "`n" | Should -Match 'no steps closed'
    }

    It "shows the session's final text when the report carries it" {
        $report = newRunReport -planFile 'C:/plans/foo.md' -stepsClosed @() -stopReason 'stopped' -lastSessionId 'sid-1' -sessionFinalText 'the step hit a rate limit'
        (getRunReportLines $report) -join "`n" | Should -Match 'the step hit a rate limit'
    }

    It "renders a finished plan's stop reason as completion, not a stall" {
        # a run that closed its last step stops on 'the plan finished' — the report must read as
        # done, with the last step named, rather than as 'no steps closed' or a no-progress stall.
        $report = newRunReport 'C:/plans/foo.md' @('Step 3: final') 'the plan finished' 'sid-7'
        $lines  = (getRunReportLines $report) -join "`n"

        $lines | Should -Match 'closed Step 3'
        $lines | Should -Match 'the plan finished'
        $lines | Should -Not -Match 'no steps closed'
    }

    It "keeps each closed step's full number in the lead" {
        # a variable-length lookbehind anchored the strip after the first digit, collapsing
        # 'Step 22' / 'Step 23' both to 'Step 2' — the report read 'closed Step 2, Step 2'.
        $report = newRunReport 'C:/plans/foo.md' @('Step 22: pl slowness','Step 23: accumulated nits') 'stopped' 'sid-1'
        (getRunReportLines $report) -join "`n" | Should -Match 'closed Step 22, Step 23'
    }

    It "shows the session's final text only when the run closed no steps" {
        # a run that closed steps has a commit to read for the detail; the closing message is only
        # the record when nothing was committed, so the line is gated on stepsClosed being empty.
        $report = newRunReport 'C:/plans/foo.md' @('Step 22: pl slowness') 'stopped' 'sid-1' 'the step hit a rate limit'
        (getRunReportLines $report) -join "`n" | Should -Not -Match 'the step hit a rate limit'
    }
}

Describe "sendRunNotification" {
    BeforeEach {
        function Send-UserNotification { param($Message, $Category) }
        Mock Send-UserNotification { }
    }

    It "does nothing when Send-UserNotification isn't available" {
        Mock Get-Command { $null } -ParameterFilter { $Name -eq 'Send-UserNotification' }
        { sendRunNotification (newRunReport 'C:/p.md' @('Step 1: a') 'stopped' 'sid-1') } | Should -Not -Throw
        Should -Invoke Send-UserNotification -Times 0
    }

    It "sends one notification naming the plan, the closed steps and the stop reason" {
        sendRunNotification (newRunReport 'C:/plans/foo.md' @('Step 1: a','Step 2: b') 'hit the 50-launch budget' 'sid-9')

        Should -Invoke Send-UserNotification -Times 1 -ParameterFilter {
            $Message -like '*foo.md*' -and $Message -like '*closed Step 1, Step 2*' -and $Message -like '*50-launch budget*'
        }
    }
}

Describe "runBranchReviewRun" {
    BeforeAll {
        $script:runRoot = ((New-Item -ItemType Directory "TestDrive:\branch-review-run").FullName -replace '\\', '/').TrimEnd('/')

        function newRunPlan([string] $name, [string[]] $stepNames) {
            $path = "$script:runRoot/$name.md"
            $headings = $stepNames | ForEach-Object { "## $_" }
            Set-Content $path (@('---', 'current-unit:', "  first: `"$($stepNames[0])`"", '  state: ready-to-implement',
                                  'workflow: branch-review', 'automatable: *', '---', "# $name", '') + $headings)
            return $path
        }

        function newRunEntry([string] $planFile) {
            return [pscustomobject]@{ planFile = $planFile; cwd = 'C:/de'; sessionIds = @(); harness = 'myharness' }
        }

        # Mimics /wrap's close: cut the step's body from the plan, then advance the pointer past it.
        # The report derives "steps closed" from which step headings leave the plan, so a mock that
        # only advances the pointer would close nothing and the run report would read empty.
        function closeStep([string] $plan, [string] $stepName) {
            $lines = Get-Content $plan | Where-Object { $_ -ne "## $stepName" }
            Set-Content $plan $lines
            $null = Set-PlanState -PlanFile $plan -Advance
        }
    }

    BeforeEach {
        Mock saveDb { }
        Mock writeRunReport { $script:capturedReport = $report }
        Mock sendRunNotification { $script:notifiedReport = $report }
        Mock getHarnessDescriptor { @{ name = 'myharness'; headlessFlag = '--headless' } }
        Mock commitGrantRefusedReason { $null }   # these plans declare no grant; let them proceed
        $script:capturedReport  = $null
        $script:notifiedReport  = $null
    }

    It "stops before launching when the plan is already gone, closing nothing" {
        $plan  = newRunPlan 'alreadygone' @('Step 1: a')
        Remove-Item -LiteralPath $plan
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        Mock launchCl { throw 'should not launch' }

        runBranchReviewRun $db $entry @()

        Should -Invoke launchCl -Times 0
        @($script:capturedReport.stepsClosed) | Should -Be @()
        $script:capturedReport.stopReason     | Should -Match 'plan finished'
    }

    It "advances the plan one step per launch, stopping when the plan finishes" {
        $plan  = newRunPlan 'threestep' @('Step 1: a', 'Step 2: b', 'Step 3: c')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        $script:launchCount = 0
        Mock launchCl {
            $script:launchCount++
            $state = Get-PlanState -PlanFile $planFile
            if ($state.First -eq 'Step 3: c') { Remove-Item -LiteralPath $planFile } else { closeStep $planFile $state.First }
            return 0
        }

        runBranchReviewRun $db $entry @()

        $script:launchCount                | Should -Be 3
        @($script:capturedReport.stepsClosed) | Should -Be @('Step 1: a','Step 2: b','Step 3: c')
        $script:capturedReport.stopReason  | Should -Match 'plan finished'
        Should -Invoke sendRunNotification -Times 1
    }

    It "reports every step a launch closed, not the launch count" {
        $plan  = newRunPlan 'batched' @('Step 1: a', 'Step 2: b')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        $script:launchCount = 0
        Mock launchCl {
            $script:launchCount++
            # one session wraps a two-step unit: cut both step bodies, then the plan is complete
            $lines = Get-Content $planFile | Where-Object { $_ -ne '## Step 1: a' -and $_ -ne '## Step 2: b' }
            Set-Content $planFile $lines
            Remove-Item -LiteralPath $planFile
            return 0
        }

        runBranchReviewRun $db $entry @()

        $script:launchCount                 | Should -Be 1
        @($script:capturedReport.stepsClosed) | Should -Be @('Step 1: a','Step 2: b')
        $script:capturedReport.stopReason   | Should -Match 'plan finished'
    }

    It "passes -Unattended and the harness's headless flag on every launch" {
        $plan  = newRunPlan 'headlesscheck' @('Step 1: a')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        Mock launchCl { Remove-Item -LiteralPath $planFile; return 0 }

        runBranchReviewRun $db $entry @()

        Should -Invoke launchCl -ParameterFilter { $Unattended -eq $true -and $args -contains '--headless' }
    }

    It "registers a fresh session id per launch, via getFreshSessionArgs" {
        $plan  = newRunPlan 'sessioncheck' @('Step 1: a', 'Step 2: b')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        Mock launchCl { Remove-Item -LiteralPath $planFile; return 0 }

        runBranchReviewRun $db $entry @()

        @($entry.sessionIds) | Should -HaveCount 1
    }

    It "records the last session's closing text in the report, read through the harness's session adapter" {
        Mock getHarnessDescriptor { @{ name = 'myharness'; headlessFlag = '--headless'
                                       sessionInfo = { param($sid) [pscustomobject]@{ sid = $sid; lastActive = (Get-Date); accomplished = "closing text of $sid" } } } }
        $plan  = newRunPlan 'finaltext' @('Step 1: a')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        Mock launchCl { Remove-Item -LiteralPath $planFile; return 0 }

        runBranchReviewRun $db $entry @()

        $script:capturedReport.sessionFinalText | Should -Be "closing text of $($entry.sessionIds[-1])"
    }

    It "stops on a non-zero exit and reports the code" {
        $plan  = newRunPlan 'failstep' @('Step 1: a', 'Step 2: b')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        Mock launchCl { return 1 }

        runBranchReviewRun $db $entry @()

        Should -Invoke launchCl -Times 1
        @($script:capturedReport.stepsClosed) | Should -Be @()   # a failed launch closed no step
        $script:capturedReport.stopReason     | Should -Match 'exited with code 1'
    }

    It "stops when a step makes no progress" {
        $plan  = newRunPlan 'stalled' @('Step 1: a', 'Step 2: b')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        Mock launchCl { return 0 }   # never advances the pointer

        runBranchReviewRun $db $entry @()

        Should -Invoke launchCl -Times 1
        @($script:capturedReport.stepsClosed) | Should -Be @()   # a stalled launch closed no step
        $script:capturedReport.stopReason     | Should -Match 'no progress'
    }

    It "stops when a launch times out, naming the timed-out session in the report" {
        $plan  = newRunPlan 'timedout' @('Step 1: a', 'Step 2: b')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        Mock launchCl { return (getLaunchTimeoutCode) }   # the cap fired; the child was killed

        runBranchReviewRun $db $entry @()

        Should -Invoke launchCl -Times 1
        @($script:capturedReport.stepsClosed) | Should -Be @()   # a killed launch closed no step
        $script:capturedReport.lastSessionId  | Should -Be (@($entry.sessionIds)[-1])
        $script:capturedReport.stopReason     | Should -Match 'timed out'
        $script:capturedReport.stopReason     | Should -Match (@($entry.sessionIds)[-1])
    }

    It "stops at the review checkpoint without spending another launch" {
        $plan  = newRunPlan 'reviewstop' @('Step 1: a', 'Step 2: b')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        Mock launchCl { $null = Set-PlanState -PlanFile $planFile -State ready-for-user-review; return 0 }

        runBranchReviewRun $db $entry @()

        Should -Invoke launchCl -Times 1
        $script:capturedReport.stopReason | Should -Match 'review'
    }

    It "reads a last-step close as finished, not as the review checkpoint — one launch, no wasted relaunch" {
        # /wrap on the final step cuts its body, then -Advance lands the plan at ready-for-user-review
        # with no headings. The loop's next preflight must see HasSteps false and stop as finished —
        # not spend another launch against a stepless plan (the old no-progress stall).
        $plan  = newRunPlan 'laststep' @('Step 1: a')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        Mock launchCl {
            $lines = Get-Content $planFile | Where-Object { $_ -ne '## Step 1: a' }
            Set-Content $planFile $lines
            $null = Set-PlanState -PlanFile $planFile -Advance   # now lands ready-for-user-review, no headings
            return 0
        }

        runBranchReviewRun $db $entry @()

        Should -Invoke launchCl -Times 1
        @($script:capturedReport.stepsClosed) | Should -Be @('Step 1: a')
        $script:capturedReport.stopReason     | Should -Match 'plan finished'
    }

    It "stops before launching when the commit grant is refused" {
        $plan = "$script:runRoot/grantrefused.md"
        Set-Content $plan @('---', 'current-unit:', '  first: "Step 1: a"', '  state: ready-to-implement',
                             'workflow: branch-review', 'automatable: *', 'commit-grant:', '  branch: "feature"', '  repos: [myrepo]',
                             '---', '# grantrefused', '', '## Step 1: a', '## Step 2: b')
        Mock commitGrantRefusedReason { 'on branch someoneelses, not feature' }
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        Mock launchCl { throw 'should not launch' }

        runBranchReviewRun $db $entry @()

        Should -Invoke launchCl -Times 0
        $script:capturedReport.stopReason | Should -Match 'grant refused'
    }

    It "stops before launching when the current step is not automatable, naming the step" {
        $plan = "$script:runRoot/notauto.md"
        Set-Content $plan @('---', 'current-unit:', '  first: "Step 1: a"', '  state: ready-to-implement',
                             'workflow: branch-review', 'automatable: 2',
                             '---', '# notauto', '', '## Step 1: a', '## Step 2: b')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        Mock launchCl { throw 'should not launch' }

        runBranchReviewRun $db $entry @()

        Should -Invoke launchCl -Times 0
        $script:capturedReport.stopReason | Should -Match 'not automatable'
        $script:capturedReport.stopReason | Should -Match 'Step 1'
    }

    It "proceeds when the current step is in the automatable set" {
        $plan = "$script:runRoot/autook.md"
        Set-Content $plan @('---', 'current-unit:', '  first: "Step 1: a"', '  state: ready-to-implement',
                             'workflow: branch-review', 'automatable: 1-2',
                             '---', '# autook', '', '## Step 1: a', '## Step 2: b')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        $script:launchCount = 0
        Mock launchCl {
            $script:launchCount++
            $state = Get-PlanState -PlanFile $planFile
            if ($state.First -eq 'Step 2: b') { Remove-Item -LiteralPath $planFile } else { closeStep $planFile $state.First }
            return 0
        }

        runBranchReviewRun $db $entry @()

        $script:launchCount | Should -Be 2
    }

    It "stops at the 50-launch budget for a run that keeps progressing" {
        $plan  = newRunPlan 'longrun' @('Step 1: a', 'Step 2: b')
        $entry = newRunEntry $plan
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        $script:launchCount = 0
        Mock launchCl {
            $script:launchCount++
            # advances the pointer but cuts no step body — progress that never closes a step
            $state = Get-PlanState -PlanFile $planFile
            $next  = if ($state.First -eq 'Step 1: a') { 'Step 2: b' } else { 'Step 1: a' }
            $null  = Set-PlanState -PlanFile $planFile -Advance -ToStep $next
            return 0
        }

        runBranchReviewRun $db $entry @()

        $script:launchCount                         | Should -Be 50
        @($script:capturedReport.stepsClosed)       | Should -Be @()
        $script:capturedReport.stopReason           | Should -Match '50-launch budget'
    }
}

Describe "resumeWasRefused" {
    BeforeAll {
        $entry = [pscustomobject]@{ planFile = 'C:/plans/p.md'; harness = 'claude'; sessionIds = @('sid-1') }
    }

    It "treats a session with no log at all as refused" {
        Mock getSessionInfos { @() }

        resumeWasRefused $entry 'sid-1' (Get-Date) | Should -BeTrue
    }

    It "treats a log untouched since the launch as refused" {
        $launchedAt = Get-Date
        Mock getSessionInfos { @([pscustomobject]@{ sid = 'sid-1'; lastActive = $launchedAt.AddSeconds(-1); summary = 's' }) }

        resumeWasRefused $entry 'sid-1' $launchedAt | Should -BeTrue
    }

    It "treats a log written to after the launch as a session that ran" {
        $launchedAt = Get-Date
        Mock getSessionInfos { @([pscustomobject]@{ sid = 'sid-1'; lastActive = $launchedAt.AddSeconds(1); summary = 's' }) }

        resumeWasRefused $entry 'sid-1' $launchedAt | Should -BeFalse
    }

    It "looks the session up under the entry's own harness" {
        $entry.harness = 'customtool'
        $script:harnessAsked = $null
        Mock getSessionInfos { $script:harnessAsked = $harness; @() }

        $null = resumeWasRefused $entry 'sid-1' (Get-Date)

        $script:harnessAsked | Should -Be 'customtool'
    }
    It "looks a session with a harness on record up under that harness" {
        $recorded = [pscustomobject]@{ planFile = 'C:/plans/p.md'; harness = 'pi'; sessionIds = @('sid-1') }
        attachSessionRecords @($recorded) @{ 'sid-1' = @{ harness = 'claude' } }
        $script:harnessAsked = $null
        Mock getSessionInfos { $script:harnessAsked = $harness; @() }

        $null = resumeWasRefused $recorded 'sid-1' (Get-Date)

        $script:harnessAsked | Should -Be 'claude'
    }
}

Describe "getShortId" {
    It "returns the first 8 characters of a long id" {
        getShortId '2d0d11ba-006c-427d-b0b7-9005b885dcb1' | Should -Be '2d0d11ba'
    }

    It "passes through a shorter id unchanged" {
        getShortId '2d0d11ba' | Should -Be '2d0d11ba'
    }
}

Describe "buildLaunchRowLabel" {
    BeforeAll {
        function newFreshLabelRow {
            return @{ kind = 'fresh'; phase = 'refine'; nextStep = 'Step 1: x' }
        }
    }

    It "a session row shows its short id, start→last dates, and its accomplishment" {
        $row = @{ kind = 'session'; info = [pscustomobject]@{ sid = '2d0d11ba-006c-427d-b0b7-9005b885dcb1';
            startedAt = (Get-Date '2026-06-04 08:15'); lastActive = (Get-Date '2026-06-04 09:30');
            summary = 'did a thing'; accomplished = 'finished the step' } }

        buildLaunchRowLabel $row | Should -Be '2d0d11ba  2026-06-04 08:15 → 2026-06-04 09:30  finished the step'
    }

    It "a session row falls back to its summary when it has no accomplishment" {
        $row = @{ kind = 'session'; info = [pscustomobject]@{ sid = '2d0d11ba-006c-427d-b0b7-9005b885dcb1';
            startedAt = (Get-Date '2026-06-04 08:15'); lastActive = (Get-Date '2026-06-04 09:30');
            summary = 'initial prompt' } }

        buildLaunchRowLabel $row | Should -Be '2d0d11ba  2026-06-04 08:15 → 2026-06-04 09:30  initial prompt'
    }

    It "a session row omits the start date and arrow when the harness records no start" {
        $row = @{ kind = 'session'; info = [pscustomobject]@{ sid = '2d0d11ba'; lastActive = (Get-Date '2026-06-04 09:30'); summary = 'did a thing' } }

        buildLaunchRowLabel $row | Should -Be '2d0d11ba  2026-06-04 09:30  did a thing'
    }

    It "a session row flattens a multi-line accomplishment so the row stays on one line" {
        $row = @{ kind = 'session'; info = [pscustomobject]@{ sid = '2d0d11ba-006c-427d-b0b7-9005b885dcb1';
            lastActive = (Get-Date '2026-06-04 09:30');
            summary = 'initial prompt'; accomplished = "Step 14 is complete.`n**The change** — it now works." } }

        $label = buildLaunchRowLabel $row
        $label | Should -Be '2d0d11ba  2026-06-04 09:30  Step 14 is complete. **The change** — it now works.'
        $label | Should -Not -Match "`n"
    }

    It "a fresh row names the phase and the next step; harness and model are the widget's" {
        buildLaunchRowLabel (newFreshLabelRow) | Should -Be '(start fresh session)   refine   Step 1: x'
    }

    It "a fresh row with no next step omits it, leaving no trailing separator" {
        $row = newFreshLabelRow
        $row.nextStep = ''

        buildLaunchRowLabel $row | Should -Be '(start fresh session)   refine'
    }
}

Describe "endsRunAtPhaseBoundary" {
    It "is true for tick-tock, and for the values that mean it" -TestCases @(
        @{ Workflow = $null }
        @{ Workflow = 'tick-tock' }
        @{ Workflow = 'nonsense' }
    ) {
        param($Workflow)
        endsRunAtPhaseBoundary $Workflow | Should -BeTrue
    }

    It "is false for the modes where the agent carries on past the boundary" -TestCases @(
        @{ Workflow = 'step-review' }
        @{ Workflow = 'branch-review' }
    ) {
        param($Workflow)
        endsRunAtPhaseBoundary $Workflow | Should -BeFalse
    }
}

Describe "getContinuePrompt" {
    It "names the predecessor, its log and the plan, and asks to carry on its work" {
        $prompt = getContinuePrompt '0123abcd-4567-89ef-0123-456789abcdef' 'C:/plans/myplan.md' 'C:/logs/0123abcd.jsonl'

        $prompt | Should -BeLike '*session 0123abcd-4567-89ef-0123-456789abcdef*'
        $prompt | Should -BeLike '*C:/plans/myplan.md*'
        $prompt | Should -BeLike '*C:/logs/0123abcd.jsonl*'
        $prompt | Should -BeLike '*continue*'
    }

    It "leaves the log out when its path is unknown" {
        $prompt = getContinuePrompt 'sid-1' 'C:/plans/myplan.md' ''

        $prompt | Should -Not -BeLike '*log*'
        $prompt | Should -BeLike '*session sid-1*'
    }
}

Describe "getLaunchPrompt" {
    It "names the activity and the plan file" -TestCases @(
        @{ Phase = 'plan';      Match = 'work out what the steps should be' }
        @{ Phase = 'refine';    Match = 'refine the next step' }
        @{ Phase = 'implement'; Match = 'do the next step' }
    ) {
        param($Phase, $Match)
        $prompt = getLaunchPrompt $Phase 'C:/p/x.md' $null

        $prompt | Should -Match $Match
        $prompt | Should -Match ([regex]::Escape('C:/p/x.md'))
    }

    It "the review prompt names the stored state and asks to catch up on recent context" -TestCases @(
        @{ State = 'ready-for-user-review' }
        @{ State = 'ready-for-refined-step-review' }
    ) {
        param($State)
        getLaunchPrompt 'review' 'C:/p/x.md' $null $State |
            Should -Be "The plan, C:/p/x.md, is in $State state. Please read the plan, check you know where the recent context is, e.g. the last session and which commits in repos, then wait for the user's prompt."
    }

    It "the discuss prompt asks to read the plan and then wait for the user's questions" {
        getLaunchPrompt 'discuss' 'C:/p/x.md' $null |
            Should -Be "Let's discuss the plan, C:/p/x.md. Please read it and then wait for my questions"
    }

    It "the refine prompt asks for refine-then-implement where a run doesn't stop at the boundary" -TestCases @(
        @{ Workflow = 'step-review' }
        @{ Workflow = 'branch-review' }
    ) {
        param($Workflow)
        getLaunchPrompt 'refine' 'C:/p/x.md' $Workflow | Should -Be 'Please refine (if needed) and implement the next step in C:/p/x.md'
    }

    It "the refine prompt asks for the refine alone in tick-tock" -TestCases @(
        @{ Workflow = $null }
        @{ Workflow = 'tick-tock' }
    ) {
        param($Workflow)
        getLaunchPrompt 'refine' 'C:/p/x.md' $Workflow | Should -Be 'Please refine the next step in C:/p/x.md'
    }

    It "the other phases' prompts don't vary by workflow" -TestCases @(
        @{ Phase = 'plan' }
        @{ Phase = 'implement' }
        @{ Phase = 'review' }
        @{ Phase = 'discuss' }
    ) {
        param($Phase)
        getLaunchPrompt $Phase 'C:/p/x.md' 'branch-review' | Should -Be (getLaunchPrompt $Phase 'C:/p/x.md' $null)
    }

    It "the headless prompt appends the one-step contract to the base activity" -TestCases @(
        @{ Phase = 'implement'; Base = 'do the next step' }
        @{ Phase = 'refine';    Base = 'implement the next step' }
    ) {
        param($Phase, $Base)
        $prompt = getLaunchPrompt $Phase 'C:/p/x.md' 'branch-review' $null -Headless

        $prompt | Should -Match $Base
        $prompt | Should -Match 'headless'
        $prompt | Should -Match 'do not start the next step'
        $prompt | Should -Match 'closing message'
    }

    It "the headless contract carries the branch-review close recipe (incl. the design-step case)" -TestCases @(
        @{ Phase = 'implement' }
        @{ Phase = 'refine' }
    ) {
        param($Phase)
        $prompt = getLaunchPrompt $Phase 'C:/p/x.md' 'branch-review' $null -Headless

        $prompt | Should -Match 'ready-for-user-review'
        $prompt | Should -Match 'invoke /wrap'
        $prompt | Should -Match 'record it in the step body'
    }

    It "the contract applies only to refine and implement - review and discuss never launch headless" -TestCases @(
        @{ Phase = 'review' }
        @{ Phase = 'discuss' }
    ) {
        param($Phase)
        getLaunchPrompt $Phase 'C:/p/x.md' $null $null -Headless |
            Should -Be (getLaunchPrompt $Phase 'C:/p/x.md' $null $null)
    }

    It "throws on an unknown phase" {
        { getLaunchPrompt 'nonsense' 'C:/p/x.md' $null } | Should -Throw
    }
}

Describe "getLaunchAction" {
    BeforeAll {
        function newPlanState([string] $state, $hasSteps = $true, [string] $workflow = $null) {
            return [pscustomobject]@{ State = $state; HasSteps = $hasSteps; Workflow = $workflow }
        }
    }

    It "defaults the intent from the unit's state" -TestCases @(
        @{ State = 'ready-to-refine';       Expected = 'refine' }
        @{ State = 'ready-to-implement';    Expected = 'implement' }
        @{ State = 'ready-for-user-review'; Expected = 'review' }
    ) {
        param($State, $Expected)
        (getLaunchAction (newPlanState $State)).intent | Should -Be $Expected
    }

    It "a refined step awaiting review is the user's checkpoint in tick-tock" -TestCases @(
        @{ Workflow = $null }
        @{ Workflow = 'tick-tock' }
    ) {
        param($Workflow)
        (getLaunchAction (newPlanState 'ready-for-refined-step-review' $true $Workflow)).intent |
            Should -Be 'review'
    }

    It "a refined step awaiting review means a stopped session in the other modes, so: implement" -TestCases @(
        @{ Workflow = 'step-review' }
        @{ Workflow = 'branch-review' }
    ) {
        param($Workflow)
        (getLaunchAction (newPlanState 'ready-for-refined-step-review' $true $Workflow)).intent |
            Should -Be 'implement'
    }

    It "missing or unrecognized state, with steps in the file: refine" -TestCases @(
        @{ State = $null }
        @{ State = 'discussing' }
    ) {
        param($State)
        (getLaunchAction (newPlanState $State)).intent | Should -Be 'refine'
    }

    It "a skeleton — no steps yet — gets the plan intent, since there is no next step to refine" {
        (getLaunchAction (newPlanState $null $false)).intent | Should -Be 'plan'
    }

    It "a stepless file whose state is set still follows the state" {
        (getLaunchAction (newPlanState 'ready-to-implement' $false)).intent | Should -Be 'implement'
    }

}
Describe "getAutoLaunchPhase" {
    BeforeAll {
        $script:planFile = 'C:/plans/auto.md'
        $script:launchedAt = [datetime]::Parse('2026-12-07T10:00:00Z', [cultureinfo]::InvariantCulture, 'AdjustToUniversal, AssumeUniversal')

        function newAutoEntry([string] $enterKind = 'fresh', $records = $null) {
            [pscustomobject]@{
                planFile    = $script:planFile
                enterKind   = $enterKind
                sessionRecords = if ($records) { $records } else { @{} }
            }
        }
        function newAutoPlanState([string] $state) {
            [pscustomobject]@{ State = $state; HasSteps = $true; Workflow = 'tick-tock' }
        }
        function newLastLaunch([string] $planFile = $script:planFile, [string] $state = 'ready-for-refined-step-review') {
            @{ planFile = $planFile; launchedAt = $script:launchedAt; state = $state }
        }
    }

    It "returns the phase when every condition holds" {
        $entry = newAutoEntry 'fresh' @{ 'sid-1' = @{ handedOff = '2026-12-07T10:00:01+00:00' } }
        $planState = newAutoPlanState 'ready-to-implement'

        getAutoLaunchPhase (newLastLaunch) $entry $planState $false | Should -Be 'implement'
    }

    It "returns $null when the last launch was for a different plan" {
        $entry = newAutoEntry 'fresh' @{ 'sid-1' = @{ handedOff = '2026-12-07T10:00:01+00:00' } }
        $planState = newAutoPlanState 'ready-to-implement'

        getAutoLaunchPhase (newLastLaunch 'C:/plans/other.md') $entry $planState $false | Should -BeNullOrEmpty
    }

    It "returns $null when the entry is live" {
        $entry = newAutoEntry 'fresh' @{ 'sid-1' = @{ handedOff = '2026-12-07T10:00:01+00:00' } }
        $planState = newAutoPlanState 'ready-to-implement'

        getAutoLaunchPhase (newLastLaunch) $entry $planState $true | Should -BeNullOrEmpty
    }

    It "returns $null when enterKind is not fresh" -TestCases @(
        @{ kind = 'resume' }
        @{ kind = 'pick' }
    ) {
        param($kind)
        $entry = newAutoEntry $kind @{ 'sid-1' = @{ handedOff = '2026-12-07T10:00:01+00:00' } }
        $planState = newAutoPlanState 'ready-to-implement'

        getAutoLaunchPhase (newLastLaunch) $entry $planState $false | Should -BeNullOrEmpty
    }

    It "returns $null when the plan state is unchanged" {
        $entry = newAutoEntry 'fresh' @{ 'sid-1' = @{ handedOff = '2026-12-07T10:00:01+00:00' } }
        $planState = newAutoPlanState 'ready-for-refined-step-review'

        getAutoLaunchPhase (newLastLaunch) $entry $planState $false | Should -BeNullOrEmpty
    }

    It "returns $null when the intent is review" {
        $entry = newAutoEntry 'fresh' @{ 'sid-1' = @{ handedOff = '2026-12-07T10:00:01+00:00' } }
        $planState = newAutoPlanState 'ready-for-user-review'

        getAutoLaunchPhase (newLastLaunch) $entry $planState $false | Should -BeNullOrEmpty
    }

    It "returns $null when no session has handedOff at or after launchedAt" -TestCases @(
        @{ case = 'no handedOff';    records = @{ 'sid-1' = @{ steps = @('Step 1') } } }
        @{ case = 'handedOff before'; records = @{ 'sid-1' = @{ handedOff = '2026-12-07T09:59:59+00:00' } } }
    ) {
        param($records)
        $entry = newAutoEntry 'fresh' $records
        $planState = newAutoPlanState 'ready-to-implement'

        getAutoLaunchPhase (newLastLaunch) $entry $planState $false | Should -BeNullOrEmpty
    }

    It "returns $null with no last launch" {
        $entry = newAutoEntry 'fresh' @{ 'sid-1' = @{ handedOff = '2026-12-07T10:00:01+00:00' } }
        $planState = newAutoPlanState 'ready-to-implement'

        getAutoLaunchPhase $null $entry $planState $false | Should -BeNullOrEmpty
    }
}
Describe "runAutoLaunchCountdown" {
    BeforeEach {
        Mock Write-Host { }
    }

    It "a key cancels: returns $false" {
        Mock keyAvailable { $true }
        Mock readListKey { [pscustomobject]@{Key = 'A'} }
        Mock sleepMs { }

        runAutoLaunchCountdown 'implement' 'claude: Opus' | Should -BeFalse
    }

    It "no key: returns $true after the deadline" {
        Mock keyAvailable { $false }
        Mock sleepMs { }

        runAutoLaunchCountdown 'implement' 'claude: Opus' 0 | Should -BeTrue
    }
}

Describe "tryAutoLaunch" {
    BeforeAll {
        $script:taRoot = ((New-Item -ItemType Directory "TestDrive:\plans-ta").FullName -replace '\\', '/').TrimEnd('/')

        function newTaPlan([string] $name, [string] $state = 'ready-to-implement') {
            $path = "$script:taRoot/$name.md"
            Set-Content $path @("# $name", "", "## Step 1: first")
            $null = Set-PlanState -PlanFile $path -State $state
            return $path
        }
        function newTaEntry([string] $plan, $records = $null) {
            $entry = [pscustomobject]@{ planFile = $plan; cwd = 'C:/de'; sessionIds = @(); harness = 'claude' }
            if ($records) { $entry | Add-Member sessionRecords $records -Force }
            $db = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
            attachEntryInfo $db
            return $entry
        }
        function utc([string] $s) { [datetime]::Parse($s, [cultureinfo]::InvariantCulture, 'AdjustToUniversal, AssumeUniversal') }
    }

    BeforeEach {
        Mock saveDb { }
        Mock Write-Host { }
        Mock clearConsole { }
        Mock getSessionInfos { @() }
        Mock Get-SessionRecord { $null }
        Mock getSessionModel { $null }
        Mock tryInvokeAgentModelList { $null }
        Mock renderList { }
        Mock runAutoLaunchCountdown { $true }
        $script:launched = $null
        Mock launchFromMain { $script:launched = $true; return $true }
    }

    It "launches when the last launch qualifies" {
        $plan  = newTaPlan 'ta-qualify'
        $entry = newTaEntry $plan @{ 'sid-1' = @{ handedOff = '2026-12-07T10:00:01+00:00' } }
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        $lastLaunch = @{ planFile = $plan; launchedAt = (utc '2026-12-07T10:00:00Z'); state = 'ready-for-refined-step-review' }

        $result = tryAutoLaunch $db 0 @() @() @() @() $null $lastLaunch

        $result | Should -Be $plan
        $script:launched | Should -BeTrue
    }

    It "shows no countdown when the last launch doesn't qualify" {
        $plan  = newTaPlan 'ta-noqualify'
        $entry = newTaEntry $plan @{}
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        $lastLaunch = @{ planFile = $plan; launchedAt = (utc '2026-12-07T10:00:00Z'); state = 'ready-to-implement' }

        $result = tryAutoLaunch $db 0 @() @() @() @() $null $lastLaunch

        $result | Should -BeNullOrEmpty
        $script:launched | Should -BeNullOrEmpty
        Should -Invoke renderList -Times 0
    }

    It "no second countdown after an auto-launched session exits without changing the state" {
        $plan  = newTaPlan 'ta-noloop'
        $entry = newTaEntry $plan @{ 'sid-1' = @{ handedOff = '2026-12-07T10:00:01+00:00' } }
        $db    = [System.Collections.Generic.List[object]]::new(); $db.Add($entry)
        # The auto-launched session exits without changing the state: state is still ready-to-implement
        $lastLaunch = @{ planFile = $plan; launchedAt = (utc '2026-12-07T10:00:00Z'); state = 'ready-to-implement' }

        $result = tryAutoLaunch $db 0 @() @() @() @() $null $lastLaunch

        $result | Should -BeNullOrEmpty
        Should -Invoke renderList -Times 0
    }
}

Describe "getSessionPickerTitle" {
    BeforeAll {
        $script:titleRoot = ((New-Item -ItemType Directory "TestDrive:\picker-title").FullName -replace '\\', '/').TrimEnd('/')
    }

    It "combines the filename and the plan's heading" {
        $path = "$script:titleRoot/foo.md"
        Set-Content $path @("# Foo Plan", "", "## Step 1: x")

        getSessionPickerTitle $path | Should -Be 'foo.md — Foo Plan'
    }

    It "falls back to just the filename when the plan has no heading" {
        $path = "$script:titleRoot/bar.md"
        Set-Content $path @("no heading here")

        getSessionPickerTitle $path | Should -Be 'bar.md'
    }
}

Describe "getFreshSessionArgs" {
    It "generates a --session-id, returns it, and appends it to entry.sessionIds" {
        $entry = [pscustomobject]@{ sessionIds = @() }

        $got = getFreshSessionArgs 'claude' $entry

        $got[0] | Should -Be '--session-id'
        $got[1] | Should -Match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
        $entry.sessionIds | Should -Contain $got[1]
    }

    It "returns no args and leaves sessionIds untouched for copilot (its own launcher supplies one)" {
        $entry = [pscustomobject]@{ sessionIds = @('existing') }

        $got = getFreshSessionArgs 'copilot' $entry

        @($got).Count         | Should -Be 0
        @($entry.sessionIds) | Should -Be @('existing')
    }

    It "generates a --session-id for a custom harness too (it can't detect its own fresh session otherwise)" {
        $entry = [pscustomobject]@{ sessionIds = @() }

        $got = getFreshSessionArgs 'customtool' $entry

        $got[0] | Should -Be '--session-id'
        $got[1] | Should -Match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
        $entry.sessionIds | Should -Contain $got[1]
    }
}

Describe "sessionIsSpent" {
    BeforeAll {
        $script:headings = @('Step 5.2: Which steps', 'Step 6: Later one')
    }

    It "is not spent while a step it worked on is still in the plan, matched by its label: <case>" -TestCases @(
        @{ case = 'same heading';     steps = @('Step 6: Later one') }
        @{ case = 'label only';       steps = @('Step 5.2') }
        @{ case = 'renamed, recased'; steps = @('step 6: an old title') }
        @{ case = 'one of several';   steps = @('Step 4', 'Step 5.2') }
    ) {
        param($steps)
        sessionIsSpent @{ steps = $steps } $script:headings | Should -BeFalse
    }

    It "is spent once every step it worked on has left the plan" {
        sessionIsSpent @{ steps = @('Step 4', 'Step 5') } $script:headings | Should -BeTrue
    }

    It "is spent once handed off, even with its step still in the plan" {
        sessionIsSpent @{ steps = @('Step 6'); handedOff = '2026-12-03T10:00:00+00:00' } $script:headings | Should -BeTrue
    }

    It "is spent with no step on record: <case>" -TestCases @(
        @{ case = 'no record';         record = $null }
        @{ case = 'no steps field';    record = @{ harness = 'pi' } }
    ) {
        param($record)
        sessionIsSpent $record $script:headings | Should -BeTrue
    }

    It "is spent when the plan has no steps left" {
        sessionIsSpent @{ steps = @('Step 6') } @() | Should -BeTrue
    }

    Context "superseded: the plan's state changed after the session was last active" {
        BeforeAll {
            $script:open    = @{ steps = @('Step 6') }
            $script:changed = '2026-12-03T10:00:00Z'
            $script:utc     = { param($s) [datetime]::Parse($s, [cultureinfo]::InvariantCulture, 'AdjustToUniversal, AssumeUniversal') }
        }

        It "is spent when last active before the change (an abandoned session, or one whose phase another finished)" {
            sessionIsSpent $script:open $script:headings $script:changed (& $script:utc '2026-12-03T09:59:59Z') | Should -BeTrue
        }

        It "is not spent when active after it (the session that made the change, and carried on)" {
            sessionIsSpent $script:open $script:headings $script:changed (& $script:utc '2026-12-03T10:00:01Z') | Should -BeFalse
        }

        It "compares a local lastActive in UTC" {
            $justAfter = (& $script:utc '2026-12-03T10:00:01Z').ToLocalTime()

            sessionIsSpent $script:open $script:headings $script:changed $justAfter | Should -BeFalse
        }

        It "doesn't apply without a stamp (a plan that predates it) or without a lastActive" {
            sessionIsSpent $script:open $script:headings $null (& $script:utc '2020-01-01T00:00:00Z') | Should -BeFalse
            sessionIsSpent $script:open $script:headings $script:changed $null | Should -BeFalse
        }
    }
}

Describe "getSessionInfos" {
    BeforeEach {
        # The harness's own adapter (its registry entry's sessionInfo) knows its log store; here, three sessions
        # have logs and the rest don't.
        $script:asked = [System.Collections.Generic.List[string]]::new()
        Mock getHarnessDescriptor { @{ name = 'mytool'; sessionInfo = {
            param($sid)
            $script:asked.Add($sid)
            $when = @{ 'sid-old' = '2026-01-01'; 'sid-new' = '2026-06-01'; 'sid-mid' = '2026-03-01' }[$sid]
            if ($when) { [pscustomobject]@{ sid = $sid; lastActive = (Get-Date $when); summary = "s $sid" } }
        } } }
    }

    It "asks the harness's adapter for each session, most recently active first" {
        $infos = @(getSessionInfos @('sid-old', 'sid-mid', 'sid-new') 'mytool')

        @($infos.sid)   | Should -Be @('sid-new', 'sid-mid', 'sid-old')
        @($script:asked) | Should -Be @('sid-old', 'sid-mid', 'sid-new')
    }

    It "leaves out the sessions the adapter finds no log for" {
        @((getSessionInfos @('sid-new', 'sid-missing') 'mytool').sid) | Should -Be @('sid-new')
    }

    It "skips empty ids, and returns empty for an empty list" {
        @(getSessionInfos @('', $null) 'mytool') | Should -HaveCount 0
        $script:asked.Count | Should -Be 0
    }

    It "returns empty for a harness with no adapter, or no registered descriptor" {
        Mock getHarnessDescriptor { @{ name = 'storeless' } }
        @(getSessionInfos @('sid-new') 'storeless') | Should -HaveCount 0

        Mock getHarnessDescriptor { $null }
        @(getSessionInfos @('sid-new') 'unknownharness') | Should -HaveCount 0
    }
}

# A harness with a sessionFiles adapter: pl stats the files, reads only the sessions it shows, and caches the reads.
Describe "getSessionInfos, through the session cache" {
    BeforeAll {
        $script:cacheRoot = ((New-Item -ItemType Directory "TestDrive:\session-cache").FullName -replace '\\', '/').TrimEnd('/')
    }

    BeforeEach {
        resetLauncherMemos
        $script:logDir = "$script:cacheRoot/$([guid]::NewGuid())"
        $null = New-Item -ItemType Directory $script:logDir
        $script:infoReads  = [System.Collections.Generic.List[string]]::new()
        $script:modelReads = [System.Collections.Generic.List[string]]::new()
        # The session's files: its log, then an optional <sid>.idx that its summary is also read from (as claude's
        # sessions-index.json is).
        Mock getHarnessDescriptor { @{ name = 'mytool'
            sessionFiles = { param($sid)
                Get-Item -LiteralPath "$script:logDir/$sid.jsonl" -ErrorAction Ignore
                Get-Item -LiteralPath "$script:logDir/$sid.idx" -ErrorAction Ignore }
            sessionInfo  = { param($sid)
                $script:infoReads.Add($sid)
                $log = Get-Item -LiteralPath "$script:logDir/$sid.jsonl" -ErrorAction Ignore
                if (-not $log) { return }
                $idx = Get-Item -LiteralPath "$script:logDir/$sid.idx" -ErrorAction Ignore
                $summary = (Get-Content -LiteralPath $log.FullName -Raw).Trim()
                if ($idx) { $summary += ' / ' + (Get-Content -LiteralPath $idx.FullName -Raw).Trim() }
                [pscustomobject]@{ sid = $sid; path = $log.FullName; lastActive = $log.LastWriteTime; summary = $summary } }
            sessionModel = { param($path) $script:modelReads.Add($path); 'model-' + (Split-Path $path -LeafBase) }
        } }

        # A log whose content is $text, last written $minutesAgo minutes ago.
        function writeLog([string] $sid, [string] $text, [int] $minutesAgo = 0) {
            Set-Content -LiteralPath "$script:logDir/$sid.jsonl" $text
            (Get-Item -LiteralPath "$script:logDir/$sid.jsonl").LastWriteTime = (Get-Date).AddMinutes(-$minutesAgo)
        }
    }
    AfterAll { resetLauncherMemos }

    It "reads only the most recent sessions asked for, by their log's last write" {
        foreach ($i in 1..5) { writeLog "s$i" "text $i" (10 - $i) }

        $infos = @(getSessionInfos @('s1', 's2', 's3', 's4', 's5', 's-nolog') 'mytool' -First 3)

        @($infos.sid)       | Should -Be @('s5', 's4', 's3')
        @($script:infoReads | Sort-Object) | Should -Be @('s3', 's4', 's5')
    }

    It "reads every session for a harness with no sessionFiles adapter, uncached" {
        Mock getHarnessDescriptor { @{ name = 'legacy'; sessionInfo = { param($sid)
            $script:infoReads.Add($sid)
            [pscustomobject]@{ sid = $sid; lastActive = (Get-Date).AddMinutes(-[int] $sid.Substring(1)) } } } }

        $first  = @(getSessionInfos @('s1', 's2', 's3', 's4') 'legacy' -First 2)
        $null   = @(getSessionInfos @('s1', 's2', 's3', 's4') 'legacy' -First 2)

        @($first.sid)           | Should -Be @('s1', 's2')
        $script:infoReads.Count | Should -Be 8
    }

    It "doesn't re-read a session whose files are unchanged" {
        writeLog 's1' 'one'

        $first  = @(getSessionInfos @('s1') 'mytool')
        $second = @(getSessionInfos @('s1') 'mytool')

        $first[0].summary       | Should -Be 'one'
        $second[0].summary      | Should -Be 'one'
        $script:infoReads.Count | Should -Be 1
    }

    It "re-reads a log that grew, as a live session's does between reads" {
        writeLog 's1' 'one'
        $null = getSessionInfos @('s1') 'mytool'
        $mtime = (Get-Item -LiteralPath "$script:logDir/s1.jsonl").LastWriteTime

        Add-Content -LiteralPath "$script:logDir/s1.jsonl" 'more'
        (Get-Item -LiteralPath "$script:logDir/s1.jsonl").LastWriteTime = $mtime   # the length alone changed
        $info = @(getSessionInfos @('s1') 'mytool')[0]

        $info.summary           | Should -Match 'more'
        $script:infoReads.Count | Should -Be 2
    }

    It "re-reads a log whose last write changed, though its length didn't" {
        writeLog 's1' 'one' 5
        $null = getSessionInfos @('s1') 'mytool'

        writeLog 's1' 'two' 1
        $info = @(getSessionInfos @('s1') 'mytool')[0]

        $info.summary           | Should -Be 'two'
        $script:infoReads.Count | Should -Be 2
    }

    It "re-reads when another file the session's info depends on changes, appears or goes" {
        writeLog 's1' 'one'
        $null = getSessionInfos @('s1') 'mytool'

        Set-Content -LiteralPath "$script:logDir/s1.idx" 'idx-a'
        (@(getSessionInfos @('s1') 'mytool')[0]).summary | Should -Be 'one / idx-a'

        Set-Content -LiteralPath "$script:logDir/s1.idx" 'idx-bb'
        (@(getSessionInfos @('s1') 'mytool')[0]).summary | Should -Be 'one / idx-bb'

        Remove-Item -LiteralPath "$script:logDir/s1.idx"
        (@(getSessionInfos @('s1') 'mytool')[0]).summary | Should -Be 'one'

        $script:infoReads.Count | Should -Be 4
    }

    It "re-reads a log that moved, though its length and last write are the same" {
        writeLog 's1' 'one'
        $null = getSessionInfos @('s1') 'mytool'

        $moved = "$script:cacheRoot/$([guid]::NewGuid())"
        $null = New-Item -ItemType Directory $moved
        Move-Item -LiteralPath "$script:logDir/s1.jsonl" "$moved/s1.jsonl"
        $script:logDir = $moved
        $info = @(getSessionInfos @('s1') 'mytool')[0]

        $info.path              | Should -Be (Get-Item -LiteralPath "$moved/s1.jsonl").FullName
        $script:infoReads.Count | Should -Be 2
    }

    It "caches the session's model with its info, and re-reads both after a change" {
        writeLog 's1' 'one' 5
        $info = @(getSessionInfos @('s1') 'mytool')[0]
        getSessionModel 'mytool' $info | Should -Be 'model-s1'
        $info = @(getSessionInfos @('s1') 'mytool')[0]
        getSessionModel 'mytool' $info | Should -Be 'model-s1'
        $script:modelReads.Count | Should -Be 1

        writeLog 's1' 'two' 1
        $info = @(getSessionInfos @('s1') 'mytool')[0]
        getSessionModel 'mytool' $info | Should -Be 'model-s1'

        $script:modelReads.Count | Should -Be 2
    }

    It "after a rebuild, holds only the sessions that rebuild looked up" {
        writeLog 's1' 'one'
        writeLog 's2' 'two'
        $null = getSessionInfos @('s1', 's2') 'mytool'
        Mock loadLauncherDb { [System.Collections.Generic.List[object]]::new() }
        Mock Get-SessionRecords { @{} }
        Mock saveDb { }
        Mock attachEntryInfo { $null = getSessionInfos @('s1') 'mytool' }
        Mock getHarnessDescriptors { @() }
        Mock getPlansDir { 'C:/plans' }
        Mock getSyncPath { @{ path = $null; notice = $null } }
        Mock readRunReport { $null }

        $null = buildLauncherContext
        $script:infoReads.Clear()
        $null = getSessionInfos @('s1', 's2') 'mytool'

        @($script:infoReads) | Should -Be @('s2')
    }
}

Describe "getShownSessions, over cached session reads" {
    BeforeEach {
        resetLauncherMemos
        $script:shownDir = ((New-Item -ItemType Directory "TestDrive:\shown-$([guid]::NewGuid())").FullName -replace '\\', '/').TrimEnd('/')
        Set-Content -LiteralPath "$script:shownDir/s1.jsonl" 'log'
        $script:infoReads = 0
        Mock getHarnessDescriptor { @{ name = 'mytool'
            sessionFiles = { param($sid) Get-Item -LiteralPath "$script:shownDir/$sid.jsonl" -ErrorAction Ignore }
            sessionInfo  = { param($sid)
                $script:infoReads++
                $log = Get-Item -LiteralPath "$script:shownDir/$sid.jsonl"
                [pscustomobject]@{ sid = $sid; path = $log.FullName; lastActive = $log.LastWriteTime } } } }
    }
    AfterAll { resetLauncherMemos }

    It "judges spent afresh each time, from the record, while the session's info comes from the cache" {
        $entry = [pscustomobject]@{ planFile = 'C:/plans/p.md'; cwd = 'C:/de'; sessionIds = @('s1'); harness = 'mytool' }
        $planState = @{ StepHeadings = @('Step 1: x'); StateChanged = $null }
        $script:record = @{ steps = @('Step 1') }
        Mock Get-SessionRecord { $script:record }

        $before = @(getShownSessions $entry $planState)
        $script:record = @{ steps = @('Step 1'); handedOff = '2026-12-12T00:00:00Z' }
        $after = @(getShownSessions $entry $planState)

        $before[0].spent    | Should -BeFalse
        $after[0].spent     | Should -BeTrue
        $script:infoReads   | Should -Be 1
    }

    It "reads only the 3 sessions it shows" {
        foreach ($sid in 's2', 's3', 's4') { Set-Content -LiteralPath "$script:shownDir/$sid.jsonl" 'log' }
        foreach ($i in 1..4) { (Get-Item -LiteralPath "$script:shownDir/s$i.jsonl").LastWriteTime = (Get-Date).AddMinutes(-$i) }
        $entry = [pscustomobject]@{ planFile = 'C:/plans/p.md'; cwd = 'C:/de'; sessionIds = @('s1', 's2', 's3', 's4'); harness = 'mytool' }
        Mock Get-SessionRecord { $null }

        $shown = @(getShownSessions $entry @{ StepHeadings = @('Step 1: x'); StateChanged = $null })

        @($shown.info.sid) | Should -Be @('s1', 's2', 's3')
        $script:infoReads  | Should -Be 3
    }

    It "serves the idle tick's refresh of a touched plan from the cache" {
        $plan = "$script:shownDir/plan.md"
        Set-Content -LiteralPath $plan @('# plan', '', '## Step 1: x')
        $db = [System.Collections.Generic.List[object]]::new()
        $db.Add([pscustomobject]@{ planFile = $plan; cwd = 'C:/de'; sessionIds = @('s1'); harness = 'mytool' })
        Mock Get-SessionRecord { $null }
        Mock Get-SessionRecords { @{} }
        Mock tryInvokeAgentModelList { $null }
        attachEntryInfo $db
        $null = refreshIfChanged $db   # records the plan's mtime

        (Get-Item -LiteralPath $plan).LastWriteTime = (Get-Date).AddMinutes(1)
        refreshIfChanged $db | Should -BeTrue

        $db[0].enterRow.widget | Should -Not -BeNullOrEmpty
        $script:infoReads      | Should -Be 1
    }
}

Describe "getSessionModel" {
    It "asks the harness's adapter, with the session's log path" {
        Mock getHarnessDescriptor { @{ name = 'mytool'; sessionModel = { param($path) "model of $path" } } }

        getSessionModel 'mytool' ([pscustomobject]@{ sid = 'x'; path = 'C:/logs/x.jsonl' }) | Should -Be 'model of C:/logs/x.jsonl'
    }

    It "is unknown for a session with no log path" {
        Mock getHarnessDescriptor { @{ name = 'mytool'; sessionModel = { param($path) 'should not be asked' } } }

        getSessionModel 'mytool' ([pscustomobject]@{ sid = 'x' }) | Should -BeNullOrEmpty
    }

    It "is unknown for a harness with no adapter" {
        Mock getHarnessDescriptor { @{ name = 'storeless' } }

        getSessionModel 'storeless' ([pscustomobject]@{ sid = 'x'; path = 'C:/logs/x.jsonl' }) | Should -BeNullOrEmpty
    }
}

Describe "registerProject" {
    BeforeEach {
        Mock saveDb { }
        Mock Write-Host { }
        Mock Read-Host { "" }
    }

    It "does nothing when no orphans" {
        $db    = [System.Collections.Generic.List[object]]::new()
        $entry = [pscustomobject]@{planFile = "C:/plans/foo.md"; state = "discussing"; cwd = "C:/de"; sessionIds = @()}
        $db.Add($entry)
        $orphans = [System.Collections.Generic.List[string]]::new()
        $live    = [System.Collections.Generic.HashSet[string]]::new()

        registerProject $db $orphans $live

        @($entry.sessionIds) | Should -HaveCount 0
        Should -Invoke saveDb -Times 0
    }

    It "shows no-plans message when db is empty and no plans dir configured" {
        $db      = [System.Collections.Generic.List[object]]::new()
        $orphans = [System.Collections.Generic.List[string]]::new()
        $orphans.Add("sid-x")
        $live    = [System.Collections.Generic.HashSet[string]]::new()
        Mock getPlansDir { return $null }
        Mock pickFromList { return 0 }   # picks session; plan list will be empty

        registerProject $db $orphans $live

        Should -Invoke saveDb -Times 0
    }

    It "links session to plan, updates live set, removes from orphans" {
        $db    = [System.Collections.Generic.List[object]]::new()
        $entry = [pscustomobject]@{planFile = "C:/plans/foo.md"; state = "discussing"; cwd = "C:/de"; sessionIds = @()}
        $db.Add($entry)
        $orphans = [System.Collections.Generic.List[string]]::new()
        $orphans.Add("new-sid")
        $live    = [System.Collections.Generic.HashSet[string]]::new()
        Mock pickFromList { return 0 }

        registerProject $db $orphans $live

        $entry.sessionIds      | Should -Contain "new-sid"
        $live                  | Should -Contain "new-sid"
        $orphans               | Should -Not -Contain "new-sid"
        Should -Invoke saveDb -Times 1
    }

    It "creates db entry and links session for untracked plan" {
        $plansDir = "TestDrive:\plans-register"
        $null = New-Item -ItemType Directory $plansDir
        Set-Content "$plansDir\new-plan.md" '# new plan'
        $db      = [System.Collections.Generic.List[object]]::new()
        $orphans = [System.Collections.Generic.List[string]]::new()
        $orphans.Add("new-sid")
        $live    = [System.Collections.Generic.HashSet[string]]::new()
        Mock getPlansDir { return (Resolve-Path "TestDrive:\plans-register").Path }
        Mock pickFromList { return 0 }

        registerProject $db $orphans $live

        $db.Count            | Should -Be 1
        $db[0].sessionIds    | Should -Contain "new-sid"
        $live                | Should -Contain "new-sid"
        $orphans             | Should -Not -Contain "new-sid"
        Should -Invoke saveDb -Times 1
    }

    It "does not duplicate session already in entry" {
        $db    = [System.Collections.Generic.List[object]]::new()
        $entry = [pscustomobject]@{planFile = "C:/plans/foo.md"; state = "discussing"; cwd = "C:/de"; sessionIds = @("new-sid")}
        $db.Add($entry)
        $orphans = [System.Collections.Generic.List[string]]::new()
        $orphans.Add("new-sid")
        $live    = [System.Collections.Generic.HashSet[string]]::new()
        Mock pickFromList { return 0 }

        registerProject $db $orphans $live

        @($entry.sessionIds) | Should -HaveCount 1
    }

    It "does nothing when user cancels session pick" {
        $db    = [System.Collections.Generic.List[object]]::new()
        $entry = [pscustomobject]@{planFile = "C:/plans/foo.md"; state = "discussing"; cwd = "C:/de"; sessionIds = @()}
        $db.Add($entry)
        $orphans = [System.Collections.Generic.List[string]]::new()
        $orphans.Add("new-sid")
        $live    = [System.Collections.Generic.HashSet[string]]::new()
        Mock pickFromList { return $null }

        registerProject $db $orphans $live

        @($entry.sessionIds) | Should -HaveCount 0
        Should -Invoke saveDb -Times 0
    }

    It "does nothing when user cancels plan pick" {
        $db    = [System.Collections.Generic.List[object]]::new()
        $entry = [pscustomobject]@{planFile = "C:/plans/foo.md"; state = "discussing"; cwd = "C:/de"; sessionIds = @()}
        $db.Add($entry)
        $orphans = [System.Collections.Generic.List[string]]::new()
        $orphans.Add("new-sid")
        $live    = [System.Collections.Generic.HashSet[string]]::new()
        $script:pickCallCount = 0
        Mock pickFromList { if ($script:pickCallCount++ -eq 0) { return 0 } else { return $null } }

        registerProject $db $orphans $live

        @($entry.sessionIds) | Should -HaveCount 0
        Should -Invoke saveDb -Times 0
    }

    It "uses default harness when no sessionHarness map is given" {
        Mock getDefaultHarness { return 'customtool' }

        $db    = [System.Collections.Generic.List[object]]::new()
        $entry = [pscustomobject]@{planFile = "C:/plans/foo.md"; cwd = "C:/de"; sessionIds = @()}
        $db.Add($entry)
        $orphans = [System.Collections.Generic.List[string]]::new()
        $orphans.Add("new-sid")
        $live = [System.Collections.Generic.HashSet[string]]::new()
        Mock pickFromList { return 0 }

        registerProject $db $orphans $live

        $entry.harness | Should -Be 'customtool'
    }

    It "stamps harness from the sessionHarness map onto an already-tracked entry" {
        $db    = [System.Collections.Generic.List[object]]::new()
        $entry = [pscustomobject]@{planFile = "C:/plans/foo.md"; cwd = "C:/de"; sessionIds = @(); harness = 'claude'}
        $db.Add($entry)
        $orphans = [System.Collections.Generic.List[string]]::new()
        $orphans.Add("copilot-sid")
        $live = [System.Collections.Generic.HashSet[string]]::new()
        Mock pickFromList { return 0 }

        registerProject $db $orphans $live @{ 'copilot-sid' = 'copilot' }

        $entry.harness | Should -Be 'copilot'
    }

    It "stamps harness from the sessionHarness map onto a newly created entry" {
        $plansDir = "TestDrive:\plans-register-harness"
        $null = New-Item -ItemType Directory $plansDir
        Set-Content "$plansDir\new-plan.md" '# new plan'
        $db      = [System.Collections.Generic.List[object]]::new()
        $orphans = [System.Collections.Generic.List[string]]::new()
        $orphans.Add("copilot-sid")
        $live = [System.Collections.Generic.HashSet[string]]::new()
        Mock getPlansDir { return (Resolve-Path "TestDrive:\plans-register-harness").Path }
        Mock pickFromList { return 0 }

        registerProject $db $orphans $live @{ 'copilot-sid' = 'copilot' }

        $db[0].harness | Should -Be 'copilot'
    }
}

Describe "getAvailablePlanFiles" {
    BeforeAll {
        $script:plansDir = (New-Item -ItemType Directory "TestDrive:\plans-avail").FullName
        $null = New-Item -ItemType Directory "$script:plansDir/done"
        $null = New-Item -ItemType Directory "$script:plansDir/sub"
        $null = New-Item -ItemType Directory "$script:plansDir/sub/done"
        Set-Content "$script:plansDir/active.md"             ""
        Set-Content "$script:plansDir/sub/nested.md"         ""
        Set-Content "$script:plansDir/done/archived.md"      ""
        Set-Content "$script:plansDir/foo_done.md"           ""
        Set-Content "$script:plansDir/sub/done/deep.md"      ""
        Set-Content "$script:plansDir/sub/bar_done.md"       ""
        Set-Content "$script:plansDir/foo_ref.md"            ""
        Set-Content "$script:plansDir/foo_background.md"     ""
        Set-Content "$script:plansDir/sub/baz_background.md" ""
    }

    It "returns top-level and nested .md files" {
        $result = getAvailablePlanFiles $script:plansDir
        $names = $result | ForEach-Object { Split-Path $_ -Leaf }
        $names | Should -Contain 'active.md'
        $names | Should -Contain 'nested.md'
    }

    It "excludes files under a done/ folder" {
        $result = getAvailablePlanFiles $script:plansDir
        $names = $result | ForEach-Object { Split-Path $_ -Leaf }
        $names | Should -Not -Contain 'archived.md'
        $names | Should -Not -Contain 'deep.md'
    }

    It "excludes files whose name ends with _done" {
        $result = getAvailablePlanFiles $script:plansDir
        $names = $result | ForEach-Object { Split-Path $_ -Leaf }
        $names | Should -Not -Contain 'foo_done.md'
        $names | Should -Not -Contain 'bar_done.md'
    }

    It "excludes companion files (_ref / _background)" {
        $result = getAvailablePlanFiles $script:plansDir
        $names = $result | ForEach-Object { Split-Path $_ -Leaf }
        $names | Should -Not -Contain 'foo_ref.md'
        $names | Should -Not -Contain 'foo_background.md'
        $names | Should -Not -Contain 'baz_background.md'
    }

    It "returns full path strings rather than FileInfo objects" {
        $result = getAvailablePlanFiles $script:plansDir
        $result | ForEach-Object { $_ | Should -BeOfType [string] }
    }
}

Describe "getOrphanedCompanions" {
    BeforeAll {
        $script:orphanDir = (New-Item -ItemType Directory "TestDrive:\plans-orphan").FullName
        $null = New-Item -ItemType Directory "$script:orphanDir/done/2026-Q3"
        $null = New-Item -ItemType Directory "$script:orphanDir/later"
        Set-Content "$script:orphanDir/ended_background.md"              ""   # its plan file is gone
        Set-Content "$script:orphanDir/live.md"                          ""
        Set-Content "$script:orphanDir/live_background.md"               ""
        Set-Content "$script:orphanDir/ended_ref.md"                     ""
        Set-Content "$script:orphanDir/ended_evidence.md"                ""
        Set-Content "$script:orphanDir/closed_done.md"                   ""
        Set-Content "$script:orphanDir/done/2026-Q3/moved_background.md"  ""
        Set-Content "$script:orphanDir/done/2026-Q3/moved_done.md"        ""
        Set-Content "$script:orphanDir/later/deferred.md"                 ""
        Set-Content "$script:orphanDir/later/deferred_background.md"      ""
    }

    It "names a companion whose plan file is gone" {
        $names = @(getOrphanedCompanions $script:orphanDir | ForEach-Object { Split-Path $_ -Leaf })

        $names | Should -Contain 'ended_background.md'
    }

    It "covers the _ref and _evidence suffixes too" {
        $names = @(getOrphanedCompanions $script:orphanDir | ForEach-Object { Split-Path $_ -Leaf })

        $names | Should -Contain 'ended_ref.md'
        $names | Should -Contain 'ended_evidence.md'
    }

    It "leaves a companion sitting beside its plan file alone, in any directory" {
        $names = @(getOrphanedCompanions $script:orphanDir | ForEach-Object { Split-Path $_ -Leaf })

        $names | Should -Not -Contain 'live_background.md'
        $names | Should -Not -Contain 'deferred_background.md'
    }

    It "leaves a companion under done/ alone — that is where an ended plan's companions belong" {
        $names = @(getOrphanedCompanions $script:orphanDir | ForEach-Object { Split-Path $_ -Leaf })

        $names | Should -Not -Contain 'moved_background.md'
    }

    It "names only companion files, not plans or _done files" {
        $names = @(getOrphanedCompanions $script:orphanDir | ForEach-Object { Split-Path $_ -Leaf })

        $names | Should -Not -Contain 'closed_done.md'
        $names | Should -Not -Contain 'live.md'
    }

    It "returns full path strings rather than FileInfo objects" {
        @(getOrphanedCompanions $script:orphanDir) | ForEach-Object { $_ | Should -BeOfType [string] }
    }

    It "returns nothing for a plans dir that doesn't exist" {
        @(getOrphanedCompanions "$script:orphanDir/nope") | Should -BeNullOrEmpty
    }
}

Describe "getPlanTitle" {
    It "returns title from first heading" {
        Set-Content "TestDrive:\title1.md" "# My Plan Title"
        getPlanTitle (Get-Item "TestDrive:\title1.md").FullName | Should -Be 'My Plan Title'
    }

    It "returns empty string when no heading" {
        Set-Content "TestDrive:\title2.md" "some text"
        getPlanTitle (Get-Item "TestDrive:\title2.md").FullName | Should -Be ''
    }

    It "finds heading not on the first line" {
        Set-Content "TestDrive:\title3.md" @("preamble", "more text", "# Late Heading")
        getPlanTitle (Get-Item "TestDrive:\title3.md").FullName | Should -Be 'Late Heading'
    }

    It "ignores ## subheadings before the first # heading" {
        Set-Content "TestDrive:\title4.md" @("## Sub", "# Real Title")
        getPlanTitle (Get-Item "TestDrive:\title4.md").FullName | Should -Be 'Real Title'
    }

    It "skips a frontmatter block and finds the heading after it" {
        Set-Content "TestDrive:\title5.md" @("---", "current-step:", "  state: ready-to-plan", "---", "# Real Title")
        getPlanTitle (Get-Item "TestDrive:\title5.md").FullName | Should -Be 'Real Title'
    }

    It "finds the heading even when a long frontmatter block pushes it past line 10" {
        $fm = @('---') + (1..10 | ForEach-Object { "refined-entry-${_}: true" }) + @('---', '# Late Real Title')
        Set-Content "TestDrive:\title6.md" $fm
        getPlanTitle (Get-Item "TestDrive:\title6.md").FullName | Should -Be 'Late Real Title'
    }
}

Describe "openUntracked" {
    BeforeAll {
        $script:untrackedRoot = ((New-Item -ItemType Directory "TestDrive:\plans-untracked").FullName -replace '\\', '/').TrimEnd('/')

        function newUntrackedPlan([string] $name, [string] $state) {
            $path = "$script:untrackedRoot/$name.md"
            Set-Content $path @("# $name", "", "## Step 1: first")
            if ($state) { $null = Set-PlanState -PlanFile $path -State $state }
            return $path
        }
    }

    BeforeEach {
        Mock saveDb { }
        Mock Write-Host { }
        Mock Read-Host { "" }
        Mock clearConsole { }
        Mock getPlansDir { return $script:untrackedRoot }
        Mock Get-SessionRecords { @{} }
        Mock getDefaultHarness { return 'claude' }
        Mock getSessionInfos { @() }
        Mock pickFromList { return 0 }
        $script:launched = $null
        Mock launchCl { $script:launched = @{harness = $harness; cwd = $cwd; planFile = $planFile; rest = @($args)}; return 0 }
    }

    It "returns false when no plans directory configured" {
        $db = [System.Collections.Generic.List[object]]::new()
        Mock getPlansDir { return $null }

        $result = openUntracked $db

        $result | Should -BeFalse
        Should -Invoke launchCl -Times 0
    }

    It "returns false when no untracked plans remain" {
        $plan  = newUntrackedPlan 'only' $null
        Mock getAvailablePlanFiles { return @($plan) }
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add([pscustomobject]@{planFile = $plan; cwd = "C:/de"; sessionIds = @()})

        $result = openUntracked $db

        $result | Should -BeFalse
        Should -Invoke launchCl -Times 0
    }

    It "returns false when user cancels plan selection" {
        Mock getAvailablePlanFiles { return @(newUntrackedPlan 'cancel' $null) }
        $db = [System.Collections.Generic.List[object]]::new()
        Mock pickFromList { return $null }

        $result = openUntracked $db

        $result | Should -BeFalse
        Should -Invoke launchCl -Times 0
    }

    It "does not prompt for an initial state" {
        Mock getAvailablePlanFiles { return @(newUntrackedPlan 'noprompt' $null) }
        Mock readStateKey { throw 'state prompt should be gone' }
        $db = [System.Collections.Generic.List[object]]::new()

        { openUntracked $db } | Should -Not -Throw
    }

    It "adds a stateless entry and dispatches a frontmatterless plan as ready-to-refine" {
        $plan = newUntrackedPlan 'fresh' $null
        Mock getAvailablePlanFiles { return @($plan) }
        $db = [System.Collections.Generic.List[object]]::new()

        $result = openUntracked $db

        $result         | Should -BeTrue
        $db.Count       | Should -Be 1
        $db[0].planFile | Should -Be $plan
        $db[0].harness  | Should -Be 'claude'
        $script:launched.rest     | Should -Contain "Please refine the next step in $plan"
        Should -Invoke saveDb -Times 1
    }

    It "dispatches a ready-to-implement plan with the do-next-step prompt" {
        $plan = newUntrackedPlan 'rti' 'ready-to-implement'
        Mock getAvailablePlanFiles { return @($plan) }
        $db = [System.Collections.Generic.List[object]]::new()

        $result = openUntracked $db

        $result | Should -BeTrue
        $script:launched.rest     | Should -Contain "Please do the next step in $plan"
    }

    It "returns true even when cl fails (TUI refreshes)" {
        Mock getAvailablePlanFiles { return @(newUntrackedPlan 'clfail' $null) }
        Mock launchCl { return 1 }
        $db = [System.Collections.Generic.List[object]]::new()

        $result = openUntracked $db

        $result | Should -BeTrue
    }
    It "offers the sessions whose record names the opened plan" {
        $plan = newUntrackedPlan 'recorded' 'ready-to-implement'
        Mock getAvailablePlanFiles { return @($plan) }
        Mock Get-SessionRecords { @{ 'rec-1' = @{ planFile = $plan; harness = 'claude' } } }
        Mock getSessionInfos { param($sessionIds) @($sessionIds | ForEach-Object { [pscustomobject]@{ sid = $_; lastActive = Get-Date; summary = 's' } }) }
        Mock getSessionModel { $null }
        Mock tryInvokeAgentModelList { $null }
        $script:offered = $null
        Mock pickFromList { $script:offered = @($items); return 0 }
        $db = [System.Collections.Generic.List[object]]::new()

        $null = openUntracked $db

        @($script:offered | Where-Object { $_.kind -eq 'session' }).info.sid | Should -Be 'rec-1'
    }
}

Describe "changeState" {
    BeforeAll {
        $script:statePlansRoot = ((New-Item -ItemType Directory "TestDrive:\plans-state").FullName -replace '\\', '/').TrimEnd('/')

        function newStatePlan([string] $name, [string] $state) {
            $path = "$script:statePlansRoot/$name.md"
            Set-Content $path @("# $name", "", "## Step 1: first")
            if ($state) { $null = Set-PlanState -PlanFile $path -State $state }
            return $path
        }
    }

    BeforeEach {
        Mock saveDb { }
        Mock Write-Host { }
        Mock clearConsole { }
    }

    It "writes the picked state to the plan file, not the db" -TestCases @(
        @{ Key = 'P'; Expected = 'ready-to-refine';      Initial = 'ready-for-user-review' }
        @{ Key = 'C'; Expected = 'ready-to-implement';    Initial = 'ready-to-refine' }
        @{ Key = 'R'; Expected = 'ready-for-user-review'; Initial = 'ready-to-refine' }
    ) {
        param($Key, $Expected, $Initial)
        $plan  = newStatePlan "key-$Key" $Initial
        $entry = [pscustomobject]@{planFile = $plan; cwd = "C:/de"; sessionIds = @(); state = $Initial}
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add($entry)
        $script:pickKey = $Key
        Mock readStateKey { return [pscustomobject]@{Key = $script:pickKey} }

        changeState $db $entry

        (Get-PlanState -PlanFile $plan).State | Should -Be $Expected
        $entry.state                          | Should -Be $Expected
        Should -Invoke saveDb -Times 0
    }

    It "leaves the plan file unchanged on an unrecognized key" {
        $plan  = newStatePlan 'esc' 'ready-to-refine'
        $entry = [pscustomobject]@{planFile = $plan; cwd = "C:/de"; sessionIds = @(); state = 'ready-to-refine'}
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add($entry)
        Mock readStateKey { return [pscustomobject]@{Key = 'Escape'} }

        changeState $db $entry

        (Get-PlanState -PlanFile $plan).State | Should -Be 'ready-to-refine'
        Should -Invoke saveDb -Times 0
    }

    It "I and K are now inert (reused/retired keys from the old code-complete/checkpointed mapping)" -TestCases @(
        @{ Key = 'I' }
        @{ Key = 'K' }
    ) {
        param($Key)
        $plan  = newStatePlan "inert-$Key" 'ready-to-refine'
        $entry = [pscustomobject]@{planFile = $plan; cwd = "C:/de"; sessionIds = @(); state = 'ready-to-refine'}
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add($entry)
        Mock readStateKey { return [pscustomobject]@{Key = $Key} }

        changeState $db $entry

        (Get-PlanState -PlanFile $plan).State | Should -Be 'ready-to-refine'
        Should -Invoke saveDb -Times 0
    }
}

Describe "getHarnessPickerOptions" {
    BeforeEach { resetLauncherMemos }
    AfterAll { resetLauncherMemos }
    It "includes a selected built-in at its key" {
        Mock Get-AgentHarnessContributions { harnessLayers @('claude') }

        (getHarnessPickerOptions)['C'] | Should -Be 'claude'
    }

    It "excludes an unselected built-in even though prat knows its properties" {
        Mock Get-AgentHarnessContributions { harnessLayers @('claude') }

        (getHarnessPickerOptions).Contains('3') | Should -BeFalse
    }

    It "includes a custom harness at its own pickerKey" {
        Mock Get-AgentHarnessContributions { harnessLayers @('customtool') @{ customtool = @{ pickerKey = 'X' } } }

        (getHarnessPickerOptions)['X'] | Should -Be 'customtool'
    }

    It "excludes a custom harness with no pickerKey" {
        Mock Get-AgentHarnessContributions { harnessLayers @('claude', 'customtool') }

        @((getHarnessPickerOptions).Keys) | Should -Be @('C')
    }
}

Describe "changeHarness" {
    AfterAll { resetLauncherMemos }
    BeforeEach {
        resetLauncherMemos
        Mock saveDb { }
        Mock Write-Host { }
        Mock clearConsole { }
        Mock Get-AgentHarnessContributions { harnessLayers @('claude', 'customtool') @{ customtool = @{ pickerKey = 'X' } } }
    }

    It "writes the picked harness to the db entry" -TestCases @(
        @{ Key = 'C'; Expected = 'claude';     Initial = 'customtool' }
        @{ Key = 'X'; Expected = 'customtool'; Initial = 'claude' }
    ) {
        param($Key, $Expected, $Initial)
        $entry = [pscustomobject]@{planFile = "C:/plans/foo.md"; cwd = "C:/de"; sessionIds = @(); harness = $Initial}
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add($entry)
        Mock readStateKey { return [pscustomobject]@{Key = $Key} }

        changeHarness $db $entry

        $entry.harness | Should -Be $Expected
        Should -Invoke saveDb -Times 1
    }

    It "leaves the harness unchanged and does not save on an unrecognized key" {
        $entry = [pscustomobject]@{planFile = "C:/plans/foo.md"; cwd = "C:/de"; sessionIds = @(); harness = 'claude'}
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add($entry)
        Mock readStateKey { return [pscustomobject]@{Key = 'Escape'} }

        changeHarness $db $entry

        $entry.harness | Should -Be 'claude'
        Should -Invoke saveDb -Times 0
    }

    It "does not save when the picked harness matches the current one" {
        $entry = [pscustomobject]@{planFile = "C:/plans/foo.md"; cwd = "C:/de"; sessionIds = @(); harness = 'claude'}
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add($entry)
        Mock readStateKey { return [pscustomobject]@{Key = 'C'} }

        changeHarness $db $entry

        Should -Invoke saveDb -Times 0
    }
}

Describe "changeWorkflow" {
    BeforeAll {
        $script:workflowPlansRoot = ((New-Item -ItemType Directory "TestDrive:\plans-workflow").FullName -replace '\\', '/').TrimEnd('/')

        function newWorkflowPlan([string] $name) {
            $path = "$script:workflowPlansRoot/$name.md"
            Set-Content $path @("# $name", "", "## Step 1: first")
            return $path
        }
    }

    BeforeEach {
        Mock saveDb { }
        Mock Write-Host { }
        Mock clearConsole { }
    }

    It "writes the picked workflow" -TestCases @(
        @{ Key = 'T'; Expected = 'tick-tock' }
        @{ Key = 'S'; Expected = 'step-review' }
    ) {
        param($Key, $Expected)
        $plan  = newWorkflowPlan "key-$Key"
        $entry = [pscustomobject]@{planFile = $plan; cwd = 'C:/de'; sessionIds = @()}
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add($entry)
        Mock readStateKey { return [pscustomobject]@{Key = $Key} }

        changeWorkflow $db $entry

        (Get-PlanState -PlanFile $plan).Workflow | Should -Be $Expected
    }

    It "picking branch-review also prompts for and writes the commit grant" {
        $plan  = newWorkflowPlan 'branch-review'
        $entry = [pscustomobject]@{planFile = $plan; cwd = 'C:/de'; sessionIds = @()}
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add($entry)
        Mock readStateKey { return [pscustomobject]@{Key = 'B'} }
        Mock getRepoBranch { 'myBranch' }
        Mock Read-Host { param($Prompt) if ($Prompt -match 'Branch') { '' } else { 'de, prat' } }

        changeWorkflow $db $entry

        $result = Get-PlanState -PlanFile $plan
        $result.Workflow        | Should -Be 'branch-review'
        $result.CommitBranch    | Should -Be 'myBranch'
        @($result.CommitRepos)  | Should -Be @('de', 'prat')
    }

    It "does not prompt for a grant when picking tick-tock or step-review" {
        $plan  = newWorkflowPlan 'no-grant-prompt'
        $entry = [pscustomobject]@{planFile = $plan; cwd = 'C:/de'; sessionIds = @()}
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add($entry)
        Mock readStateKey { return [pscustomobject]@{Key = 'T'} }
        Mock Read-Host { throw 'should not prompt' }

        changeWorkflow $db $entry

        (Get-PlanState -PlanFile $plan).CommitBranch | Should -BeNullOrEmpty
    }

    It "[G] prompts for and writes the commit grant, leaving the workflow alone" {
        # A tick-tock plan's cwd is usually a role folder, with no branch to default to: the user types it.
        $plan  = newWorkflowPlan 'grant-only'
        $null  = Set-PlanState -PlanFile $plan -Workflow 'tick-tock'
        $entry = [pscustomobject]@{planFile = $plan; cwd = 'C:/myrole'; sessionIds = @()}
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add($entry)
        Mock readStateKey { return [pscustomobject]@{Key = 'G'} }
        Mock getRepoBranch { $null }
        Mock Read-Host { param($Prompt) if ($Prompt -match 'Branch') { 'main' } else { 'de, prefs, prat' } }

        changeWorkflow $db $entry

        $result = Get-PlanState -PlanFile $plan
        $result.Workflow        | Should -Be 'tick-tock'
        $result.CommitBranch    | Should -Be 'main'
        @($result.CommitRepos)  | Should -Be @('de', 'prefs', 'prat')
    }

    It "leaves the plan unchanged on an unrecognized key" {
        $plan  = newWorkflowPlan 'esc'
        $entry = [pscustomobject]@{planFile = $plan; cwd = 'C:/de'; sessionIds = @()}
        $db    = [System.Collections.Generic.List[object]]::new()
        $db.Add($entry)
        Mock readStateKey { return [pscustomobject]@{Key = 'Escape'} }

        changeWorkflow $db $entry

        (Get-PlanState -PlanFile $plan).Workflow | Should -BeNullOrEmpty
    }
}

Describe "setCommitGrant" {
    BeforeAll {
        $script:grantPlansRoot = ((New-Item -ItemType Directory "TestDrive:\plans-grant").FullName -replace '\\', '/').TrimEnd('/')

        function newGrantPlan([string] $name) {
            $path = "$script:grantPlansRoot/$name.md"
            Set-Content $path @("# $name")
            return $path
        }
    }

    It "defaults the branch to what cwd has checked out; Enter accepts it" {
        $plan = newGrantPlan 'default-branch'
        Mock getRepoBranch { 'inferredBranch' }
        Mock Read-Host { param($Prompt) if ($Prompt -match 'Branch') { '' } else { 'de' } }

        setCommitGrant $plan 'C:/somerepo'

        $result = Get-PlanState -PlanFile $plan
        $result.CommitBranch   | Should -Be 'inferredBranch'
        @($result.CommitRepos) | Should -Be @('de')
    }

    It "a typed branch overrides the inferred default" {
        $plan = newGrantPlan 'override-branch'
        Mock getRepoBranch { 'inferredBranch' }
        Mock Read-Host { param($Prompt) if ($Prompt -match 'Branch') { 'myOwnBranch' } else { '' } }

        setCommitGrant $plan 'C:/somerepo'

        (Get-PlanState -PlanFile $plan).CommitBranch | Should -Be 'myOwnBranch'
    }

    It "splits and trims a comma-separated repo list" {
        $plan = newGrantPlan 'repos'
        Mock getRepoBranch { 'b' }
        Mock Read-Host { param($Prompt) if ($Prompt -match 'Branch') { '' } else { ' de ,prat ,  ~/other ' } }

        setCommitGrant $plan 'C:/somerepo'

        @((Get-PlanState -PlanFile $plan).CommitRepos) | Should -Be @('de', 'prat', '~/other')
    }

    It "writes nothing when there's no default branch and none typed" {
        $plan = newGrantPlan 'no-branch'
        Mock getRepoBranch { $null }
        Mock Read-Host { '' }

        setCommitGrant $plan 'C:/somerepo'

        (Get-PlanState -PlanFile $plan).CommitBranch | Should -BeNullOrEmpty
    }

    It "infers no default branch when cwd is empty" {
        $plan = newGrantPlan 'no-cwd'
        Mock getRepoBranch { throw 'should not be called with no cwd' }
        Mock Read-Host { param($Prompt) if ($Prompt -match 'Branch') { 'typedBranch' } else { '' } }

        setCommitGrant $plan ''

        (Get-PlanState -PlanFile $plan).CommitBranch | Should -Be 'typedBranch'
    }
}

Describe "getErrorLogPath" {
    It "points at a file under prat/auto/context" {
        getErrorLogPath | Should -Match 'prat[/\\]auto[/\\]context[/\\]launch-plan-errors\.log$'
    }
}

Describe "getNewErrorRecords" {
    It "returns an empty array when the error count hasn't changed" {
        $Error.Clear()
        try { throw 'seed' } catch { }

        @(getNewErrorRecords $Error.Count) | Should -HaveCount 0
    }

    It "returns records added since the prior count, oldest first" {
        $Error.Clear()
        try { throw 'seed' } catch { }
        $priorCount = $Error.Count
        try { throw 'second' } catch { }
        try { throw 'third' } catch { }

        $result = getNewErrorRecords $priorCount

        $result.Count                    | Should -Be 2
        $result[0].Exception.Message     | Should -Be 'second'
        $result[1].Exception.Message     | Should -Be 'third'
    }
}

Describe "formatErrorRecord" {
    It "includes the error message" {
        $Error.Clear()
        try { throw 'boom' } catch { }

        formatErrorRecord $Error[0] | Should -Match 'boom'
    }

    It "handles a record with no script stack trace" {
        $exception  = New-Object System.Exception('boom-no-stack')
        $errorRecord = New-Object System.Management.Automation.ErrorRecord(
            $exception, 'id', [System.Management.Automation.ErrorCategory]::NotSpecified, $null)

        formatErrorRecord $errorRecord | Should -Match 'boom-no-stack'
    }
}

Describe "appendErrorLog" {
    It "does nothing when there are no records" {
        $path = "TestDrive:\errlog-empty.log"

        appendErrorLog @() $path

        Test-Path $path | Should -BeFalse
    }

    It "creates parent directories and writes the formatted record" {
        $path = "TestDrive:/errlog-sub/nested/errors.log"
        $Error.Clear()
        try { throw 'boom' } catch { }

        appendErrorLog @($Error[0]) $path

        Test-Path $path | Should -BeTrue
        (Get-Content $path -Raw) | Should -Match 'boom'
    }

    It "appends to an existing file rather than overwriting it" {
        $path = "TestDrive:\errlog-append.log"
        Set-Content $path 'existing line'
        $Error.Clear()
        try { throw 'boom2' } catch { }

        appendErrorLog @($Error[0]) $path

        $content = Get-Content $path -Raw
        $content | Should -Match 'existing line'
        $content | Should -Match 'boom2'
    }
}
