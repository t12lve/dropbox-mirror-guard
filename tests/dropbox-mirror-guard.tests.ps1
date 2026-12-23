# Tests de bout en bout sur des projets factices. Les groupes tournent en parallèle, chacun dans son processus.
# Usage : powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\dropbox-mirror-guard.tests.ps1
param(
    [string]$Groups,                     # liste séparée par des virgules ; vide = tous
    [string]$FixtureRoot = $env:TEMP,    # peut être un vrai dossier Dropbox
    [string]$Child                       # interne : exécute un groupe dans ce processus
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding $false
$FixtureRoot = [IO.Path]::GetFullPath($FixtureRoot).TrimEnd('\')
$repo = Split-Path $PSScriptRoot
$skill = "$repo\.claude\skills\dropbox-mirror-guard"
$script = "$skill\scripts\dropbox-mirror-guard.ps1"
$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$root = "$($FixtureRoot.Substring(0, 2))\_vibe_work"
$guardRoot = "$root\.dropbox-mirror-guard"

$id = [guid]::NewGuid().ToString('N').Substring(0, 8)
$name = "DMG Test é $id"
$fixture = "$FixtureRoot\dmg-$id"
$source = "$fixture\Dropbox\$name"
$outside = "$fixture\hors-projet"
$work = "$root\$name"
$state = "$guardRoot\projects\$name"
$quarantine = "$guardRoot\quarantine\$name"
$deep = 'long\' + ((1..5 | ForEach-Object { 'd' * 60 }) -join '\')   # dépasse 260 caractères
$script:failures = 0
$script:links = @()

function Check([string]$Label, [bool]$Ok) {
    if ($Ok) { "  OK     $Label" } else { $script:failures++; "  ECHEC  $Label`n$script:out" }
}
function Guard {
    $ErrorActionPreference = 'Continue'
    $script:out = & $ps -NoProfile -ExecutionPolicy Bypass -File $script @args 2>&1 | Out-String
    $script:code = $LASTEXITCODE
}
function Hook([string]$Cwd) {
    # JSON en ASCII : le pipe de PowerShell 5.1 n'émet pas d'UTF-8.
    $json = (@{ cwd = $Cwd } | ConvertTo-Json -Compress).Replace('é', '\u00e9')
    $script:out = ($json | & $ps -NoProfile -ExecutionPolicy Bypass -File $script hook | Out-String).Trim()
    $script:code = $LASTEXITCODE
}
function Put([string]$Path, [string]$Text) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Path))
    [IO.File]::WriteAllText($Path, $Text)
}
function Text([string]$Path) { if (Has $Path) { [IO.File]::ReadAllText($Path) } }
function Has([string]$Path) { Test-Path -LiteralPath $Path }
function Link([string]$Path, [string]$Target) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Path))
    [void](New-Item -ItemType Junction -Path $Path -Target $Target)
    $script:links += $Path
}
function Symlink([string]$Path, [string]$Target) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Path))
    [void](New-Item -ItemType SymbolicLink -Path $Path -Target $Target)
    $script:links += $Path
}
function IsLink([string]$Path) { [bool](Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue).LinkType }
function Watchers { Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like "*run-watcher*$id*" } }
function WaitFor([scriptblock]$Condition, [int]$Seconds) {
    $end = (Get-Date).AddSeconds($Seconds)
    while (-not (& $Condition)) { if ((Get-Date) -ge $end) { return $false }; Start-Sleep -Milliseconds 300 }
    $true
}
function New-Project {
    Put "$source\a.txt" 'a'; Put "$source\src\b.txt" 'b'; Put "$source\old.txt" 'old'; Put "$source\keys" 'k'
    Put "$source\plat\p.txt" 'p'
    Put "$source\node_modules\m.js" 'm'; Put "$source\dist\d.js" 'd'
    Put "$source\.git\HEAD" 'ref'; Put "$source\.git\refs\heads\dist\x" '1'
    Put "$source\a (PC de Léa's conflicted copy 2026-01-02).txt" 'autre'
    Put "$source\src\b (Copie en conflit de Léa 2026-01-02).txt" 'autre'
    Put "$source\seul (conflicted copy).txt" 'unique'
    Put "$outside\racine\precieux.txt" 'p'; Put "$outside\cache\precieux.txt" 'p'
    Link "$source\lien" "$outside\racine"
    Link "$source\.cache" "$outside\cache"
    Guard init $source -IdleMinutes 60
}

