#Requires -Version 5.1
<#
.SYNOPSIS
    Workspace local hors Dropbox (<Drive>:\_vibe_work\<Projet>) avec synchro miroir vers Dropbox.
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File dropbox-mirror-guard.ps1 init "D:\Dropbox\MesProjets\MonApp"
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('init', 'watch', 'sync-now', 'status', 'dedupe', 'cleanup', 'hook', 'run-watcher')]
    [string]$Command = 'status',
    # Dossier Dropbox du projet, ou son workspace local. Par défaut : le dossier courant.
    [Parameter(Position = 1)]
    [string]$ProjectPath = (Get-Location).ProviderPath,
    # Inactivité avant synchro, en minutes. Plage : 0.02 à 1440. Défaut : 10.
    [ValidateRange(0.02, 1440)]
    [double]$IdleMinutes,
    # sync-now, cleanup : écrase les modifications faites dans Dropbox depuis la dernière synchro.
    [switch]$Force,
    # dedupe : simulation (défaut). -Apply déplace réellement les copies en quarantaine.
    [switch]$DryRun,
    [switch]$Apply,
    # cleanup : que faire d'un .git local absent de Dropbox ou différent.
    [switch]$IncludeGit,
    [switch]$DiscardGit
)

$ErrorActionPreference = 'Stop'
$DefaultIdleMinutes = 10
$ExcludedDirs = 'node_modules', '.git', 'target', 'dist', '.next', '.venv', '__pycache__', '.cache'
$ConflictPatterns = '*conflicted copy*', '*copie en conflit*'
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch { }

# --- Projets et état ---------------------------------------------------------

function Get-Project([string]$Drive, [string]$Name, [string]$Source) {
    $guard = "$Drive\_vibe_work\.dropbox-mirror-guard"
    $dir = "$guard\projects\$Name"
    [pscustomobject]@{
        Name = $Name; Source = $Source; Workspace = "$Drive\_vibe_work\$Name"
        Dir = $dir; StateFile = "$dir\state.json"; Manifest = "$dir\manifest.txt"; Log = "$dir\guard.log"
        WatcherLock = "$dir\watcher.lock"; SyncLock = "$dir\sync.lock"; StopFile = "$dir\stop"
        Quarantine = "$guard\quarantine\$Name"
    }
}

