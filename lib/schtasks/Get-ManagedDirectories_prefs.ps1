# See daily_cleanManagedDirectories.ps1
param(
    [string] $UserName = $env:USERNAME,
    # How long to keep per-session data. A higher layer can override it.
    [int] $SessionRetentionDays = 30
)

. $home\prat\lib\schtasks\Get-ManagedDirectories_prat.ps1 -AddRecommendedDirectories -UserName $UserName -SessionRetentionDays $SessionRetentionDays

# Where session records lived before they moved to prat's auto dir; prat's sessionRecord.py reads it as a fallback
# (its LEGACY_DIRS). Swept so it empties as that fallback runs out, and can go with it.
@{ path = [IO.Path]::GetFullPath("$PSScriptRoot/../../auto/sessionWorkstreams"); days = $SessionRetentionDays }