$tests = [ordered]@{
    statique = {
        $errors = $null
        [void][Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$errors)
        Check 'ParseFile sans erreur' ($errors.Count -eq 0)
        $prints = foreach ($copy in $skill, "$repo\.agent\skills\dropbox-mirror-guard") {
            (Get-ChildItem -LiteralPath $copy -Recurse -File | Sort-Object FullName | ForEach-Object { $_.FullName.Substring($copy.Length) + [IO.File]::ReadAllText($_.FullName) }) -join "`n"
        }
        Check 'copies .claude et .agent identiques' ($prints[0] -and $prints[0] -eq $prints[1])
        $hook = (Get-Content "$skill\assets\settings.local.json" -Raw | ConvertFrom-Json).hooks.UserPromptSubmit[0].hooks[0]
        Check 'snippet du hook valide' ($hook.type -eq 'command' -and $hook.command -match 'dropbox-mirror-guard\.ps1" hook$')
        Check 'frontmatter de SKILL.md' ((Get-Content "$skill\SKILL.md" -Raw -Encoding UTF8) -match '(?s)^---\r?\nname: dropbox-mirror-guard\r?\ndescription: \S.*?\r?\n---')
    }
    init = {
        Put "$state\clone\a.txt" 'copie interrompue'; Put "$state\clone\reste\x.txt" 'x'
        New-Project
        Check 'code 0' ($code -eq 0)
        Check 'clone interrompu : repris et complété' ((Text "$work\a.txt") -eq 'a' -and -not (Has "$work\reste"))
        Check 'fichiers clonés' ((Has "$work\a.txt") -and (Has "$work\src\b.txt") -and (Has "$work\keys"))
        Check '.git complet, même une branche nommée dist' (Has "$work\.git\refs\heads\dist\x")
        Check 'dossiers lourds, conflits et liens non clonés' (-not ((Has "$work\node_modules") -or (Has "$work\dist") -or (Has "$work\.cache") -or (Has "$work\lien") -or (Has "$work\seul (conflicted copy).txt")))
        Put "$work\a.txt" 'modifié'
        Guard init $source
        Check 'second init : modification locale gardée' ($code -eq 0 -and (Text "$work\a.txt") -eq 'modifié')
        $first = @(Watchers)
        Check 'un seul watcher' ($first.Count -eq 1)
        Guard watch $source
        $second = @(Watchers)
        Check 'watch redémarre le watcher, toujours seul' ($code -eq 0 -and $second.Count -eq 1 -and $second[0].ProcessId -ne $first[0].ProcessId)
        Put "$fixture\autre\$name\z.txt" 'z'
        Guard init "$fixture\autre\$name"
        Check 'homonyme refusé' ($code -eq 1)
    }
    synchro = {
        Put "\\?\$source\$deep\f.txt" 'x'
        New-Project
        Check 'chemin de plus de 260 caractères cloné' ([IO.File]::Exists("\\?\$work\$deep\f.txt"))
        [IO.Directory]::Delete("\\?\$work\long", $true)
        Put "$work\a.txt" 'modifié'; Put "$work\nouveau.txt" 'n'; [IO.File]::Delete("$work\old.txt"); Put "$work\node_modules\local.js" 'l'
        [IO.File]::Delete("$work\src\b.txt"); Put "$work\src\b.txt\c.txt" 'c'
        [IO.Directory]::Delete("$work\plat", $true); Put "$work\plat" 'fichier'
        Guard sync-now $source
        Check 'code 0' ($code -eq 0)
        Check 'modification, ajout et suppression propagés' ((Text "$source\a.txt") -eq 'modifié' -and (Has "$source\nouveau.txt") -and -not (Has "$source\old.txt"))
        Check 'dossier au chemin long supprimé' (-not (Has "$source\long"))
        Check 'fichier devenu dossier, dossier devenu fichier' ((Text "$source\src\b.txt\c.txt") -eq 'c' -and (Text "$source\plat") -eq 'fichier')
        Check 'dossiers exclus de Dropbox intacts' ((Has "$source\node_modules\m.js") -and (Has "$source\dist\d.js") -and -not (Has "$source\node_modules\local.js"))
        Check 'copies en conflit intactes' ((Has "$source\seul (conflicted copy).txt") -and (Has "$source\src\b (Copie en conflit de Léa 2026-01-02).txt"))
        Check 'jonctions et leurs cibles intactes' ((Has "$source\lien") -and (Has "$source\.cache") -and (Has "$outside\racine\precieux.txt") -and (Has "$outside\cache\precieux.txt"))
        Get-ChildItem -LiteralPath $work -Force | Remove-Item -Recurse -Force
        Guard sync-now $source -Force
        Check 'workspace vidé : synchro refusée, Dropbox intact' ($code -eq 1 -and (Text "$source\a.txt") -eq 'modifié')
    }
    dossiers = {
        # Dossiers supprimés du workspace, dont la copie Dropbox contient des éléments que le workspace ne voit pas.
        foreach ($t in 'A', 'B', 'C') { Put "$outside\$t\precieux.txt" 'p' }
        Put "$source\vieux\ancien.txt" 'x'; Put "$source\vieux\sous\n (conflicted copy).txt" 'autre machine'
        Put "$source\vieux\.git\HEAD" 'ref'; Put "$source\vieux\node_modules\x.js" 'x'
        Link "$source\vieux\lien" "$outside\A"; Link "$source\vieux\node_modules\pkg" "$outside\B"
        Put "$source\simple\s.txt" 's'; Put "$source\simple\node_modules\y.js" 'y'; Link "$source\simple\node_modules\pkg" "$outside\C"
        New-Project
        if ($FixtureRoot -ne [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\')) {
            $managed = WaitFor { (Get-Item -LiteralPath "$source\vieux\sous").Attributes -band [IO.FileAttributes]::ReparsePoint } 40
            "  INFO   dossiers pris en charge par Dropbox (ReparsePoint) : $managed"
        }
        foreach ($d in 'vieux', 'simple') { Remove-Item -LiteralPath "$work\$d" -Recurse -Force }
        Guard sync-now $source
        Check 'code 0' ($code -eq 0)
        Check 'cibles des jonctions intactes hors du projet' (@('A', 'B', 'C' | Where-Object { Has "$outside\$_\precieux.txt" }).Count -eq 3)
        Check 'dossier ordinaire supprimé de Dropbox' (-not (Has "$source\simple"))
        Check 'fichiers et node_modules supprimés' (-not (Has "$source\vieux\ancien.txt") -and -not (Has "$source\vieux\node_modules"))
        $keeps = { (Has "$source\vieux\sous\n (conflicted copy).txt") -and (Has "$source\vieux\.git\HEAD") -and (Has "$source\vieux\lien") }
        Check 'copie en conflit, .git et lien gardés' (& $keeps)
        Guard sync-now $source
        Check 'synchro suivante : même résultat' ($code -eq 0 -and (& $keeps) -and (Has "$outside\A\precieux.txt"))
        Put "$work\vieux" 'un fichier'
        Guard sync-now $source
        Check 'fichier à la place de ce dossier : refus sans perte' ($code -eq 1 -and (& $keeps) -and (Has "$outside\A\precieux.txt"))
    }
    collisions = {
        # Un élément du workspace prend le nom d'un élément de Dropbox que la synchro ne touche jamais.
        New-Project
        [IO.Directory]::Delete("$work\.git", $true)
        foreach ($n in 'lien', '.cache', 'dist', '.git') {
            Put "$work\$n" 'un fichier'
            Guard sync-now $source
            Check "fichier nommé $n : refus" ($code -eq 1 -and $out -match 'Conflit de nom')
            [IO.File]::Delete("$work\$n")
        }
        Put "$work\lien\x.txt" 'x'
        Guard sync-now $source
        Check 'dossier à la place d''une jonction : refus' ($code -eq 1 -and $out -match 'Conflit de nom' -and -not (Has "$outside\racine\x.txt"))
        [IO.Directory]::Delete("$work\lien", $true)
        Check 'cibles des jonctions intactes' ((Has "$outside\racine\precieux.txt") -and (Has "$outside\cache\precieux.txt"))
        Check 'jonctions, .git et dist intacts dans Dropbox' ((Has "$source\lien") -and (Has "$source\.cache") -and (Has "$source\.git\HEAD") -and (Has "$source\dist\d.js"))
        Guard sync-now $source
        Check 'noms libérés : synchro acceptée' ($code -eq 0)
        Put "$source\a.txt" 'version distante'; Put "$work\dist" 'un fichier'
        Guard sync-now $source -Force
        $refused = $code -eq 1
        [IO.File]::Delete("$work\dist")
        Guard sync-now $source
        Check '-Force refusé : le changement de Dropbox reste protégé' ($refused -and $code -eq 1 -and (Text "$source\a.txt") -eq 'version distante')
    }
    symboliques = {
        # Créer un lien symbolique demande des droits d'administrateur ou le mode développeur de Windows.
        Put "$outside\cible.txt" 'cible'; Put "$outside\dossier\precieux.txt" 'p'
        try { Symlink "$source\lien.txt" "$outside\cible.txt" }
        catch { '  INFO   liens symboliques interdits sur cette machine : groupe non vérifié'; return }
        Symlink "$source\liendossier" "$outside\dossier"; Put "$source\vide.txt" ''
        Put "$source\vieux\a.txt" 'a'; Symlink "$source\vieux\lien.txt" "$outside\cible.txt"; Symlink "$source\vieux\liendossier" "$outside\dossier"
        $intact = { (Text "$outside\cible.txt") -eq 'cible' -and (Has "$outside\dossier\precieux.txt") }
        New-Project
        Check 'init signale les liens et ne les copie pas' ($code -eq 0 -and $out -match 'ATTENTION.*lien\.txt' -and -not (Has "$work\lien.txt") -and -not (Has "$work\liendossier") -and (Has "$work\vide.txt"))
        Guard status $source
        Check 'status : rien à envoyer ni à recevoir' ($out -match 'envoyer  : 0 ' -and $out -match 'recevoir : 0 ')
        Remove-Item -LiteralPath "$work\vieux" -Recurse -Force
        Guard sync-now $source
        Check 'liens gardés dans Dropbox, même dans un dossier supprimé' ($code -eq 0 -and (IsLink "$source\lien.txt") -and (IsLink "$source\liendossier") -and (IsLink "$source\vieux\lien.txt") -and (IsLink "$source\vieux\liendossier") -and -not (Has "$source\vieux\a.txt"))
        Check 'cibles intactes' (& $intact)
        Put "$work\lien.txt" 'nouveau'
        Guard sync-now $source
        Check 'fichier à la place d''un lien : refus, cible intacte' ($code -eq 1 -and $out -match 'Conflit de nom' -and (& $intact))
        [IO.File]::Delete("$work\lien.txt"); Symlink "$work\lien.txt" "$outside\cible.txt"
        Guard cleanup $source
        Check 'même lien des deux côtés : cleanup réussi, cibles intactes' ($code -eq 0 -and -not (Has $work) -and (& $intact))
    }
    distant = {
        # Changements faits dans Dropbox depuis une autre machine.
        New-Project
        Put "$source\distant.txt" 'autre machine'; Put "$source\a.txt" 'version distante'; [IO.File]::Delete("$source\old.txt")
        Remove-Item -LiteralPath "$source\plat" -Recurse -Force
        Put "$work\node_modules\local.js" 'l'; Put "$work\plat\node_modules\x.js" 'x'
        Link "$work\plat\node_modules\pkg" "$outside\racine"
        Guard status $source
        Check 'status : 4 à recevoir, 0 à envoyer' ($out -match 'recevoir : 4 ' -and $out -match 'envoyer  : 0 ')
        Guard sync-now $source
        Check 'synchro refusée, init conseillé' ($code -eq 1 -and $out -match "'init'")
        Guard init $source
        Check 'init récupère ajouts, modifications et suppressions' ($code -eq 0 -and (Has "$work\distant.txt") -and (Text "$work\a.txt") -eq 'version distante' -and -not (Has "$work\old.txt") -and -not (Has "$work\plat"))
        Check 'node_modules local et cible de jonction intacts' ((Has "$work\node_modules\local.js") -and (Has "$outside\racine\precieux.txt"))
        Guard sync-now $source
        Check 'synchro acceptée ensuite' ($code -eq 0)
        Put "$source\distant.txt" 'distant 2'; Put "$work\a.txt" 'local 2'
        Guard init $source
        Check 'deux côtés modifiés : init avertit sans rien copier' ($code -eq 0 -and $out -match 'ATTENTION' -and (Text "$work\distant.txt") -eq 'autre machine' -and (Text "$work\a.txt") -eq 'local 2')
        Guard sync-now $source
        Check 'deux côtés modifiés : synchro refusée' ($code -eq 1 -and (Text "$source\distant.txt") -eq 'distant 2')
        [IO.File]::Copy("$source\distant.txt", "$work\distant.txt", $true)
        Guard sync-now $source
        Check 'changement reporté : synchro acceptée' ($code -eq 0 -and (Text "$source\a.txt") -eq 'local 2' -and (Text "$source\distant.txt") -eq 'distant 2')
        Put "$source\a.txt" 'encore distant'
        Guard sync-now $source -Force
        Check '-Force : le workspace remplace Dropbox' ($code -eq 0 -and (Text "$source\a.txt") -eq 'local 2')
        Get-ChildItem -LiteralPath $source -Force | Where-Object { 'lien', '.cache' -notcontains $_.Name } | Remove-Item -Recurse -Force
        Guard init $source
        Check 'Dropbox vidé : init garde le workspace' ($code -eq 0 -and $out -match 'ATTENTION' -and (Text "$work\a.txt") -eq 'local 2')
        Guard sync-now $source
        Check 'Dropbox vidé : synchro refusée' ($code -eq 1 -and -not (Has "$source\a.txt"))
        Guard sync-now $source -Force
        Check 'Dropbox vidé : -Force le restaure' ($code -eq 0 -and (Text "$source\a.txt") -eq 'local 2')
    }
    dedupe = {
        New-Project
        $count = { @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Name -match 'conflicted copy|copie en conflit' }).Count }
        Guard dedupe $source -DryRun
        Check 'DryRun : 2 à déplacer, 1 conservée, rien modifié' ($code -eq 0 -and $out -match 'Simulation : 2 .*1 conserv' -and (& $count) -eq 3)
        Guard dedupe $source
        Check 'simulation par défaut' ($out -match 'Simulation' -and (& $count) -eq 3)
        Guard dedupe $source -Apply
        Check 'Apply : 2 en quarantaine, orpheline conservée' ($code -eq 0 -and @(Get-ChildItem -LiteralPath $quarantine -Recurse -File).Count -eq 2 -and (Has "$source\seul (conflicted copy).txt"))
    }
    watcher = {
        New-Project
        Guard watch $work -IdleMinutes 0.1
        Put "$work\auto.txt" '1'
        Check 'synchro automatique après inactivité' (WaitFor { Has "$source\auto.txt" } 30)
        $end = (Get-Date).AddSeconds(10)
        $early = $false
        while ((Get-Date) -lt $end) { Put "$work\auto2.txt" "$(Get-Date -Format o)"; if (Has "$source\auto2.txt") { $early = $true }; Start-Sleep -Milliseconds 500 }
        Check 'pas de synchro pendant une activité continue' (-not $early)
        Check 'synchro quand l''activité cesse' (WaitFor { Has "$source\auto2.txt" } 30)
        Guard status $source
        Check 'status : watcher actif, rien à envoyer' ($code -eq 0 -and $out -match 'Watcher\s+: actif' -and $out -match 'envoyer  : 0 ' -and $out -notmatch 'BLOQU')
    }
    blocage = {
        New-Project
        Put "$source\distant.txt" 'autre machine'; Put "$work\a.txt" 'local'
        Guard watch $source -IdleMinutes 0.05
        Check 'le watcher enregistre le refus' (WaitFor { Has "$state\last-error.txt" } 30)
        Guard status $source
        Check 'status affiche le refus' ($out -match 'BLOQU' -and $out -match 'distant\.txt')
        Hook $work
        Check 'hook : message JSON, code 0' ($code -eq 0 -and ($out | ConvertFrom-Json).systemMessage -match 'distant\.txt')
        $app = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        try {
            [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
            $enabled = [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($app).Setting -eq 'Enabled'
            $history = [Windows.UI.Notifications.ToastNotificationManager]::History
        }
        catch { $enabled = $false }
        if ($enabled) {
            Check 'notification Windows envoyée' (WaitFor { @($history.GetHistory($app) | Where-Object { $_.Tag -eq $name }).Count -eq 1 } 5)
            $history.Remove($name, 'dropbox-mirror-guard', $app)
        }
        else { '  INFO   notifications désactivées ici : envoi non vérifié' }
        [IO.File]::Copy("$source\distant.txt", "$work\distant.txt")
        Check 'refus résolu : la synchro reprend seule' (WaitFor { (Text "$source\a.txt") -eq 'local' -and -not (Has "$state\last-error.txt") } 30)
        Hook $work
        Check 'hook de nouveau silencieux' ($code -eq 0 -and -not $out)
    }
    hook = {
        New-Project
        Watchers | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
        Check 'watcher tué' (WaitFor { @(Watchers).Count -eq 0 } 10)
        Hook "$work\src"
        Check 'silencieux, code 0, watcher relancé' ($code -eq 0 -and -not $out -and @(Watchers).Count -eq 1)
        Hook "$source\src"
        Check 'dans le dossier Dropbox : rappel du workspace' ($code -eq 0 -and ($out | ConvertFrom-Json).hookSpecificOutput.additionalContext -match [regex]::Escape($work))
        Hook 'C:\Windows'
        Check 'hors projet : silencieux, code 0' ($code -eq 0 -and -not $out)
    }
    cleanup = {
        New-Project
        Put "$work\a.txt" 'final'
        $lock = [IO.File]::Open("$source\a.txt", 'Open', 'ReadWrite', 'None')
        try { Guard cleanup $source } finally { $lock.Dispose() }
        Check 'échec robocopy (>= 8) : refus' ($code -eq 1 -and $out -match 'robocopy a .chou. \(code (8|9|1\d)\)')
        Check 'workspace et Dropbox intacts, watcher relancé' ((Text "$work\a.txt") -eq 'final' -and (Has "$source\a.txt") -and (Has "$source\src\b.txt") -and @(Watchers).Count -eq 1)
        Put "$work\.git\commit" 'nouveau'
        (Get-Item -LiteralPath "$work\.git\commit").IsReadOnly = $true
        Guard cleanup $source
        Check 'commit local non sauvegardé : refus' ($code -eq 1 -and (Has "$work\.git\commit"))
        Put "$work\node_modules\local.js" 'l'; Link "$work\node_modules\pkg" "$outside\racine"
        Put "\\?\$work\node_modules\$deep\m.js" 'm'
        $lock = [IO.File]::Open("$work\a.txt", 'Open', 'Read', 'Read')
        try { Guard cleanup $source -IncludeGit } finally { $lock.Dispose() }
        Check 'fichier ouvert dans le workspace : rien supprimé' ($code -eq 1 -and (Has "$work\a.txt") -and (Has "$work\node_modules\local.js"))
        Guard cleanup $source -IncludeGit
        Check 'cleanup réussi : code 0' ($code -eq 0)
        Check 'workspace et état supprimés, watcher arrêté' (-not (Has $work) -and -not (Has $state) -and @(Watchers).Count -eq 0)
        Check 'Dropbox à jour, .git compris' ((Text "$source\a.txt") -eq 'final' -and (Has "$source\.git\commit"))
        Check 'cible des jonctions intacte' (Has "$outside\racine\precieux.txt")
    }
}

if ($Child) {
    try { & $tests[$Child] }
    catch { $script:failures++; "  ECHEC  erreur du test : $_`n$($_.ScriptStackTrace)`n$script:out" }
    finally {
        # Ne supprime que ce que ce groupe a créé. Les liens d'abord, sans suivre leur cible.
        Watchers | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 500
        foreach ($link in $script:links) { if ([IO.Directory]::Exists($link)) { [IO.Directory]::Delete($link, $false) } elseif (Has $link) { [IO.File]::Delete($link) } }
        foreach ($path in $work, $state, $quarantine, $fixture) {
            for ($i = 0; (Has $path) -and $i -lt 5; $i++) {
                if ($i) { Start-Sleep -Seconds 1 }
                Remove-Item -LiteralPath "\\?\$path" -Recurse -Force -ErrorAction SilentlyContinue
            }
            if (Has $path) { $script:failures++; "  ECHEC  reste à supprimer : $path" }
        }
    }
    exit $script:failures
}

$rootExisted = Test-Path -LiteralPath $root
$logs = "$env:TEMP\dmg-logs-$id"
[void][IO.Directory]::CreateDirectory($logs)
$clock = [Diagnostics.Stopwatch]::StartNew()
$selected = if ($Groups) { $Groups.Split(',') } else { @($tests.Keys) }
$runs = foreach ($g in $selected) {
    if (-not $tests.Contains($g)) { throw "Groupe inconnu : $g. Groupes : $($tests.Keys -join ', ')" }
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Child {1} -FixtureRoot "{2}"' -f $PSCommandPath, $g, $FixtureRoot
    $process = Start-Process $ps -ArgumentList $arguments -PassThru -NoNewWindow -RedirectStandardOutput "$logs\$g.txt" -RedirectStandardError "$logs\$g.err"
    [void]$process.Handle   # nécessaire pour lire ExitCode ensuite
    [pscustomobject]@{ Name = $g; Process = $process }
}
$failed = 0; $passed = 0
foreach ($run in $runs) {
    if (-not $run.Process.WaitForExit(180000)) { $run.Process.Kill(); $failed++; "$($run.Name) : arrêté après 3 minutes" }
    $run.Name
    $lines = @(Get-Content "$logs\$($run.Name).txt" -Encoding UTF8) + @(Get-Content "$logs\$($run.Name).err" -Encoding UTF8)
    $lines
    $passed += @($lines -match '^  OK ').Count
    if ($run.Process.ExitCode) { $failed += $run.Process.ExitCode }
}
Remove-Item -LiteralPath $logs -Recurse -Force
if (-not $rootExisted) {
    # Échoue sans dommage si un autre projet est arrivé entre-temps.
    foreach ($path in "$guardRoot\projects", "$guardRoot\quarantine", $guardRoot, $root) { try { [IO.Directory]::Delete($path, $false) } catch { } }
}
"Réussis : $passed. Échecs : $failed. Durée : $([int]$clock.Elapsed.TotalSeconds) s"
exit [int]($failed -gt 0)
