Describe "Get-ClaudeUserSettings_prefs" {
    It "registers a PostToolUse hook matching Edit/Write" {
        $result = & "$PSScriptRoot\Get-ClaudeUserSettings_prefs.ps1"
        $result.hooks.PostToolUse | Should -Not -BeNullOrEmpty
        $result.hooks.PostToolUse[0].matcher | Should -Be "Edit|Write"
    }

    It "PostToolUse hook command runs On-FileEdited and propagates its exit code" {
        $result = & "$PSScriptRoot\Get-ClaudeUserSettings_prefs.ps1"
        $command = $result.hooks.PostToolUse[0].hooks[0].command
        $command | Should -BeLike "*On-FileEdited.ps1*"
        # CC only feeds stderr back to the agent on exit 2; without this the -c wrapper collapses
        # the script's exit code to 1.
        $command | Should -BeLike "*exit `$LASTEXITCODE*"
    }
    # The commands name their scripts by path, expanded only when Claude Code runs them, so a moved script would
    # otherwise fail silently: no status line, no hook.
    It "registers scripts that exist: <name>" -ForEach @(
        @{ name = 'the status line'; command = { param($s) $s.statusLine.command } }
        @{ name = 'the PostToolUse hook'; command = { param($s) $s.hooks.PostToolUse[0].hooks[0].command } }
    ) {
        $settings = & "$PSScriptRoot\Get-ClaudeUserSettings_prefs.ps1"
        $text = & $command $settings
        $m = [regex]::Match($text, '"(\$home[^"]+\.ps1)"')
        $m.Success | Should -BeTrue

        $path = $m.Groups[1].Value -replace '^\$home', $HOME
        Test-Path -LiteralPath $path | Should -BeTrue -Because "$text names $path"
    }
}
