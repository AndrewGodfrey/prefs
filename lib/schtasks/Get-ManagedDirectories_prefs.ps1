# See daily_cleanManagedDirectories.ps1
param(
    [switch] $AddRecommendedDirectories = $false,
    [string] $UserName = $env:USERNAME,
    # How long to keep per-session data. A higher layer can override it.
    [int] $SessionRetentionDays = 30
)

. $home\prat\lib\schtasks\Get-ManagedDirectories_prat.ps1 -AddRecommendedDirectories -UserName $UserName

. "$PSScriptRoot/../agents/sessionWorkstream.ps1"
@{ path = Get-SessionWorkstreamDir; days = $SessionRetentionDays }
