BeforeAll {
    $scriptToTest = $PSCommandPath.Replace('.Tests.ps1', '.ps1')
    . "$PSScriptRoot/../agents/sessionWorkstream.ps1"
    function sessionRecordEntries($result) { @($result | Where-Object { $_.path -eq (Get-SessionWorkstreamDir) }) }
}

Describe "Get-ManagedDirectories_prefs" {
    It "sweeps the session records at 30 days by default" {
        $entries = @(sessionRecordEntries (& $scriptToTest))

        $entries | Should -HaveCount 1
        $entries[0].days | Should -Be 30
    }

    It "sweeps the session records at -SessionRetentionDays" {
        $entries = @(sessionRecordEntries (& $scriptToTest -SessionRetentionDays 77))

        $entries[0].days | Should -Be 77
    }

    It "includes prat's entries" {
        $result = @(& $scriptToTest -UserName 'no-such-user-xyz')

        ($result | Where-Object { $_.path -like '*prat\auto\log' }) | Should -HaveCount 1
    }
}
