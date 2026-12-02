BeforeAll {
    . "$PSScriptRoot/claudeSessionLog.ps1"
    # TestDrive: is a PowerShell provider path, which .NET file APIs and external tools reject.
    $script:testRoot = ((Get-Item "TestDrive:\").FullName -replace '\\', '/').TrimEnd('/')
}

Describe "getClaudeSessionInfo" {
    BeforeAll {
        $script:projRoot = "$script:testRoot/cc-projects"
        $null = New-Item -ItemType Directory "$script:projRoot/proj-a" -Force
        $null = New-Item -ItemType Directory "$script:projRoot/proj-b" -Force
        Set-Content "$script:projRoot/proj-a/sid-old.jsonl" '{}'
        Set-Content "$script:projRoot/proj-a/sid-new.jsonl" '{}'
        Set-Content "$script:projRoot/proj-a/sid-longfp.jsonl" '{}'
        Set-Content "$script:projRoot/proj-b/sid-other.jsonl" '{}'
        (Get-Item "$script:projRoot/proj-a/sid-new.jsonl").LastWriteTime = Get-Date '2026-06-01'
        @{version = 1; entries = @(
            @{sessionId = 'sid-new'; summary = 'Newest session'; firstPrompt = 'fp-new'}
            @{sessionId = 'sid-old'; firstPrompt = 'old first prompt'}
            @{sessionId = 'sid-longfp'; firstPrompt = ('x' * 100)}
        )} | ConvertTo-Json -Depth 5 | Set-Content "$script:projRoot/proj-a/sessions-index.json"
    }

    It "finds a session's log in any project dir, and exposes its path" {
        $info = getClaudeSessionInfo 'sid-other' $script:projRoot

        $info.sid  | Should -Be 'sid-other'
        $info.path | Should -Be (Get-Item "$script:projRoot/proj-b/sid-other.jsonl").FullName
    }

    It "is null for a session with no log anywhere" {
        getClaudeSessionInfo 'sid-missing' $script:projRoot | Should -BeNullOrEmpty
    }

    It "uses the index summary when present" {
        (getClaudeSessionInfo 'sid-new' $script:projRoot).summary | Should -Be 'Newest session'
    }

    It "falls back to firstPrompt when the index entry has no summary" {
        (getClaudeSessionInfo 'sid-old' $script:projRoot).summary | Should -Be 'old first prompt'
    }

    It "truncates a long firstPrompt to 60 chars" {
        $summary = (getClaudeSessionInfo 'sid-longfp' $script:projRoot).summary

        $summary.Length | Should -Be 60
        $summary        | Should -Match '\.\.\.$'
    }

    It "falls back to the sid when the project dir has no index" {
        (getClaudeSessionInfo 'sid-other' $script:projRoot).summary | Should -Be 'sid-other'
    }

    It "exposes the jsonl mtime as lastActive" {
        (getClaudeSessionInfo 'sid-new' $script:projRoot).lastActive | Should -Be (Get-Date '2026-06-01')
    }
}

Describe "getClaudeSessionModel" {
    BeforeAll {
        $script:logs = "$script:testRoot/cc-logs"
        $null = New-Item -ItemType Directory $script:logs -Force
        function writeLog([string] $name, [object[]] $events) {
            $path = "$script:logs/$name.jsonl"
            Set-Content $path @($events | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 5 })
            return $path
        }
    }

    It "is the last assistant message's model, skipping synthetic ones" {
        $path = writeLog 'cc-last' @(
            @{ type = 'user'; message = @{ role = 'user'; content = 'hi' } }
            @{ type = 'assistant'; message = @{ role = 'assistant'; model = 'claude-a' } }
            @{ type = 'assistant'; message = @{ role = 'assistant'; model = 'claude-b' } }
            @{ type = 'assistant'; message = @{ role = 'assistant'; model = '<synthetic>' } }
        )

        getClaudeSessionModel $path | Should -Be 'claude-b'
    }

    It "is unknown for a log with no assistant message" {
        $path = writeLog 'cc-none' @(@{ type = 'user'; message = @{ role = 'user'; content = 'hi' } })

        getClaudeSessionModel $path | Should -BeNullOrEmpty
    }
}

Describe "claude's registry entry" {
    BeforeAll {
        $script:claude = (& "$PSScriptRoot/harnesses_prefs.ps1").harnesses.claude
    }

    # Wiring only: the adapters load this file from beside the registry entry. The session id is one no
    # log has, so the real projects root is only searched, never read from.
    It "reaches the session-info adapter" {
        & $script:claude.sessionInfo "no-such-session-$([guid]::NewGuid())" | Should -BeNullOrEmpty
    }

    It "reaches the session-model adapter" {
        $path = "$script:testRoot/wiring.jsonl"
        Set-Content $path (@{ type = 'assistant'; message = @{ model = 'claude-w' } } | ConvertTo-Json -Compress -Depth 5)

        & $script:claude.sessionModel $path | Should -Be 'claude-w'
    }
}
