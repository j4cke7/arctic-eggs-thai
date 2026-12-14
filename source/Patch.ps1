[CmdletBinding()]
param([ValidateSet('Install','Uninstall','Status')][string]$Action='Install', [string]$GameRoot)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$Game=@{Title='Arctic Eggs'; Process='game'; AppId='2763670'; Build='18492481'; AnyLocation=$false}
# Shared installer steps. The game part sets $Game (Title, Process, AppId, Build, AnyLocation), $GameRoot and $maximumAssetBytes.
function Assert-Hash($Value) {
    if ($Value -isnot [string] -or $Value -cnotmatch '^[0-9a-f]{64}$') { throw 'Invalid SHA-256 format.' }
}
function Assert-PositiveInteger($Value, [long]$Maximum) {
    if (($Value -isnot [int] -and $Value -isnot [long]) -or $Value -le 0 -or $Value -gt $Maximum) {
        throw 'Manifest resource bound/type violation.'
    }
}
function Assert-TrueBoolean($Value) {
    if ($Value -isnot [bool] -or $Value -cne $true) { throw 'Runtime attestation requires exact true booleans.' }
}
function Assert-Keys($Object, [string[]]$Keys) {
    if ($null -eq $Object -or $Object -isnot [pscustomobject]) { throw 'Invalid object type.' }
    $actual = @($Object.PSObject.Properties.Name)
    if ($actual.Count -ne $Keys.Count) { throw 'Unsupported object properties.' }
    foreach ($key in $Keys) { if ($actual -cnotcontains $key) { throw "Missing exact property: $key" } }
}
function Read-Json([string]$Path) {
    if ((Get-Item -LiteralPath $Path).Length -gt 1048576) { throw 'JSON resource bound exceeded.' }
    $raw = [IO.File]::ReadAllText($Path)
    # ConvertFrom-Json silently keeps the last of duplicate property names, so they are refused first.
    $sets = New-Object 'Collections.Generic.Stack[object]'
    foreach ($token in [regex]::Matches($raw, '"(?:[^"\\]|\\.)*"|[{}]')) {
        if ($token.Value -eq '{') { $sets.Push((New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase))) }
        elseif ($token.Value -eq '}') { if ($sets.Count -eq 0) { throw 'Invalid JSON nesting.' }; $null = $sets.Pop() }
        elseif ($raw.Substring($token.Index + $token.Length).TrimStart().StartsWith(':')) {
            $name = $token.Value | ConvertFrom-Json
            if ($sets.Count -eq 0 -or !$sets.Peek().Add([string]$name)) { throw 'Duplicate JSON property.' }
        }
    }
    return ($raw | ConvertFrom-Json)
}
function Assert-Identity($Identity) {
    Assert-Keys $Identity @('sha256','size')
    Assert-Hash $Identity.sha256
    Assert-PositiveInteger $Identity.size $maximumAssetBytes
}
function Read-PinnedList([string]$Json) {
    # Assign before @(): PowerShell 5.1 emits a parsed JSON array as one object, so @(ConvertFrom-Json '[]') has one element.
    $list = ConvertFrom-Json $Json
    return ,@($list)
}
function ConvertTo-Map($Object) {
    $map = @{}
    foreach ($property in $Object.PSObject.Properties) { $map[$property.Name] = $property.Value }
    return $map
}
# A new release always installs over an earlier one of the same mod, and its Uninstall removes any of them (user 2026-10-29).
# A package names the earlier releases it knows (ui/shipped_releases.json at build time). What is installed counts as ours
# only when its own evidence matches the current release or exactly one of those; anything else is refused unchanged.
function Find-OwnRelease($Releases, [string]$Key, [string]$Value) {
    $found = @(@($Releases) | Where-Object { $_.$Key -ceq $Value })
    if ($found.Count -eq 1) { return $found[0] }
    return $null
}
function Assert-OwnedFolder([string]$Directory, [hashtable]$Members, [string[]]$Extra = @(), [bool]$Partial = $false) {
    # The folder holds exactly a release's files (name to SHA-256) plus the files its installer writes itself; Partial allows
    # missing ones (an interrupted copy or removal).
    Assert-SafePath $Directory
    $items = @(Get-ChildItem -Force -LiteralPath $Directory)
    foreach ($item in $items) {
        Assert-SafePath $item.FullName
        if ($item.PSIsContainer -or (!$Members.ContainsKey($item.Name) -and @($Extra) -cnotcontains $item.Name)) { throw "Owned folder holds a file this mod did not write: $($item.FullName). Nothing was changed." }
        if ($Members.ContainsKey($item.Name) -and (Get-Sha $item.FullName) -cne $Members[$item.Name]) { throw "Changed file refused: $($item.Name) differs from the release that installed it. Nothing was changed." }
    }
    if (!$Partial -and $items.Count -ne $Members.Count + @($Extra).Count) { throw "Owned folder $Directory has missing files; it is left unchanged." }
}
function Assert-Previous($Previous, [string]$PinnedJson) {
    $pinned = Read-PinnedList $PinnedJson
    $Previous = @($Previous)
    if ($Previous.Count -ne $pinned.Count) { throw 'Unsupported previous output identity.' }
    for ($i = 0; $i -lt $pinned.Count; $i++) {
        if ($Previous[$i].sha256 -cne $pinned[$i].sha256 -or $Previous[$i].size -ne $pinned[$i].size) { throw 'Unsupported previous output identity.' }
    }
}
function Assert-SafePath([string]$Path) {
    $itemPath = [IO.Path]::GetFullPath($Path)
    while ($itemPath) {
        $pathItem = Get-Item -Force -LiteralPath $itemPath -ErrorAction SilentlyContinue
        if ($pathItem -and ($pathItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Reparse point refused: $itemPath"
        }
        $parent = [IO.Path]::GetDirectoryName($itemPath)
        if ($parent -eq $itemPath) { break }
        $itemPath = $parent
    }
}
function Assert-Contained([string]$Root, [string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    if (!$full.StartsWith($Root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw 'Path escape refused.' }
    Assert-SafePath $full
    return $full
}
function Get-Sha([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-','').ToLowerInvariant() }
    finally { $hasher.Dispose(); $stream.Dispose() }
}
function Get-BytesSha([byte[]]$Bytes) {
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($hasher.ComputeHash($Bytes)).Replace('-','').ToLowerInvariant() }
    finally { $hasher.Dispose() }
}
function Assert-File([string]$Path, $Identity) {
    Assert-SafePath $Path
    if (!(Test-Path -LiteralPath $Path -PathType Leaf) -or (Get-Item -LiteralPath $Path).Length -ne $Identity.size -or (Get-Sha $Path) -cne $Identity.sha256) {
        throw "File missing or corrupt: $Path"
    }
}
function Assert-GameStopped {
    foreach ($gameProcess in @(Get-Process -Name $Game.Process -ErrorAction SilentlyContinue)) {
        # Elevated processes hide their path, so an unknown path counts as this game.
        if ($Game.AnyLocation -or !$gameProcess.Path -or [IO.Path]::GetDirectoryName($gameProcess.Path) -eq $GameRoot) {
            throw "Close $($Game.Title) before changing files."
        }
    }
}
function Find-SteamGame {
    $roots = @()
    foreach ($key in @('HKCU:\Software\Valve\Steam','HKLM:\SOFTWARE\WOW6432Node\Valve\Steam')) {
        $entry = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
        if ($entry) { foreach ($property in @('SteamPath','InstallPath')) { if ($entry.PSObject.Properties.Name -contains $property) { $roots += $entry.$property } } }
    }
    $libraries = @($roots)
    foreach ($root in $roots) {
        $file = Join-Path $root 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $file) { foreach ($match in [regex]::Matches([IO.File]::ReadAllText($file), '"path"\s+"([^"]+)"')) { $libraries += $match.Groups[1].Value.Replace('\\','\') } }
    }
    $games = @()
    foreach ($library in @($libraries | Select-Object -Unique)) {
        $file = Join-Path $library ('steamapps\appmanifest_' + $Game.AppId + '.acf')
        if (Test-Path -LiteralPath $file) {
            $match = [regex]::Match([IO.File]::ReadAllText($file), '"installdir"\s+"([^"]+)"')
            if ($match.Success) { $games += Join-Path (Join-Path $library 'steamapps\common') $match.Groups[1].Value }
        }
    }
    if ($games.Count -eq 1) { return $games[0] }
    # Install.cmd and Uninstall.cmd set THAI_MOD_PICK, so a player picks the folder instead of typing a PowerShell command;
    # a direct or scripted run keeps the error and never waits on a dialog.
    if ($env:THAI_MOD_PICK -eq '1') {
        $picked = Resolve-PickedPath (Select-GameFolder @(Get-GameGuesses $libraries $games))
        if ($picked) { return $picked }
    }
    throw "Cannot identify one Steam installation. Pass -GameRoot with the $($Game.Title) folder (Steam > Manage > Browse local files)."
}
function Get-GameGuesses([string[]]$Libraries, [string[]]$Found) {
    # Steam's own answers first, then any steamapps\common folder holding the game's exe (a missing or stale appmanifest).
    $guesses = @($Found)
    foreach ($library in @($Libraries)) {
        $common = Join-Path $library 'steamapps\common'
        foreach ($folder in @(Get-ChildItem -LiteralPath $common -Directory -ErrorAction SilentlyContinue)) {
            if (Test-Path -LiteralPath (Join-Path $folder.FullName ($Game.Process + '.exe'))) { $guesses += $folder.FullName }
        }
    }
    return @($guesses | Where-Object { $_ } | Select-Object -Unique)
}
function Resolve-PickedPath([string]$Text) {
    # A pasted path may carry quotes or name the exe itself.
    if (!$Text) { return $null }
    $path = $Text.Trim().Trim('"').Trim()
    if (!$path) { return $null }
    if (Test-Path -LiteralPath $path -PathType Leaf) { $path = [IO.Path]::GetDirectoryName($path) }
    if ($path.Length -gt 3) { $path = $path.TrimEnd('\') }
    return $path
}
function Select-GameFolder([string[]]$Guesses) {
    # User 2026-10-28: the folder tree alone was hard to use; a box to paste a path, prefilled with the best guess.
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $form = New-Object System.Windows.Forms.Form
    $form.Text = "$($Game.Title) Thai mod: game folder"
    $form.ClientSize = New-Object System.Drawing.Size(600, 170)
    $form.FormBorderStyle = 'FixedDialog'; $form.MaximizeBox = $false; $form.MinimizeBox = $false
    $form.StartPosition = 'CenterScreen'; $form.TopMost = $true
    $help = New-Object System.Windows.Forms.Label
    $help.Text = "Paste or type the $($Game.Title) folder, or click Browse.`nIn Steam: right-click the game > Manage > Browse local files, then copy the address bar."
    $help.SetBounds(12, 10, 576, 36)
    $box = New-Object System.Windows.Forms.ComboBox
    $box.DropDownStyle = 'DropDown'; $box.SetBounds(12, 52, 480, 24)
    foreach ($guess in @($Guesses)) { [void]$box.Items.Add($guess) }
    if (@($Guesses).Count -gt 0) { $box.Text = @($Guesses)[0] }
    $browse = New-Object System.Windows.Forms.Button
    $browse.Text = 'Browse...'; $browse.SetBounds(500, 51, 88, 26)
    $status = New-Object System.Windows.Forms.Label
    $status.SetBounds(12, 84, 576, 20)
    $update = {
        $path = Resolve-PickedPath $box.Text
        if ($path -and (Test-Path -LiteralPath (Join-Path $path ($Game.Process + '.exe')))) { $status.ForeColor = 'DarkGreen'; $status.Text = "Found $($Game.Process).exe in this folder." }
        else { $status.ForeColor = 'DarkRed'; $status.Text = "$($Game.Process).exe is not in this folder." }
    }
    $box.add_TextChanged($update); $box.add_SelectedIndexChanged($update)
    $browse.add_Click({
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
        $dialog.Description = "Select the $($Game.Title) game folder."
        $dialog.ShowNewFolderButton = $false
        $start = Resolve-PickedPath $box.Text
        if ($start -and (Test-Path -LiteralPath $start -PathType Container)) { $dialog.SelectedPath = $start }
        try { if ($dialog.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) { $box.Text = $dialog.SelectedPath } } finally { $dialog.Dispose() }
    })
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'OK'; $ok.SetBounds(412, 128, 84, 28); $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'; $cancel.SetBounds(504, 128, 84, 28); $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.AcceptButton = $ok; $form.CancelButton = $cancel
    $form.Controls.AddRange(@($help, $box, $browse, $status, $ok, $cancel))
    & $update
    try { if ($form.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $box.Text } } finally { $form.Dispose() }
    return $null
}
function Read-SteamBuild {
    # User decision 2026-10-26: the Steam build label only warns. File hashes decide what may be patched.
    $library = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($GameRoot))
    $label = $null
    if ($library) {
        $acf = Join-Path $library ('appmanifest_' + $Game.AppId + '.acf')
        Assert-SafePath $acf
        if (Test-Path -LiteralPath $acf -PathType Leaf) {
            if ((Get-Item -LiteralPath $acf).Length -gt 1048576) { throw 'Steam app manifest bound exceeded.' }
            $text = [IO.File]::ReadAllText($acf)
            $apps = [regex]::Matches($text, '"appid"\s+"([^"\r\n]+)"')
            if ($apps.Count -ne 1 -or $apps[0].Groups[1].Value -cne $Game.AppId) { throw 'Steam app mismatch.' }
            $builds = [regex]::Matches($text, '"buildid"\s+"([^"\r\n]+)"')
            if ($builds.Count -eq 1) { $label = $builds[0].Groups[1].Value }
        }
    }
    if ($label -cne $Game.Build) {
        $seen = if ($label) { "Steam reports build $label" } else { 'Steam build is unknown' }
        Write-Warning "$seen, not the tested build $($Game.Build). Continuing with file hash checks."
    }
    return [pscustomobject]@{Label = $label; Changed = ($null -ne $label -and $label -cne $Game.Build)}
}
$expectedManifest='9658fd0b273a91c9b4ad00439b1ebbf0238b37420330553977569044e34c5831'
$sidecarName='ArcticEggs-Thai-replace-en'
if (!$GameRoot) { $GameRoot=Find-SteamGame }
$GameRoot=[IO.Path]::GetFullPath($GameRoot).TrimEnd('\','/')
Assert-SafePath $GameRoot
$manifestPath=Join-Path $PSScriptRoot 'manifest.json'
Assert-SafePath $PSScriptRoot
if ((Get-Sha $manifestPath) -ne $expectedManifest) { throw 'Package manifest changed.' }
$manifest=Get-Content -Raw -Encoding UTF8 -LiteralPath $manifestPath | ConvertFrom-Json
if ($manifest.schema -cne 'arctic-replace-en-package/v1' -or $manifest.project_id -cne '7998b3ea-3044-4e4e-b5f0-fa0690d02b8d' -or $manifest.build -cne '18492481' -or !$manifest.preview -or $manifest.human_release_approval) { throw 'Unsupported package identity.' }
$expected=@{'manifest.json'=$expectedManifest;'Patch.ps1'=(Get-Sha $PSCommandPath)}
function Assert-MemberName([string]$Name) {
    if ($Name -cnotmatch '^[A-Za-z0-9_.-]+$' -or $Name.Contains('..')) { throw 'Unsafe package member.' }
}
foreach ($property in $manifest.artifacts.PSObject.Properties) {
    Assert-MemberName $property.Name
    Assert-Hash $property.Value
    $expected[$property.Name]=$property.Value
}
foreach ($name in @('Install.cmd','Uninstall.cmd')) {
    $verb=if ($name -eq 'Install.cmd') {'Install'} else {'Uninstall'}
    $raw='@echo off'+"`r`n"+'set "THAI_MOD_PICK=1"'+"`r`n"+'powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Patch.ps1" -Action '+$verb+' %*'+"`r`n"+'if errorlevel 1 (echo Operation failed. & pause & exit /b 1)'+"`r`n"+'pause'+"`r`n"
    $expected[$name]=Get-BytesSha ([Text.Encoding]::ASCII.GetBytes($raw))
}
$owned=Join-Path $GameRoot $sidecarName
$override=Join-Path $GameRoot 'override.cfg'
Assert-SafePath $owned; Assert-SafePath $override
$escaped=(Join-Path $owned 'bootstrap.gd').Replace('\','/').Replace('"','\"')
function New-Release([string]$Label, [string]$ManifestSha, [hashtable]$Members) {
    # Every release of this mod writes the same layout; only the manifest SHA-256 in its folder names and override.cfg differs.
    $overrideRaw='[autoload]'+"`n"+'ArcticThai="*'+$escaped+'"'+"`n`n"+'[arctic_thai]'+"`n"+'manifest_sha256="'+$ManifestSha+'"'+"`n"
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes($overrideRaw)
    $tag=$ManifestSha.Substring(0,16)
    $release=[pscustomobject]@{Label=$Label; Manifest=$ManifestSha; Members=$Members; OverrideBytes=$bytes; OverrideSha=(Get-BytesSha $bytes)
        Stage=(Join-Path $GameRoot ($sidecarName+'.stage-'+$tag)); Tomb=(Join-Path $GameRoot ($sidecarName+'.remove-'+$tag))
        Pending=(Join-Path $GameRoot ('override.arctic-'+$tag+'.pending'))}
    foreach ($path in @($release.Stage,$release.Tomb,$release.Pending)) { Assert-SafePath $path }
    return $release
}
$current=New-Release 'this release' $expectedManifest $expected
$releases=@($current)
foreach ($prior in @($manifest.earlier_releases)) {
    Assert-Hash $prior.manifest_sha256
    if ($prior.label -isnot [string] -or $releases.Manifest -ccontains $prior.manifest_sha256) { throw 'Invalid earlier release list.' }
    $members=ConvertTo-Map $prior.members
    foreach ($name in $members.Keys) { Assert-MemberName $name; Assert-Hash $members[$name] }
    if ($members['manifest.json'] -cne $prior.manifest_sha256) { throw 'Invalid earlier release list.' }
    $releases += New-Release $prior.label $prior.manifest_sha256 $members
}
function Read-Receipt([string]$Directory) {
    # The release whose evidence this folder carries: its receipt names the release and the override.cfg it wrote.
    $receipt=Join-Path $Directory 'install-state.json'
    Assert-SafePath $receipt
    if (!(Test-Path -LiteralPath $receipt -PathType Leaf)) { throw "$Directory has no ownership receipt (install-state.json); it is left unchanged." }
    $state=Get-Content -Raw -Encoding UTF8 -LiteralPath $receipt | ConvertFrom-Json
    $names=@($state.PSObject.Properties.Name)
    $complete=@(@('schema','manifest_sha256','sidecar','override_sha256','original_files_replaced') | Where-Object { $names -cnotcontains $_ }).Count -eq 0
    $release=if ($complete) { Find-OwnRelease $releases 'Manifest' ([string]$state.manifest_sha256) } else { $null }
    if (!$release -or $state.schema -cne 'arctic-replace-en-install/v1' -or $state.sidecar -cne $sidecarName -or $state.override_sha256 -cne $release.OverrideSha -or $state.original_files_replaced -ne 0) {
        throw "$Directory was not installed by any Thai release this package knows, so it is left unchanged. Download the newest release and run its Install.cmd."
    }
    return $release
}
function Test-Override($Releases) {
    # True when override.cfg exists and one of these releases wrote it; a foreign or edited override.cfg is never touched.
    if (!(Test-Path -LiteralPath $override)) { return $false }
    if (@($Releases).OverrideSha -cnotcontains (Get-Sha $override)) {
        throw 'override.cfg in the game folder was not written by this Thai mod (another mod or a manual edit). Nothing was changed. Move override.cfg out of the game folder, then run this again.'
    }
    return $true
}
function Remove-Verified([string]$Directory, $Release) {
    # The only deletion roots are a known release's own stage and retired folders, after checking every file in them.
    if (@($releases | ForEach-Object { $_.Stage; $_.Tomb }) -cnotcontains $Directory -or (Read-Receipt $Directory).Manifest -cne $Release.Manifest) { throw 'Unexpected removal directory.' }
    Assert-OwnedFolder $Directory $Release.Members @('install-state.json') $true
    foreach ($item in @(Get-ChildItem -Force -LiteralPath $Directory | Sort-Object { $_.Name -eq 'install-state.json' })) { Remove-Item -LiteralPath $item.FullName -Force }
    [IO.Directory]::Delete($Directory)
}
function Clear-Leftovers($Releases, [bool]$Remove) {
    # An interrupted install, upgrade or uninstall of any known release leaves only its own stage, retired folder or pending
    # override; each is checked before anything is removed, so an unknown file stops the run with the game folder unchanged.
    foreach ($release in @($Releases)) {
        if (Test-Path -LiteralPath $release.Pending) {
            if ((Get-Sha $release.Pending) -cne $release.OverrideSha) { throw "Unknown file refused: $($release.Pending). Nothing was changed." }
            if ($Remove) { Remove-Item -LiteralPath $release.Pending -Force }
        }
        foreach ($folder in @($release.Tomb,$release.Stage)) {
            if (!(Test-Path -LiteralPath $folder)) { continue }
            if ($Remove) { Remove-Verified $folder $release }
            elseif ((Read-Receipt $folder).Manifest -cne $release.Manifest) { throw "Unknown folder refused: $folder. Nothing was changed." }
            else { Assert-OwnedFolder $folder $release.Members @('install-state.json') $true }
        }
    }
}
$selfInstalled=Test-Path -LiteralPath (Join-Path $PSScriptRoot 'install-state.json')
Assert-OwnedFolder $PSScriptRoot $expected @($(if ($selfInstalled) {'install-state.json'}))
if ($selfInstalled -and (Read-Receipt $PSScriptRoot).Manifest -cne $expectedManifest) { throw 'Invalid install ownership receipt.' }
Assert-GameStopped
$null=Read-SteamBuild
# bootstrap.gd quits a game whose EXE/PCK differ, so file identity, not the Steam label, gates Install. Uninstall must still clean up.
if ($Action -ne 'Uninstall' -and ((Get-Sha (Join-Path $GameRoot 'game.exe')) -ne $manifest.exe_sha256 -or (Get-Sha (Join-Path $GameRoot 'game.pck')) -ne $manifest.pck_sha256)) {
    if ($Action -eq 'Status') { throw 'Game files changed since tested Steam build 18492481. If the Thai mod is installed, it now stops the game from starting; run Uninstall.' }
    throw 'Game files changed since tested Steam build 18492481; this release would stop the game from starting. Wait for an updated Thai release. Uninstall still works.'
}
$installed=$null
if (Test-Path -LiteralPath $owned) {
    $installed=Read-Receipt $owned
    if (Test-Path -LiteralPath $installed.Tomb) { throw 'Ambiguous state: the Thai folder and its retired copy both exist. Nothing was changed.' }
    Assert-OwnedFolder $owned $installed.Members @('install-state.json') ($Action -eq 'Uninstall')
}
$others=@($releases | Where-Object { !$installed -or $_.Manifest -cne $installed.Manifest })
if ($Action -eq 'Status') {
    if (!$installed) { throw 'Thai sidecar is not installed.' }
    if ($installed.Manifest -cne $expectedManifest) { throw "Thai release $($installed.Label) is installed, not this one. Run Install.cmd of this release to update it." }
    if (!(Test-Override @($current))) { throw 'Owned override.cfg is missing.' }
    Write-Output 'Installed English-slot replacement verified. Launch with Steam or game.exe.'; exit 0
}
if ($Action -eq 'Install') {
    if (Test-Path -LiteralPath $current.Tomb) { throw 'An interrupted uninstall is present. Run Uninstall first.' }
    Clear-Leftovers @($releases | Where-Object { $_.Manifest -cne $expectedManifest }) $false
    if ($installed) { $null=Test-Override @($installed) }
    elseif (Test-Path -LiteralPath $override) {
        if (!(Test-Path -LiteralPath $current.Stage)) { throw 'override.cfg in the game folder was not written by this Thai mod (another mod or a manual edit). Nothing was changed. Move override.cfg out of the game folder, then run Install.cmd again.' }
        $null=Test-Override @($current)
    }
    if (!$installed -or $installed.Manifest -cne $expectedManifest) {
        if (Test-Path -LiteralPath $current.Stage) {
            if ((Read-Receipt $current.Stage).Manifest -cne $expectedManifest) { throw 'Unknown staging folder refused.' }
            $pending=Join-Path $current.Stage '.pending'
            if (Test-Path -LiteralPath $pending) {
                Assert-SafePath $pending
                if ((Get-Item -Force -LiteralPath $pending).PSIsContainer) {throw 'Invalid staging scratch.'}
                Remove-Item -LiteralPath $pending -Force
            }
            Assert-OwnedFolder $current.Stage $expected @('install-state.json') $true
        } else {
            [IO.Directory]::CreateDirectory($current.Stage) | Out-Null
            $state=@{schema='arctic-replace-en-install/v1';manifest_sha256=$expectedManifest;sidecar=$sidecarName;override_sha256=$current.OverrideSha;original_files_replaced=0;backup_required=$false}
            [IO.File]::WriteAllText((Join-Path $current.Stage 'install-state.json'),($state | ConvertTo-Json),[Text.UTF8Encoding]::new($false))
        }
        foreach ($name in $expected.Keys) {
            $destination=Join-Path $current.Stage $name
            if (Test-Path -LiteralPath $destination) {continue}
            $pending=Join-Path $current.Stage '.pending'
            [IO.File]::Copy((Join-Path $PSScriptRoot $name),$pending,$false)
            if ((Get-Sha $pending) -cne $expected[$name]) {throw 'Staged copy hash mismatch.'}
            [IO.File]::Move($pending,$destination)
        }
        Assert-OwnedFolder $current.Stage $expected @('install-state.json')
        if ($installed) {
            # The earlier release is retired only now that this one is complete beside it; its retired folder is removed below.
            if (Test-Path -LiteralPath $override) { Remove-Item -LiteralPath $override -Force }
            [IO.Directory]::Move($owned,$installed.Tomb)
        }
        [IO.Directory]::Move($current.Stage,$owned)
    }
    if (Test-Path -LiteralPath $current.Pending) {
        if ((Get-Sha $current.Pending) -cne $current.OverrideSha) {throw 'Unknown pending override refused.'}
        Remove-Item -LiteralPath $current.Pending -Force
    }
    if (!(Test-Path -LiteralPath $override)) {
        [IO.File]::WriteAllBytes($current.Pending,$current.OverrideBytes)
        [IO.File]::Move($current.Pending,$override)
    }
    if (!(Test-Override @($current))) { throw 'Owned override.cfg is missing.' }
    Clear-Leftovers @($releases | Where-Object { $_.Manifest -cne $expectedManifest }) $true
    $over=if ($installed -and $installed.Manifest -cne $expectedManifest) { " It replaced Thai release $($installed.Label)." } else { '' }
    Write-Output "Installed.$over Launch Arctic Eggs normally and select English for Thai."; exit 0
}
Clear-Leftovers $others $false
if ((Test-Path -LiteralPath $override) -and !$installed -and !@($releases | Where-Object { (Test-Path -LiteralPath $_.Tomb) -or (Test-Path -LiteralPath $_.Stage) }).Count) {
    throw 'override.cfg in the game folder was not written by this Thai mod and no Thai install is present. Nothing was changed.'
}
$null=Test-Override @($(if ($installed) { $installed } else { $releases | Where-Object { (Test-Path -LiteralPath $_.Tomb) -or (Test-Path -LiteralPath $_.Stage) } }))
if (Test-Path -LiteralPath $override) {Remove-Item -LiteralPath $override -Force}
if ($installed) {[IO.Directory]::Move($owned,$installed.Tomb)}
Clear-Leftovers $releases $true
$was=if ($installed -and $installed.Manifest -cne $expectedManifest) { " Removed Thai release $($installed.Label)." } else { '' }
Write-Output "Uninstalled.$was Original game files and user saves/settings are unchanged."
