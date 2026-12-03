# `prefs` - Andrew's preferences

Public open-source. 
Andrew-specific preferences, excluding sensitive and secret information. 
Usable from vm/cafe machines and from personal/work versions of his `de` repo.

This depends on:
- `$home\prat`:  Public open-source. Usable by anyone.

- When a change logically belongs in `prat`, make it there instead of in this repo. See "What prefs holds" below.

## What prefs holds

prefs holds Andrew's policy choices that aren't (yet) recommended for every prat user. Even for those, though,
useful implementations (the "how to") belong in prat, unless they are experimental.

The concepts prefs holds:

- **Machine and app settings** (`lib/inst/*_prefs.ps1`, `lib/inst/fancyZones/`, `docs/Windows-shell.md`): keyboard,
  mouse, Windows shell, PowerToys, VS Code, Chrome, git config, procmon, AutoHotkey, Claude Code, 
  and which packages to install.
- **Retention periods** (`Get-ManagedDirectories_prefs.ps1`): the policy on how long per-session data is kept.
- **pl** (`Launch-Plan.ps1`, `docs/Launch-Plan.md`, its alias and dirs in `contextTool_prefs.ps1`): experimental.
- **Certain user instructions** (`agent-user*_prefs.md`, and the skills `drafting-for-others` and
  `long-running-monitoring`)
- **Role composition** (`roles_prefs.ps1`)
- **Niche utilities** (`Launch-GitWinmergeDiff`, `Copy-FullNameToClipboard`, `Dump-ProcmonFilter`, the `.ahk`
  files).
- **Layer plumbing** - files like `codebaseProfile_prefs.ps1`, `deployLayer_prefs.ps1`, `deployEnv_prefs.ps1`,
  `Install-Prefs.ps1`.

## Repo structure

- `pathbin/` — scripts on PATH; `Get-CodebaseLayers.ps1` chains prefs into prat's overlay mechanism
- `lib/inst/` — bootstrap: `Install-Prefs.ps1`
- `lib/` — `deploy_prefs.ps1` (main deploy entry point)

## Standalone bootstrap (cafe/VM)

```powershell
curl.exe -L -o $env:temp\Install-Prefs.ps1 https://github.com/AndrewGodfrey/prefs/raw/main/lib/inst/Install-Prefs.ps1
. $env:temp\Install-Prefs.ps1
pwsh -File ~/prefs/lib/deploy_prefs.ps1
```

## Dev environment chain

```
de's Get-CodebaseLayers:    [de, prefs, prat]
prefs's Get-CodebaseLayers: [prefs, prat]    ← standalone works
prat's Get-CodebaseLayers:  [prat]
```

Files use the `_prefs` suffix (e.g. `sshconfig_prefs.ps1`) following the `_de`/`_prat` convention.
See `Resolve-PratLibFile` in prat for the overlay mechanism.
