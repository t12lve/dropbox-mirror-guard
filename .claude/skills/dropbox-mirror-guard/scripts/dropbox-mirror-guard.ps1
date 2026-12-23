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
$ConflictRegex = 'conflicted copy|copie en conflit'
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch { }

# --- Projets et état ---------------------------------------------------------

function Get-Project([string]$Drive, [string]$Name, [string]$Source) {
    $guard = "$Drive\_vibe_work\.dropbox-mirror-guard"
    $dir = "$guard\projects\$Name"
    [pscustomobject]@{
        Name = $Name; Source = $Source; Workspace = "$Drive\_vibe_work\$Name"
        Dir = $dir; StateFile = "$dir\state.json"; Manifest = "$dir\manifest.txt"
        Log = "$dir\guard.log"; ErrorFile = "$dir\last-error.txt"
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
        # Un autre projet supprimé au même instant, ou abîmé, ne doit pas bloquer celui-ci.
        try { $state = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { continue }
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

# Dropbox ou un antivirus tient parfois un fichier un instant : trois essais, comme robocopy /R:2 /W:2.
function Invoke-Retry([scriptblock]$Action) {
    for ($attempt = 1; ; $attempt++) {
        try { & $Action; return }
        catch { if ($attempt -ge 3) { throw }; Start-Sleep -Seconds 2 }
    }
}

function Write-Atomic([string]$Path, [string[]]$Lines) {
    [IO.File]::WriteAllLines("$Path.tmp", $Lines)
    if ([IO.File]::Exists($Path)) { Invoke-Retry { [IO.File]::Replace("$Path.tmp", $Path, [NullString]::Value) } }
    else { [IO.File]::Move("$Path.tmp", $Path) }
}

function Save-State($P, [double]$Idle) {
    Write-Atomic $P.StateFile @(@{ source = $P.Source; idleMinutes = $Idle } | ConvertTo-Json)
}

function Write-Log($P, [string]$Message) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $($Message -replace '\s*\r?\n\s*', ' | ')"
    try { Add-Content -LiteralPath $P.Log -Value $line -Encoding UTF8 } catch { }
}

# Erreur de synchro non résolue, montrée par 'status' et par le hook. Effacée à la synchro réussie suivante.
function Get-LastError($P) {
    if (Test-Path -LiteralPath $P.ErrorFile) { [IO.File]::ReadAllText($P.ErrorFile) }
}

function Set-LastError($P, [string]$Message) {
    if ((Get-LastError $P) -eq $Message) { return }
    [IO.File]::WriteAllText($P.ErrorFile, $Message)
    Write-Log $P "ERREUR : $Message"
}

function Clear-LastError($P) {
    if (Test-Path -LiteralPath $P.ErrorFile) { Remove-Item -LiteralPath $P.ErrorFile }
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

# Jonction ou lien symbolique vers un dossier. L'attribut ne suffit pas : Dropbox le pose sur tout ce qu'il gère.
function Test-Link([IO.DirectoryInfo]$Dir) {
    ($Dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $Dir.LinkType
}

# Lien symbolique vers un fichier. Dropbox peut retarder de 2 secondes chaque ouverture d'un fichier, et LinkType
# l'ouvre : le type est donc lu dans le dossier parent, et seulement pour un fichier vide qui a l'attribut.
function Test-FileLink([IO.FileInfo]$File) {
    if ($File.Length -or -not ($File.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    if (-not ('DropboxMirrorGuard.Native' -as [type])) {
        Add-Type -Namespace DropboxMirrorGuard -Name Native -MemberDefinition '
            [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode, Pack = 4)]
            struct FindData {
                public uint Attributes; public long Created, Accessed, Written; public uint SizeHigh, SizeLow, Tag, Reserved;
                [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
                [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string ShortName;
            }
            [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
            static extern IntPtr FindFirstFileW(string path, out FindData data);
            [DllImport("kernel32.dll")]
            static extern bool FindClose(IntPtr handle);
            public static bool IsSymbolicLink(string path) {
                FindData data;
                IntPtr handle = FindFirstFileW(path, out data);
                if (handle == new IntPtr(-1)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                FindClose(handle);
                return data.Tag == 0xA000000C;
            }'
    }
    [DropboxMirrorGuard.Native]::IsSymbolicLink($File.FullName)
}

function Get-Parent([string]$Relative) { $Relative.Substring(0, [Math]::Max(0, $Relative.LastIndexOf('\'))) }

# Ne descend ni dans les dossiers exclus ni dans les liens.
function Get-Tree([string]$Root, [string[]]$Exclude = $ExcludedDirs) {
    $base = "\\?\$Root"
    $files = New-Object Collections.Hashtable ([StringComparer]::OrdinalIgnoreCase)
    $dirs = New-Object Collections.Hashtable ([StringComparer]::OrdinalIgnoreCase)
    $links = New-Object Collections.Generic.List[string]
    $skipped = New-Object Collections.Generic.List[string]
    $gitDirs = New-Object Collections.Generic.List[string]
    $conflicts = New-Object Collections.Generic.List[string]
    $stack = New-Object Collections.Generic.Stack[IO.DirectoryInfo]
    $stack.Push((New-Object IO.DirectoryInfo $base))
    while ($stack.Count) {
        foreach ($e in $stack.Pop().EnumerateFileSystemInfos()) {
            $rel = $e.FullName.Substring($base.Length + 1)
            if ($e -is [IO.DirectoryInfo]) {
                $isLink = Test-Link $e
                if ($Exclude -contains $e.Name) {
                    $skipped.Add($rel)
                    if ($e.Name -eq '.git' -and -not $isLink) { $gitDirs.Add($rel) }
                }
                elseif ($isLink) { $links.Add($rel) }
                else { $dirs[$rel] = $true; $stack.Push($e) }
            }
            elseif ($e.Name -match $ConflictRegex) { $conflicts.Add($rel) }
            elseif (-not $e.Length -and (Test-FileLink $e)) { $links.Add($rel) }
            else { $files[$rel] = "$($e.Length)|$($e.LastWriteTimeUtc.Ticks)" }
        }
    }
    [pscustomobject]@{ Files = $files; Dirs = $dirs; Links = $links; Skipped = $skipped; GitDirs = $gitDirs; Conflicts = $conflicts }
}

# Chemins relatifs absents d'un côté, ou différents (taille ou date).
function Compare-Files([hashtable]$A, [hashtable]$B) {
    foreach ($k in $A.get_Keys()) { if ($A[$k] -ne $B[$k]) { $k } }
    foreach ($k in $B.get_Keys()) { if (-not $A.ContainsKey($k)) { $k } }
}

# Changements d'un côté depuis la dernière synchro, que l'autre côté n'a pas.
function Get-Changes([hashtable]$Files, [hashtable]$Other, [hashtable]$Base) {
    foreach ($k in @(Compare-Files $Files $Base)) { if ($Files[$k] -ne $Other[$k]) { $k } }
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

# Supprime un dossier sans jamais suivre un lien. Relançable après un échec partiel.
# -KeepHidden garde ce que l'autre côté ne voit pas et qui ne se régénère pas :
# liens, dépôts .git et copies en conflit.
function Remove-Tree([string]$Path, [switch]$KeepHidden) {
    $dir = New-Object IO.DirectoryInfo "\\?\$Path"
    foreach ($e in $dir.GetFileSystemInfos()) {
        if ($e -is [IO.DirectoryInfo]) {
            $isLink = Test-Link $e
            if ($KeepHidden -and ($isLink -or $e.Name -eq '.git')) { continue }
            if ($isLink) { [IO.Directory]::Delete($e.FullName, $false) }
            else { Remove-Tree "$Path\$($e.Name)" -KeepHidden:($KeepHidden -and $ExcludedDirs -notcontains $e.Name) }
        }
        elseif ($KeepHidden -and ($e.Name -match $ConflictRegex -or (Test-FileLink $e))) { continue }
        else {
            if ($e.IsReadOnly) { $e.IsReadOnly = $false }
            $e.Delete()
        }
    }
    if ($KeepHidden -and $dir.GetFileSystemInfos().Count) { return }
    if ($dir.Attributes -band [IO.FileAttributes]::ReadOnly) { $dir.Attributes = 'Directory' }
    [IO.Directory]::Delete($dir.FullName, $false)
}

# --- Copie -------------------------------------------------------------------

function Invoke-Robocopy($P, [string]$From, [string]$To, [string[]]$Options) {
    $log = "$($P.Dir)\robocopy.log"
    # /MT:128 partage l'attente quand Dropbox retarde chaque ouverture. Mesuré : 139 fichiers en 9 s, contre 3 s par fichier.
    & "$env:SystemRoot\System32\robocopy.exe" $From $To /MIR /XJ /MT:128 /R:2 /W:2 /NP "/UNILOG:$log" @Options | Out-Null
    $code = $LASTEXITCODE
    if ($code -ge 8) { throw "robocopy a échoué (code $code), un fichier est peut-être verrouillé. Détail : $log" }
}

# Refuse si un élément de l'autre côté prend la place d'un élément que la synchro ne touche jamais.
function Assert-NoClash($FromTree, $ToTree, [string]$To) {
    foreach ($rel in @($ToTree.Links) + @($ToTree.Skipped) + @($ToTree.Conflicts)) {
        $taken = $FromTree.Dirs.ContainsKey($rel)
        for ($path = $rel; $path -and -not $taken; $path = Get-Parent $path) { $taken = $FromTree.Files.ContainsKey($path) }
        if ($taken) { throw "Conflit de nom sur '$rel'. La synchro ne touche jamais un lien, un dossier exclu ou une copie en conflit, et l'autre côté a un autre élément à cet endroit. Déplacez cet élément, puis relancez : $To\$rel" }
    }
}

# Miroir de $From vers $To. robocopy /MIR ne protège pas tout : quand il purge un dossier, ou le remplace par un
# fichier, il ignore /XD, /XF et /XJ pour son contenu et vide la cible des jonctions, même hors du projet.
function Copy-Mirror($P, $FromTree, [string]$From, $ToTree, [string]$To) {
    Assert-NoClash $FromTree $ToTree $To
    # Les dossiers en trop sont retirés ici, sans suivre les liens, puis exclus de la purge.
    $extra = @(foreach ($rel in $ToTree.Dirs.get_Keys()) {
        $parent = Get-Parent $rel
        $isTopmost = -not $parent -or $FromTree.Dirs.ContainsKey($parent)
        if ($isTopmost -and -not $FromTree.Dirs.ContainsKey($rel) -and $FromTree.Links -notcontains $rel) { $rel }
    })
    foreach ($rel in $extra) { Invoke-Retry { Remove-Tree "$To\$rel" -KeepHidden } }

    $links = @(foreach ($l in @($FromTree.Links) + @($ToTree.Links)) { "$From\$l"; "$To\$l" })
    $removed = @(foreach ($rel in $extra) { "$To\$rel" })
    Invoke-Robocopy $P $From $To (@('/XD') + $ExcludedDirs + $links + $removed + @('/XF') + $ConflictPatterns + $links)
}

# Workspace -> Dropbox. À appeler sous le verrou de synchro.
function Sync-Project($P, [switch]$Overwrite) {
    try {
        if (-not (Test-Path -LiteralPath $P.Workspace)) { throw "Workspace absent : $($P.Workspace). Rien n'a été synchronisé." }
        if (-not (Test-Path -LiteralPath $P.Source)) { throw "Dossier Dropbox absent : $($P.Source). Rien n'a été synchronisé." }
        $local = Get-Tree $P.Workspace
        $remote = Get-Tree $P.Source
        $base = Read-Manifest $P
        if ($local.Files.get_Count() -eq 0 -and $base.get_Count() -gt 0) {
            throw "Workspace vide : synchro refusée, elle effacerait le projet dans Dropbox."
        }
        $incoming = @(Get-Changes $remote.Files $local.Files $base)
        if ($incoming.Count -and -not $Overwrite) {
            $advice = if (@(Get-Changes $local.Files $remote.Files $base).Count) { 'Reportez ces changements dans le workspace, ou utilisez -Force pour les écraser.' }
            else { "Le workspace n'a rien de nouveau : lancez 'init' pour les récupérer." }
            throw "Dropbox a changé depuis la dernière synchro ($($incoming.Count) fichier(s)) :`n  $(($incoming | Select-Object -First 10) -join "`n  ")`n$advice"
        }
        # Avant le bloc suivant : un refus ne doit pas mettre à jour le manifeste.
        Assert-NoClash $local $remote $P.Source
        try { Copy-Mirror $P $local $P.Workspace $remote $P.Source }
        finally {
            # Même après un échec partiel : ce que nous venons d'écrire n'est pas un changement externe.
            Save-Manifest $P (Get-Tree $P.Source).Files
        }
    }
    catch {
        Set-LastError $P $_.Exception.GetBaseException().Message
        throw
    }
    Clear-LastError $P
    Write-Log $P 'Synchro OK'
}

# Dropbox -> workspace existant, seulement si le workspace n'a rien à perdre. Sous le verrou de synchro.
function Update-Workspace($P) {
    $local = Get-Tree $P.Workspace
    $remote = Get-Tree $P.Source
    $base = Read-Manifest $P
    $incoming = @(Get-Changes $remote.Files $local.Files $base)
    if (-not $incoming.Count) { return }
    if ($remote.Files.get_Count() -eq 0) {
        Write-Output "ATTENTION : le dossier Dropbox est vide. Le workspace est conservé. Pour le renvoyer vers Dropbox : sync-now -Force."
        return
    }
    if (@(Get-Changes $local.Files $remote.Files $base).Count) {
        Write-Output "ATTENTION : Dropbox et le workspace ont changé tous les deux. Rien n'a été copié. Fichiers changés dans Dropbox :`n  $(($incoming | Select-Object -First 10) -join "`n  ")"
        return
    }
    Copy-Mirror $P $remote $P.Source $local $P.Workspace
    Save-Manifest $P $remote.Files
    Clear-LastError $P
    Write-Log $P "Workspace mis à jour depuis Dropbox ($($incoming.Count) fichier(s))"
    Write-Output "Mis à jour depuis Dropbox : $($incoming.Count) fichier(s). L'historique .git local n'est pas modifié."
}

# --- Watcher -----------------------------------------------------------------

# Notification Windows native. Sans effet si le système ne les permet pas.
function Show-Notification($P, [string]$Message) {
    try {
        [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $xml = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent('ToastText02')
        $text = $xml.GetElementsByTagName('text')
        [void]$text.Item(0).AppendChild($xml.CreateTextNode("Dropbox n'est pas à jour : $($P.Name)"))
        [void]$text.Item(1).AppendChild($xml.CreateTextNode($Message))
        $toast = New-Object Windows.UI.Notifications.ToastNotification $xml
        $toast.Group = 'dropbox-mirror-guard'
        $toast.Tag = $P.Name.Substring(0, [Math]::Min(64, $P.Name.Length))
        $app = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($app).Show($toast)
    }
    catch { Write-Log $P "Notification impossible : $($_.Exception.GetBaseException().Message)" }
}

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
    try {
        $lock = Open-Lock $P.WatcherLock 60
        if (-not $lock) { throw "Le watcher ne s'arrête pas. Réessayez ensuite." }
        $lock.Dispose()
    }
    finally { Remove-Item -LiteralPath $P.StopFile }
}

function Invoke-Watcher($P) {
    # Attente courte : 'status' peut tenir le verrou un instant.
    $lock = Open-Lock $P.WatcherLock 5
    if (-not $lock) { return }
    try {
        Write-Log $P "Watcher démarré (PID $PID)"
        $previous = $null; $lastMessage = $null; $notified = $null
        $pending = $true   # rattrape les changements faits pendant l'arrêt du watcher
        $lastChange = Get-Date
        while (Test-Path -LiteralPath $P.Workspace) {
            $poll = 15
            try {
                $idle = Get-IdleMinutes $P
                $scan = [Diagnostics.Stopwatch]::StartNew()
                $current = (Get-Tree $P.Workspace).Files
                # Grand projet : les parcours s'espacent pour occuper au plus 5 % du temps.
                $poll = [Math]::Max([Math]::Max(1, [Math]::Min(15, $idle * 15)), 20 * $scan.Elapsed.TotalSeconds)
                if ($previous -and @(Compare-Files $current $previous).Count) {
                    $pending = $true
                    $lastChange = Get-Date
                }
                $previous = $current
                $lastMessage = $null
                if ($pending -and ((Get-Date) - $lastChange).TotalMinutes -ge $idle) {
                    if (@(Compare-Files $current (Read-Manifest $P)).Count) {
                        # Verrou pris : une commande manuelle est en cours, nouvel essai au prochain passage.
                        $sync = Open-Lock $P.SyncLock 0
                        if ($sync) {
                            try { Sync-Project $P } finally { $sync.Dispose() }
                            $pending = $false
                        }
                    }
                    else { Clear-LastError $P; $pending = $false }
                    if (-not $pending) { $notified = $null }
                }
            }
            catch {
                $message = $_.Exception.GetBaseException().Message
                # Un dossier supprimé pendant le parcours est normal. La même erreur deux fois de suite ne l'est pas.
                if ($message -eq $lastMessage) { Set-LastError $P $message }
                $lastMessage = $message
                if ((Get-LastError $P) -eq $message -and $notified -ne $message) {
                    Show-Notification $P $message
                    $notified = $message
                }
                $pending = $true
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
            Update-Workspace $p
        }
        else {
            # Le clone est préparé à part : un clone partiel ne devient jamais un workspace synchronisable.
            $clone = "$($p.Dir)\clone"
            [void][IO.Directory]::CreateDirectory($clone)
            $tree = Get-Tree $p.Source
            Write-Output "Copie de $($tree.Files.get_Count()) fichier(s) depuis Dropbox..."
            Copy-Mirror $p $tree $p.Source (Get-Tree $clone) $clone
            # .git est copié sans filtre : une branche peut s'appeler 'dist' ou 'target'.
            foreach ($g in $tree.GitDirs) { Invoke-Robocopy $p "$($p.Source)\$g" "$clone\$g" @() }
            Save-Manifest $p $tree.Files
            Save-State $p $(if ($IdleMinutes) { $IdleMinutes } else { $DefaultIdleMinutes })
            [IO.Directory]::Move($clone, $p.Workspace)
            Clear-LastError $p
            Write-Log $p 'Clone OK'
            Write-Output "Workspace créé : $($p.Workspace)"
            if ($tree.Links.Count) { Write-Output "ATTENTION : liens de Dropbox non copiés dans le workspace : $(($tree.Links | Select-Object -First 10) -join ', ')" }
        }
    }
    Write-Output "Watcher : $(Start-Watcher $p) (synchro après $(Get-IdleMinutes $p) min d'inactivité)"
}

# Redémarre toujours le watcher : c'est aussi la façon d'appliquer une mise à jour du script.
function Invoke-Watch {
    $p = Get-ReadyProject
    if (-not (Test-Path -LiteralPath $p.Workspace)) { throw "Workspace absent : $($p.Workspace). Lancez 'init'." }
    if ($IdleMinutes) { Save-State $p $IdleMinutes }
    if (Test-Watcher $p) { Stop-Watcher $p }
    Write-Output "Watcher : $(Start-Watcher $p) (synchro après $(Get-IdleMinutes $p) min d'inactivité)"
}

function Invoke-SyncNow {
    $p = Get-ReadyProject
    Invoke-WithSyncLock $p 60 { Sync-Project $p -Overwrite:$Force }
    Write-Output "Synchronisé : $($p.Workspace) -> $($p.Source)"
}

function Invoke-Status {
    $p = Get-ReadyProject
    Write-Output "Projet     : $($p.Name)"
    Write-Output "Dropbox    : $($p.Source)"
    Write-Output "Workspace  : $($p.Workspace)"
    Write-Output "Watcher    : $(if (Test-Watcher $p) { 'actif' } else { 'arrêté' })"
    Write-Output "Inactivité : $(Get-IdleMinutes $p) min"
    if ((Test-Path -LiteralPath $p.Workspace) -and (Test-Path -LiteralPath $p.Source)) {
        $local = (Get-Tree $p.Workspace).Files
        $remote = (Get-Tree $p.Source).Files
        $base = Read-Manifest $p
        Write-Output "À envoyer  : $(@(Get-Changes $local $remote $base).Count) fichier(s)"
        Write-Output "À recevoir : $(@(Get-Changes $remote $local $base).Count) fichier(s)"
    }
    else { Write-Output "ATTENTION  : le workspace ou le dossier Dropbox est absent." }
    Write-Output "Journal    : $(Get-Content -LiteralPath $p.Log -Tail 1 -Encoding UTF8)"
    $problem = Get-LastError $p
    if ($problem) { Write-Output "BLOQUÉ     : $problem" }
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
        $original = $rel -replace "\s*\([^()\\]*($ConflictRegex)[^()\\]*\)", ''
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
        catch { $failed++; Write-Output "ÉCHEC : $rel ($($_.Exception.GetBaseException().Message))" }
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
            $savedLinks = (Get-Tree $p.Source).Links
            $unsaved = @(Compare-Files $tree.Files (Read-Manifest $p)) + @($tree.Links | Where-Object { $savedLinks -notcontains $_ }) + @($tree.Conflicts)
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
            catch { throw "Workspace utilisé par un autre programme (terminal, éditeur, serveur) : fermez-le puis relancez. $($_.Exception.GetBaseException().Message)" }
            Remove-Item -LiteralPath $p.StateFile
        }
        catch {
            $failure = $_.Exception.GetBaseException().Message
            Write-Log $p "Cleanup annulé : $failure"
            if ($wasActive) { [void](Start-Watcher $p) }
            throw "Cleanup annulé, workspace conservé. $failure"
        }
    }
    try { Invoke-Retry { Remove-Tree $p.Dir } }
    catch { throw "Dropbox est à jour, mais la suppression locale est incomplète. Supprimez ce dossier à la main : $($p.Dir). $($_.Exception.GetBaseException().Message)" }
    Write-Output "Workspace supprimé. Copie de référence : $($p.Source)"
}

# Hook UserPromptSubmit : silencieux si tout va bien, ne bloque jamais le prompt.
function Invoke-Hook {
    $reply = @{}
    try {
        $reader = New-Object IO.StreamReader ([Console]::OpenStandardInput()), ([Text.Encoding]::UTF8)
        $cwd = ($reader.ReadToEnd() | ConvertFrom-Json).cwd
        if ($cwd -notmatch '^[A-Za-z]:[\\/].') { return }
        $cwd = Get-FullPath $cwd
        $p = Find-Project $cwd
        if (-not $p -or -not (Test-Path -LiteralPath $p.Workspace)) { return }
        [void](Start-Watcher $p)
        $problem = Get-LastError $p
        if ($problem) { $reply.systemMessage = "dropbox-mirror-guard : synchro bloquée pour $($p.Name). $problem" }
        if (-not (Test-Under $cwd $p.Workspace)) {
            $reply.hookSpecificOutput = @{
                hookEventName = 'UserPromptSubmit'
                additionalContext = "dropbox-mirror-guard : ce dossier est la copie Dropbox de $($p.Name). Faites les modifications dans le workspace local : $($p.Workspace)"
            }
        }
    }
    catch { $reply.systemMessage = "dropbox-mirror-guard : $($_.Exception.GetBaseException().Message)" }
    if ($reply.Count) { $reply | ConvertTo-Json -Compress }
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
    [Console]::Error.WriteLine("ERREUR : $($_.Exception.GetBaseException().Message)")
    exit 1
}
