BeforeAll {
    $scriptToTest = $PSCommandPath.Replace('.Tests.ps1', '.ps1')
    . "$home/prat/lib/agents/sessionWorkstream.ps1"
    $script:legacyRecordDir = [IO.Path]::GetFullPath("$PSScriptRoot/../../auto/sessionWorkstreams")
    function entriesFor($result, $path) { @($result | Where-Object { $_.path -eq $path }) }
}

Describe "Get-ManagedDirectories_prefs" {
    It "sweeps the session records and prefs's legacy record dir at 30 days by default" {
        $result = & $scriptToTest

        @(entriesFor $result (Get-SessionWorkstreamDir)).days | Should -Be @(30)
        @(entriesFor $result $legacyRecordDir).days | Should -Be @(30)
    }

    It "sweeps both at -SessionRetentionDays" {
        $result = & $scriptToTest -SessionRetentionDays 77

        @(entriesFor $result (Get-SessionWorkstreamDir)).days | Should -Be @(77)
        @(entriesFor $result $legacyRecordDir).days | Should -Be @(77)
    }

    It "includes prat's entries" {
        $result = @(& $scriptToTest -UserName 'no-such-user-xyz')

        ($result | Where-Object { $_.path -like '*prat\auto\log' }) | Should -HaveCount 1
    }
}
