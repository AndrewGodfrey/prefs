BeforeAll {
    Import-Module "$home/prat/lib/PratBase/PratBase.psd1" -Force
    . "$PSScriptRoot/sessionWorkstream.ps1"
    $script:sid = '0123abcd-4567-89ef-0123-456789abcdef'
}

Describe "sessionWorkstream" {
    Context "Set-SessionFocus" {
        It "writes the workstream id to the session's .json record" {
            $dir = "TestDrive:\set-write"
            Set-SessionFocus -WorkstreamId 'myproj-123' -SessionId $script:sid -WorkstreamDir $dir

            (Get-Content "$dir\$($script:sid).json" -Raw | ConvertFrom-Json).workstreamId | Should -Be 'myproj-123'
        }

        It "records a relative plan as its absolute path" {
            $dir = "TestDrive:\focus-plan"
            New-Item -ItemType Directory "TestDrive:\plans" | Out-Null
            Set-Content "TestDrive:\plans\p.md" '# p'
            Push-Location "TestDrive:\plans"
            try {
                Set-SessionFocus -PlanFile 'p.md' -SessionId $script:sid -WorkstreamDir $dir
            } finally { Pop-Location }

            $expected = [IO.Path]::GetFullPath((Resolve-Path "TestDrive:\plans\p.md").ProviderPath) -replace '\\', '/'
            Get-SessionPlanFile -SessionId $script:sid -WorkstreamDir $dir | Should -Be $expected
        }

        It "refuses to change a held id, and -Replace overrides" {
            $dir = "TestDrive:\set-overwrite"
            Set-SessionFocus -WorkstreamId 'first' -SessionId $script:sid -WorkstreamDir $dir
            { Set-SessionFocus -WorkstreamId 'second' -SessionId $script:sid -WorkstreamDir $dir } | Should -Throw '*already*first*-Replace*'
            Set-SessionFocus -WorkstreamId 'second' -Replace -SessionId $script:sid -WorkstreamDir $dir

            Read-SessionWorkstreamId $script:sid $dir | Should -Be 'second'
        }

        It "clears the id when given an empty string with -Replace" {
            $dir = "TestDrive:\set-clear"
            Set-SessionFocus -WorkstreamId 'x' -SessionId $script:sid -WorkstreamDir $dir
            Set-SessionFocus -WorkstreamId '' -Replace -SessionId $script:sid -WorkstreamDir $dir

            Read-SessionWorkstreamId $script:sid $dir | Should -Be ''
            Test-Path "$dir\$($script:sid).json" | Should -BeFalse
        }

        It "replaces a legacy .txt with the .json record" {
            $dir = "TestDrive:\set-migrate"
            New-Item -ItemType Directory $dir | Out-Null
            Set-Content "$dir\$($script:sid).txt" 'old' -NoNewline
            Set-SessionFocus -WorkstreamId 'new' -Replace -SessionId $script:sid -WorkstreamDir $dir

            Test-Path "$dir\$($script:sid).txt" | Should -BeFalse
            Read-SessionWorkstreamId $script:sid $dir | Should -Be 'new'
        }

        It "throws when no session id is available" {
            { Set-SessionFocus -WorkstreamId 'x' -SessionId '' -WorkstreamDir "TestDrive:\set-nosid" } | Should -Throw '*session id*inside an agent session*'
        }

        It "defaults to the current agent session (Get-CurrentAgentSessionId)" {
            Mock Get-CurrentAgentSessionId { 'from-helper' }
            $dir = "TestDrive:\set-default"
            Set-SessionFocus -WorkstreamId 'myproj-2' -WorkstreamDir $dir

            Read-SessionWorkstreamId 'from-helper' $dir | Should -Be 'myproj-2'
        }

        It "rejects a session id that could escape the workstream dir" {
            { Set-SessionFocus -WorkstreamId 'x' -SessionId '..\evil' -WorkstreamDir "TestDrive:\set-evil" } | Should -Throw '*Invalid session id*'
            Test-Path "TestDrive:\evil.json" | Should -BeFalse
        }
        It "-ContinuedFrom copies the predecessor's workstream id, records the link, and prints nothing" {
            $dir = "TestDrive:\focus-continue"
            $pred = '8588fa14-b2b7-462c-a6dc-fa6374f2a48a'
            Set-SessionFocus -WorkstreamId 'ws' -SessionId $pred -WorkstreamDir $dir

            $out = Set-SessionFocus -ContinuedFrom '8588' -SessionId $script:sid -WorkstreamDir $dir

            $out | Should -BeNullOrEmpty
            $record = Get-Content "$dir\$($script:sid).json" -Raw | ConvertFrom-Json
            $record.workstreamId  | Should -Be 'ws'
            $record.continuedFrom | Should -Be $pred
        }

        It "-ContinuedFrom passes on the CLI's note when nothing was copied" {
            $dir = "TestDrive:\focus-continue-note"
            $out = Set-SessionFocus -ContinuedFrom '8588fa14-b2b7-462c-a6dc-fa6374f2a48a' -SessionId $script:sid -WorkstreamDir $dir

            "$out" | Should -BeLike '*8588fa14-b2b7-462c-a6dc-fa6374f2a48a*only the link*'
        }
    }

    Context "Read-SessionWorkstreamId" {
        It "returns the id written for the session" {
            $dir = "TestDrive:\read-basic"
            Set-SessionFocus -WorkstreamId 'myproj-123' -SessionId $script:sid -WorkstreamDir $dir

            Read-SessionWorkstreamId $script:sid $dir | Should -Be 'myproj-123'
        }

        It "reads a legacy .txt" {
            $dir = "TestDrive:\read-legacy"
            New-Item -ItemType Directory $dir | Out-Null
            Set-Content "$dir\$($script:sid).txt" 'myproj-old' -NoNewline

            Read-SessionWorkstreamId $script:sid $dir | Should -Be 'myproj-old'
        }

        It "returns empty when the session has no id" {
            Read-SessionWorkstreamId $script:sid "TestDrive:\read-none" | Should -Be ''
        }

        It "returns empty when the record holds no workstream id" {
            $dir = "TestDrive:\read-noid"
            New-Item -ItemType Directory $dir | Out-Null
            Set-Content "$dir\$($script:sid).json" '{"harness": "claude"}'

            Read-SessionWorkstreamId $script:sid $dir | Should -Be ''
        }

        It "returns empty for a malformed record: <content>" -ForEach @(
            @{ content = '{not json' }
            @{ content = '[1, 2]' }
            @{ content = '{"workstreamId": 7}' }
        ) {
            $dir = "TestDrive:\read-malformed-$([guid]::NewGuid())"
            New-Item -ItemType Directory $dir | Out-Null
            Set-Content "$dir\$($script:sid).json" $content

            Read-SessionWorkstreamId $script:sid $dir | Should -Be ''
        }

        It "returns empty when the session id is missing or invalid" {
            Read-SessionWorkstreamId $null "TestDrive:\read-none" | Should -Be ''
            Read-SessionWorkstreamId '..\x' "TestDrive:\read-none" | Should -Be ''
        }

        It "shows only the first line and strips control characters" {
            $dir = "TestDrive:\read-sanitize"
            Set-SessionFocus -WorkstreamId "a`e[31mb`tc`r`nsecond line" -SessionId $script:sid -WorkstreamDir $dir

            Read-SessionWorkstreamId $script:sid $dir | Should -Be 'a[31mbc'
        }

        It "truncates long ids" {
            $dir = "TestDrive:\read-truncate"
            Set-SessionFocus -WorkstreamId ('x' * 60) -SessionId $script:sid -WorkstreamDir $dir

            $out = Read-SessionWorkstreamId $script:sid $dir
            $out.Length | Should -Be 40
            $out | Should -Match '\.\.\.$'
        }
    }

    Context "Set-SessionRecord" {
        It "writes the given fields" {
            $dir = "TestDrive:\rec-write"
            Set-SessionRecord -PlanFile 'C:/plans/myplan.md' -Harness 'claude' -SessionId $script:sid -WorkstreamDir $dir

            $record = Get-Content "$dir\$($script:sid).json" -Raw | ConvertFrom-Json
            $record.planFile | Should -Be 'C:/plans/myplan.md'
            $record.harness  | Should -Be 'claude'
        }

        It "leaves fields it isn't given alone" {
            $dir = "TestDrive:\rec-partial"
            Set-SessionFocus -WorkstreamId 'myproj-1' -SessionId $script:sid -WorkstreamDir $dir
            Set-SessionRecord -PlanFile 'C:/plans/a.md' -SessionId $script:sid -WorkstreamDir $dir
            Set-SessionRecord -Harness 'pi' -SessionId $script:sid -WorkstreamDir $dir

            $record = Get-Content "$dir\$($script:sid).json" -Raw | ConvertFrom-Json
            $record.workstreamId | Should -Be 'myproj-1'
            $record.planFile     | Should -Be 'C:/plans/a.md'
            $record.harness      | Should -Be 'pi'
        }

        It "defaults to the current agent session" {
            Mock Get-CurrentAgentSessionId { 'from-helper' }
            $dir = "TestDrive:\rec-default"
            Set-SessionRecord -PlanFile 'C:/plans/b.md' -WorkstreamDir $dir

            Get-SessionPlanFile -SessionId 'from-helper' -WorkstreamDir $dir | Should -Be 'C:/plans/b.md'
        }

        It "throws when no session id is available" {
            { Set-SessionRecord -Harness 'x' -SessionId '' -WorkstreamDir "TestDrive:\rec-nosid" } | Should -Throw '*session id*'
        }

        It "throws when the CLI rejects the session id" {
            { Set-SessionRecord -Harness 'x' -SessionId '..\evil' -WorkstreamDir "TestDrive:\rec-evil" } | Should -Throw '*Invalid session id*'
        }
    }

    Context "Get-SessionPlanFile" {
        It "returns the plan the record names" {
            $dir = "TestDrive:\plan-record"
            Set-SessionRecord -PlanFile 'C:/plans/fromRecord.md' -SessionId $script:sid -WorkstreamDir $dir

            Get-SessionPlanFile -SessionId $script:sid -WorkstreamDir $dir | Should -Be 'C:/plans/fromRecord.md'
        }

        It "returns nothing when the record names no plan, whatever CL_PLAN_FILE says" {
            $dir = "TestDrive:\plan-noplan"
            Set-SessionRecord -Harness 'claude' -SessionId $script:sid -WorkstreamDir $dir
            $saved = Save-Env @('CL_PLAN_FILE')
            try {
                $env:CL_PLAN_FILE = 'C:/plans/fromEnv.md'
                Get-SessionPlanFile -SessionId $script:sid -WorkstreamDir $dir | Should -BeNullOrEmpty
            } finally { Restore-Env $saved }
        }

        It "returns nothing for a missing, malformed or invalid session: <case>" -ForEach @(
            @{ case = 'no session id'; sessionId = '';         content = $null }
            @{ case = 'invalid id';    sessionId = '..\x';     content = $null }
            @{ case = 'no record';     sessionId = 'norecord'; content = $null }
            @{ case = 'bad json';      sessionId = 'badjson';  content = '{not json' }
            @{ case = 'not a string';  sessionId = 'notstr';   content = '{"planFile": 7}' }
        ) {
            $dir = "TestDrive:\plan-none-$([guid]::NewGuid())"
            New-Item -ItemType Directory $dir | Out-Null
            if ($content) { Set-Content "$dir\$sessionId.json" $content }

            Get-SessionPlanFile -SessionId $sessionId -WorkstreamDir $dir | Should -BeNullOrEmpty
        }

        It "defaults to the current agent session" {
            Mock Get-CurrentAgentSessionId { 'from-helper' }
            $dir = "TestDrive:\plan-default"
            Set-SessionRecord -PlanFile 'C:/plans/c.md' -SessionId 'from-helper' -WorkstreamDir $dir

            Get-SessionPlanFile -WorkstreamDir $dir | Should -Be 'C:/plans/c.md'
        }
    }

    Context "Get-SessionWorkstreamDir" {
        It "is the dir sessionRecord.py writes to by default" {
            $cliDir = python "$PSScriptRoot/sessionRecord/sessionRecord.py" dir

            $cliDir | Should -Be (Get-SessionWorkstreamDir)
        }

        It "is an absolute path in this repo's auto dir, whichever script calls it" {
            Push-Location $env:TEMP
            try {
                $dir = & { Get-SessionWorkstreamDir }
            } finally { Pop-Location }

            [IO.Path]::IsPathFullyQualified($dir) | Should -BeTrue
            $dir | Should -Be ([IO.Path]::GetFullPath("$PSScriptRoot/../../auto/sessionWorkstreams"))
        }
    }

    Context "pathbin wrapper" {
        It "sets the id for the given session" {
            $dir = (New-Item -ItemType Directory "TestDrive:\wrapper").FullName
            & "$PSScriptRoot/../../pathbin/Set-SessionFocus.ps1" -WorkstreamId 'myproj-1' -SessionId $script:sid -WorkstreamDir $dir

            Read-SessionWorkstreamId $script:sid $dir | Should -Be 'myproj-1'
        }

        It "defaults to the current agent session" {
            Mock Get-CurrentAgentSessionId { 'from-helper' }
            $dir = (New-Item -ItemType Directory "TestDrive:\wrapper-default").FullName
            & "$PSScriptRoot/../../pathbin/Set-SessionFocus.ps1" -WorkstreamId 'myproj-3' -WorkstreamDir $dir

            Read-SessionWorkstreamId 'from-helper' $dir | Should -Be 'myproj-3'
        }

        It "passes -ContinuedFrom on" {
            $dir = (New-Item -ItemType Directory "TestDrive:\wrapper-continue").FullName
            $pred = '8588fa14-b2b7-462c-a6dc-fa6374f2a48a'
            & "$PSScriptRoot/../../pathbin/Set-SessionFocus.ps1" -ContinuedFrom $pred -SessionId $script:sid -WorkstreamDir $dir

            (Get-Content "$dir\$($script:sid).json" -Raw | ConvertFrom-Json).continuedFrom | Should -Be $pred
        }
        It "Set-SessionRecord and Get-SessionPlanFile round-trip a plan" {
            $dir = (New-Item -ItemType Directory "TestDrive:\wrapper-record").FullName
            & "$PSScriptRoot/../../pathbin/Set-SessionRecord.ps1" -PlanFile 'C:/plans/w.md' -SessionId $script:sid -WorkstreamDir $dir

            & "$PSScriptRoot/../../pathbin/Get-SessionPlanFile.ps1" -SessionId $script:sid -WorkstreamDir $dir | Should -Be 'C:/plans/w.md'
        }

        It "Set-SessionRecord defaults to the current agent session" {
            Mock Get-CurrentAgentSessionId { 'from-helper' }
            $dir = (New-Item -ItemType Directory "TestDrive:\wrapper-record-default").FullName
            & "$PSScriptRoot/../../pathbin/Set-SessionRecord.ps1" -Harness 'copilot' -WorkstreamDir $dir

            (Get-Content "$dir\from-helper.json" -Raw | ConvertFrom-Json).harness | Should -Be 'copilot'
        }
    }
}