function Get-FullPath([string]$Path) {
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $full = [IO.Path]::GetFullPath($full).TrimEnd('\')
    if ($full -notmatch '^[A-Za-z]:\\.') { throw "Chemin refusé (dossier sur un disque local attendu) : $Path" }
    $full
}

function Test-Under([string]$Path, [string]$Parent) {
    "$Path\".StartsWith("$Parent\", [StringComparison]::OrdinalIgnoreCase)
}

# Projet initialisé dont le dossier Dropbox ou le workspace contient $Path ; sinon $null.
function Find-Project([string]$Path) {
    $drive = $Path.Substring(0, 2)
    $found = foreach ($file in @(Get-ChildItem "$drive\_vibe_work\.dropbox-mirror-guard\projects\*\state.json" -ErrorAction SilentlyContinue)) {
        $state = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        $p = Get-Project $drive $file.Directory.Name $state.source
        if ((Test-Under $Path $p.Workspace) -or (Test-Under $Path $p.Source)) { $p }
    }
    $found | Sort-Object { $_.Source.Length } -Descending | Select-Object -First 1
}

function Get-ReadyProject {
    $path = Get-FullPath $ProjectPath
    $p = Find-Project $path
    if (-not $p) { throw "Projet non initialisé : $path. Lancez d'abord 'init'." }
    $p
}

function Get-IdleMinutes($P) {
    [double](Get-Content -LiteralPath $P.StateFile -Raw -Encoding UTF8 | ConvertFrom-Json).idleMinutes
}

function Write-Atomic([string]$Path, [string[]]$Lines) {
    [IO.File]::WriteAllLines("$Path.tmp", $Lines)
    Move-Item -LiteralPath "$Path.tmp" -Destination $Path -Force
}

function Save-State($P, [double]$Idle) {
    Write-Atomic $P.StateFile @(@{ source = $P.Source; idleMinutes = $Idle } | ConvertTo-Json)
}

function Write-Log($P, [string]$Message) {
    try { Add-Content -LiteralPath $P.Log -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Message" -Encoding UTF8 } catch { }
}

# --- Verrous : Windows les libère si le processus meurt ----------------------

function Open-Lock([string]$Path, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ($true) {
        try { return [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] {
            if ((Get-Date) -ge $deadline) { return $null }
            Start-Sleep -Milliseconds 200
        }
    }
}

function Invoke-WithSyncLock($P, [int]$Seconds, [scriptblock]$Action) {
    $lock = Open-Lock $P.SyncLock $Seconds
    if (-not $lock) { throw "Une autre opération est en cours sur '$($P.Name)'. Réessayez ensuite." }
    try { & $Action } finally { $lock.Dispose() }
}

# --- Arborescences -----------------------------------------------------------

# Ne descend ni dans les dossiers exclus ni dans les liens.
# Les dossiers Dropbox ont tous l'attribut ReparsePoint : seul LinkType identifie un vrai lien.
function Get-Tree([string]$Root, [string[]]$Exclude = $ExcludedDirs) {
    $base = "\\?\$Root"
    $files = New-Object Collections.Hashtable ([StringComparer]::OrdinalIgnoreCase)
    $links = New-Object Collections.Generic.List[string]
    $gitDirs = New-Object Collections.Generic.List[string]
    $conflicts = New-Object Collections.Generic.List[string]
    $stack = New-Object Collections.Generic.Stack[IO.DirectoryInfo]
    $stack.Push((New-Object IO.DirectoryInfo $base))
    while ($stack.Count) {
        foreach ($e in $stack.Pop().EnumerateFileSystemInfos()) {
            $rel = $e.FullName.Substring($base.Length + 1)
            if ($e -is [IO.DirectoryInfo]) {
                $isLink = ($e.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $e.LinkType
                if ($Exclude -contains $e.Name) {
                    if ($e.Name -eq '.git' -and -not $isLink) { $gitDirs.Add($rel) }
                }
                elseif ($isLink) { $links.Add($rel) }
                else { $stack.Push($e) }
            }
            elseif ($e.Name -like $ConflictPatterns[0] -or $e.Name -like $ConflictPatterns[1]) { $conflicts.Add($rel) }
            else { $files[$rel] = "$($e.Length)|$($e.LastWriteTimeUtc.Ticks)" }
        }
    }
    [pscustomobject]@{ Files = $files; Links = $links; GitDirs = $gitDirs; Conflicts = $conflicts }
}

# Chemins relatifs absents d'un côté, ou différents (taille ou date).
function Compare-Files([hashtable]$A, [hashtable]$B) {
    foreach ($k in $A.get_Keys()) { if ($A[$k] -ne $B[$k]) { $k } }
    foreach ($k in $B.get_Keys()) { if (-not $A.ContainsKey($k)) { $k } }
}

function Save-Manifest($P, [hashtable]$Files) {
    Write-Atomic $P.Manifest @(foreach ($k in $Files.get_Keys()) { "$($Files[$k])|$k" })
}

function Read-Manifest($P) {
    $files = New-Object Collections.Hashtable ([StringComparer]::OrdinalIgnoreCase)
    foreach ($line in [IO.File]::ReadAllLines($P.Manifest)) {
        $size, $ticks, $rel = $line.Split([char[]]'|', 3)
        if ($rel) { $files[$rel] = "$size|$ticks" }
    }
    $files
}

function Remove-Tree([string]$Path) {
    $dir = New-Object IO.DirectoryInfo "\\?\$Path"
    foreach ($e in $dir.GetFileSystemInfos()) {
        if ($e -is [IO.DirectoryInfo]) {
            # Supprime le lien seul, jamais le contenu de sa cible.
            if ($e.Attributes -band [IO.FileAttributes]::ReparsePoint) { [IO.Directory]::Delete($e.FullName, $false) }
            else { Remove-Tree "$Path\$($e.Name)" }
        }
        else {
            if ($e.IsReadOnly) { $e.IsReadOnly = $false }
            $e.Delete()
        }
    }
    if ($dir.Attributes -band [IO.FileAttributes]::ReadOnly) { $dir.Attributes = 'Directory' }
    [IO.Directory]::Delete($dir.FullName, $false)
}

# --- Copie -------------------------------------------------------------------

function Invoke-Robocopy($P, [string]$From, [string]$To, [string[]]$Options) {
    $log = "$($P.Dir)\robocopy.log"
    & "$env:SystemRoot\System32\robocopy.exe" $From $To /MIR /XJ /R:2 /W:2 /NP "/UNILOG:$log" @Options | Out-Null
    $code = $LASTEXITCODE
    if ($code -ge 8) { throw "robocopy a échoué (code $code). Détail : $log" }
}

# /XJ seul ne suffit pas : /MIR vide la cible d'une jonction en trop côté destination.
# Chaque lien est donc exclu par son chemin complet, des deux côtés.
function Get-MirrorOptions([string]$From, [string]$To, [string[]]$Links) {
    '/XD'; $ExcludedDirs
    foreach ($l in $Links) { "$From\$l"; "$To\$l" }
    '/XF'; $ConflictPatterns
}

# À appeler sous le verrou de synchro.
function Sync-Project($P, [switch]$Overwrite) {
    if (-not (Test-Path -LiteralPath $P.Workspace)) { throw "Workspace absent : $($P.Workspace). Rien n'a été synchronisé." }
    if (-not (Test-Path -LiteralPath $P.Source)) { throw "Dossier Dropbox absent : $($P.Source). Rien n'a été synchronisé." }
    $local = Get-Tree $P.Workspace
    $remote = Get-Tree $P.Source
    $base = Read-Manifest $P
    if ($local.Files.get_Count() -eq 0 -and $base.get_Count() -gt 0) {
        throw "Workspace vide : synchro refusée, elle effacerait le projet dans Dropbox."
    }
    if (-not $Overwrite) {
        $changed = @(Compare-Files $remote.Files $base | Where-Object { $remote.Files[$_] -ne $local.Files[$_] })
        if ($changed.Count) {
            $list = ($changed | Select-Object -First 10) -join "`n  "
            throw "Dropbox a changé depuis la dernière synchro ($($changed.Count) fichier(s)) :`n  $list`nReportez ces changements dans le workspace, ou utilisez -Force pour les écraser."
        }
    }
    try {
        Invoke-Robocopy $P $P.Workspace $P.Source (Get-MirrorOptions $P.Workspace $P.Source (@($local.Links) + @($remote.Links)))
    }
    finally {
        # Même après un échec partiel : ce que nous venons d'écrire n'est pas un changement externe.
        Save-Manifest $P (Get-Tree $P.Source).Files
    }
    Write-Log $P 'Synchro OK'
}

# --- Watcher -----------------------------------------------------------------

function Test-Watcher($P) {
    if (-not (Test-Path -LiteralPath $P.WatcherLock)) { return $false }
    $lock = Open-Lock $P.WatcherLock 0
    if ($lock) { $lock.Dispose(); return $false }
    $true
}

function Start-Watcher($P) {
    if (Test-Watcher $P) { return 'déjà actif' }
    if (Test-Path -LiteralPath $P.StopFile) { Remove-Item -LiteralPath $P.StopFile }
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" run-watcher "{1}"' -f $PSCommandPath, $P.Workspace
    # Dossier de travail neutre : un watcher placé dans le workspace bloquerait cleanup.
    Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $arguments -WindowStyle Hidden -WorkingDirectory $env:SystemRoot
    $deadline = (Get-Date).AddSeconds(15)
    while (-not (Test-Watcher $P)) {
        if ((Get-Date) -ge $deadline) { throw "Le watcher n'a pas démarré. Journal : $($P.Log)" }
        Start-Sleep -Milliseconds 300
    }
    'démarré'
}

function Stop-Watcher($P) {
    [IO.File]::WriteAllText($P.StopFile, '')
    $lock = Open-Lock $P.WatcherLock 60
    if (-not $lock) { throw "Le watcher ne s'arrête pas. Réessayez ensuite." }
    $lock.Dispose()
    Remove-Item -LiteralPath $P.StopFile
}

function Invoke-Watcher($P) {
    # Attente courte : 'status' peut tenir le verrou un instant.
    $lock = Open-Lock $P.WatcherLock 5
    if (-not $lock) { return }
    try {
        Write-Log $P "Watcher démarré (PID $PID)"
        $previous = $null
        $pending = $true   # rattrape les changements faits pendant l'arrêt du watcher
        $lastChange = Get-Date
        while ((Test-Path -LiteralPath $P.StateFile) -and (Test-Path -LiteralPath $P.Workspace)) {
            $poll = 15
            try {
                $idle = Get-IdleMinutes $P
                $poll = [Math]::Max(1, [Math]::Min(15, $idle * 15))
                $current = (Get-Tree $P.Workspace).Files
                if ($previous -and @(Compare-Files $current $previous).Count) {
                    $pending = $true
                    $lastChange = Get-Date
                }
                $previous = $current
                if ($pending -and ((Get-Date) - $lastChange).TotalMinutes -ge $idle) {
                    if (@(Compare-Files $current (Read-Manifest $P)).Count) {
                        Invoke-WithSyncLock $P 0 { Sync-Project $P }
                    }
                    $pending = $false
                }
            }
            catch {
                Write-Log $P "ERREUR watcher : $($_.Exception.Message)"
                $lastChange = Get-Date   # nouvel essai après une période d'inactivité
            }
            $wake = (Get-Date).AddSeconds($poll)
            while ((Get-Date) -lt $wake) {
                if (Test-Path -LiteralPath $P.StopFile) { Write-Log $P 'Watcher arrêté'; return }
                Start-Sleep -Milliseconds 500
            }
        }
    }
    finally { $lock.Dispose() }
}

# --- Commandes ---------------------------------------------------------------

function Invoke-Init {
    $path = Get-FullPath $ProjectPath
    $drive = $path.Substring(0, 2)
    if (Test-Under $path "$drive\_vibe_work") { $p = Get-ReadyProject }
    else { $p = Get-Project $drive (Split-Path $path -Leaf) $path }

    if (Test-Path -LiteralPath $p.StateFile) {
        $known = (Get-Content -LiteralPath $p.StateFile -Raw -Encoding UTF8 | ConvertFrom-Json).source
        if ($known -ne $p.Source) { throw "Le nom '$($p.Name)' est déjà utilisé par $known. Lancez 'cleanup' sur ce projet d'abord." }
    }
    elseif (Test-Path -LiteralPath $p.Workspace) {
        throw "$($p.Workspace) existe déjà et n'a pas été créé par ce skill. Déplacez-le d'abord."
    }
    if (-not (Test-Path -LiteralPath $p.Source -PathType Container)) { throw "Dossier Dropbox introuvable : $($p.Source)" }
    [void][IO.Directory]::CreateDirectory($p.Dir)

    Invoke-WithSyncLock $p 60 {
        if ((Test-Path -LiteralPath $p.StateFile) -and (Test-Path -LiteralPath $p.Workspace)) {
            if ($IdleMinutes) { Save-State $p $IdleMinutes }
            Write-Output "Workspace existant réutilisé : $($p.Workspace)"
        }
        else {
            # Le clone est préparé à part : un clone partiel ne devient jamais un workspace synchronisable.
            $clone = "$($p.Dir)\clone"
            $tree = Get-Tree $p.Source
            Invoke-Robocopy $p $p.Source $clone (Get-MirrorOptions $p.Source $clone $tree.Links)
            # .git est copié sans filtre : une branche peut s'appeler 'dist' ou 'target'.
            foreach ($g in $tree.GitDirs) { Invoke-Robocopy $p "$($p.Source)\$g" "$clone\$g" @() }
            Save-Manifest $p $tree.Files
            Save-State $p $(if ($IdleMinutes) { $IdleMinutes } else { $DefaultIdleMinutes })
            [IO.Directory]::Move($clone, $p.Workspace)
            Write-Log $p 'Clone OK'
            Write-Output "Workspace créé : $($p.Workspace)"
        }
    }
    Write-Output "Watcher : $(Start-Watcher $p) (synchro après $(Get-IdleMinutes $p) min d'inactivité)"
}

function Invoke-Watch {
    $p = Get-ReadyProject
    if (-not (Test-Path -LiteralPath $p.Workspace)) { throw "Workspace absent : $($p.Workspace). Lancez 'init'." }
    if ($IdleMinutes) { Save-State $p $IdleMinutes }
    Write-Output "Watcher : $(Start-Watcher $p) (synchro après $(Get-IdleMinutes $p) min d'inactivité)"
}

function Invoke-SyncNow {
    $p = Get-ReadyProject
    Invoke-WithSyncLock $p 60 { Sync-Project $p -Overwrite:$Force }
    Write-Output "Synchronisé : $($p.Workspace) -> $($p.Source)"
}

function Invoke-Status {
    $p = Get-ReadyProject
    $hasWorkspace = Test-Path -LiteralPath $p.Workspace
    $pending = if ($hasWorkspace) { @(Compare-Files (Get-Tree $p.Workspace).Files (Read-Manifest $p)).Count } else { 'workspace absent' }
    Write-Output "Projet     : $($p.Name)"
    Write-Output "Dropbox    : $($p.Source)"
    Write-Output "Workspace  : $($p.Workspace)"
    Write-Output "Watcher    : $(if (Test-Watcher $p) { 'actif' } else { 'arrêté' })"
    Write-Output "Inactivité : $(Get-IdleMinutes $p) min"
    Write-Output "En attente : $pending fichier(s)"
    Write-Output "Journal    : $(Get-Content -LiteralPath $p.Log -Tail 1 -Encoding UTF8)"
}

function Invoke-Dedupe {
    if ($Apply -and $DryRun) { throw 'Choisissez -DryRun ou -Apply, pas les deux.' }
    $path = Get-FullPath $ProjectPath
    $p = Find-Project $path
    if (-not $p) { $p = Get-Project $path.Substring(0, 2) (Split-Path $path -Leaf) $path }
    # Aucun dossier exclu ici : Dropbox crée aussi des copies en conflit dans .git.
    $conflicts = (Get-Tree $p.Source @()).Conflicts
    $target = "$($p.Quarantine)\$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    $moved = 0; $kept = 0; $failed = 0
    foreach ($rel in $conflicts) {
        $original = $rel -replace '\s*\([^()\\]*(conflicted copy|copie en conflit)[^()\\]*\)', ''
        if ($original -eq $rel -or -not (Test-Path -LiteralPath "$($p.Source)\$original")) {
            $kept++
            Write-Output "CONSERVÉ (original introuvable) : $rel"
            continue
        }
        if (-not $Apply) { Write-Output "À DÉPLACER : $rel"; continue }
        try {
            [void][IO.Directory]::CreateDirectory((Split-Path "\\?\$target\$rel"))
            [IO.File]::Move("\\?\$($p.Source)\$rel", "\\?\$target\$rel")
            $moved++
            Write-Output "DÉPLACÉ : $rel"
        }
        catch { $failed++; Write-Output "ÉCHEC : $rel ($($_.Exception.Message))" }
    }
    if ($Apply) { Write-Output "$moved déplacé(s), $kept conservé(s), $failed échec(s). Quarantaine : $target" }
    else { Write-Output "Simulation : $($conflicts.Count - $kept) à déplacer, $kept conservé(s). Rien n'a été modifié. Ajoutez -Apply pour agir." }
    if ($failed) { throw "$failed copie(s) en conflit n'ont pas pu être déplacées." }
}

# Dépôts .git dont le contenu local n'est pas dans Dropbox. 'index' change à chaque 'git status'.
function Get-UnsavedGitDirs($P) {
    foreach ($g in (Get-Tree $P.Workspace).GitDirs) {
        $local = (Get-Tree "$($P.Workspace)\$g" @()).Files
        $local.Remove('index')
        $remote = @{}
        if (Test-Path -LiteralPath "$($P.Source)\$g") { $remote = (Get-Tree "$($P.Source)\$g" @()).Files }
        if (@($local.get_Keys() | Where-Object { $local[$_] -ne $remote[$_] }).Count) { $g }
    }
}

function Invoke-Cleanup {
    if ($IncludeGit -and $DiscardGit) { throw 'Choisissez -IncludeGit ou -DiscardGit, pas les deux.' }
    $p = Get-ReadyProject
    Invoke-WithSyncLock $p 60 {
        $wasActive = Test-Watcher $p
        try {
            if ($wasActive) { Stop-Watcher $p }
            Sync-Project $p -Overwrite:$Force

            $tree = Get-Tree $p.Workspace
            $unsaved = @(Compare-Files $tree.Files (Read-Manifest $p)) + @($tree.Links) + @($tree.Conflicts)
            if ($unsaved.Count) {
                throw "Éléments du workspace absents de Dropbox (modification en cours, lien ou copie en conflit) :`n  $(($unsaved | Select-Object -First 10) -join "`n  ")"
            }
            $git = @(Get-UnsavedGitDirs $p)
            if ($git.Count -and $IncludeGit) {
                foreach ($g in $git) {
                    if (Test-Path -LiteralPath "$($p.Source)\$g") {
                        $backup = "$($p.Quarantine)\$(Get-Date -Format 'yyyyMMdd-HHmmss')\$g"
                        [void][IO.Directory]::CreateDirectory((Split-Path $backup))
                        [IO.Directory]::Move("$($p.Source)\$g", $backup)
                        Write-Output "Ancien $g de Dropbox gardé dans : $backup"
                    }
                    Invoke-Robocopy $p "$($p.Workspace)\$g" "$($p.Source)\$g" @()
                }
            }
            elseif ($git.Count -and -not $DiscardGit) {
                throw "Historique git local non sauvegardé dans Dropbox : $($git -join ', '). Relancez avec -IncludeGit (le copier) ou -DiscardGit (l'abandonner, par exemple après un push)."
            }

            # Renommage avant suppression : si un fichier est verrouillé, rien n'est supprimé.
            try { [IO.Directory]::Move($p.Workspace, "$($p.Dir)\deleting-$([guid]::NewGuid().ToString('N'))") }
            catch { throw "Workspace utilisé par un autre programme (terminal, éditeur, serveur) : fermez-le puis relancez. $($_.Exception.Message)" }
            Remove-Item -LiteralPath $p.StateFile
        }
        catch {
            $failure = $_
            Write-Log $p "ERREUR cleanup : $($failure.Exception.Message)"
            if ($wasActive) { [void](Start-Watcher $p) }
            throw "Cleanup annulé, workspace conservé. $($failure.Exception.Message)"
        }
    }
    Remove-Tree $p.Dir
    Write-Output "Workspace supprimé. Copie de référence : $($p.Source)"
}

# Hook UserPromptSubmit : silencieux si tout va bien, ne bloque jamais le prompt.
function Invoke-Hook {
    try {
        $reader = New-Object IO.StreamReader ([Console]::OpenStandardInput()), ([Text.Encoding]::UTF8)
        $cwd = ($reader.ReadToEnd() | ConvertFrom-Json).cwd
        if ($cwd -notmatch '^[A-Za-z]:[\\/].') { return }
        $p = Find-Project (Get-FullPath $cwd)
        if ($p -and (Test-Path -LiteralPath $p.Workspace)) { [void](Start-Watcher $p) }
    }
    catch { @{ systemMessage = "dropbox-mirror-guard : $($_.Exception.Message)" } | ConvertTo-Json -Compress }
}

try {
    switch ($Command) {
        'init' { Invoke-Init }
        'watch' { Invoke-Watch }
        'sync-now' { Invoke-SyncNow }
        'status' { Invoke-Status }
        'dedupe' { Invoke-Dedupe }
        'cleanup' { Invoke-Cleanup }
        'hook' { Invoke-Hook }
        'run-watcher' { Invoke-Watcher (Get-ReadyProject) }
    }
    exit 0
}
catch {
    [Console]::Error.WriteLine("ERREUR : $($_.Exception.Message)")
    exit 1
}
