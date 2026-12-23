# Test de bout en bout sur un projet factice dans %TEMP%. Aucun fichier Dropbox réel n'est touché.
# Usage : powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\dropbox-mirror-guard.tests.ps1
$ErrorActionPreference = 'Stop'
$script = "$PSScriptRoot\..\.claude\skills\dropbox-mirror-guard\scripts\dropbox-mirror-guard.ps1"
$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$id = [guid]::NewGuid().ToString('N').Substring(0, 8)
$name = "DMG Test é $id"
$fixture = "$([IO.Path]::GetFullPath($env:TEMP))\dmg-$id"
$source = "$fixture\Dropbox\$name"
$root = "$($fixture.Substring(0, 2))\_vibe_work"
$work = "$root\$name"
$state = "$root\.dropbox-mirror-guard\projects\$name"
$quarantine = "$root\.dropbox-mirror-guard\quarantine\$name"
$rootExisted = Test-Path -LiteralPath $root
$script:failures = 0

function Check([string]$Label, [bool]$Ok) {
    if ($Ok) { "  OK     $Label" } else { $script:failures++; "  ECHEC  $Label`n$script:out" }
}
function Guard {
    $ErrorActionPreference = 'Continue'
    $script:out = & $ps -NoProfile -ExecutionPolicy Bypass -File $script @args 2>&1 | Out-String
    $script:code = $LASTEXITCODE
}
function Put([string]$Path, [string]$Text) {
    [void][IO.Directory]::CreateDirectory((Split-Path $Path))
    [IO.File]::WriteAllText($Path, $Text)
}
function Has([string]$Path) { Test-Path -LiteralPath $Path }
function Watchers { @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like "*run-watcher*$id*" }).Count }
function WaitFor([scriptblock]$Condition, [int]$Seconds) {
    $end = (Get-Date).AddSeconds($Seconds)
    while (-not (& $Condition)) { if ((Get-Date) -ge $end) { return $false }; Start-Sleep -Milliseconds 300 }
    $true
}

try {
    'Syntaxe'
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile((Resolve-Path $script).ProviderPath, [ref]$null, [ref]$errors)
    Check 'ParseFile sans erreur' ($errors.Count -eq 0)

    Put "$source\a.txt" 'a'; Put "$source\src\b.txt" 'b'; Put "$source\old.txt" 'old'; Put "$source\keys" 'k'
    Put "$source\node_modules\m.js" 'm'; Put "$source\dist\d.js" 'd'
    Put "$source\.git\HEAD" 'ref'; Put "$source\.git\refs\heads\dist\x" '1'
    Put "$source\a (PC de Léa's conflicted copy 2026-01-02).txt" 'autre'
    Put "$source\src\b (Copie en conflit de Léa 2026-01-02).txt" 'autre'
    Put "$source\seul (conflicted copy).txt" 'unique'
    Put "$fixture\cible\precieux.txt" 'p'
    [void](New-Item -ItemType Junction -Path "$source\lien" -Target "$fixture\cible")

    'init'
    Guard init $source -IdleMinutes 60
    Check 'code 0' ($code -eq 0)
    Check 'fichiers clonés' ((Has "$work\a.txt") -and (Has "$work\src\b.txt") -and (Has "$work\keys"))
    Check '.git complet, même une branche nommée dist' (Has "$work\.git\refs\heads\dist\x")
    Check 'dossiers lourds, conflits et liens non clonés' (-not ((Has "$work\node_modules") -or (Has "$work\dist") -or (Has "$work\lien") -or (Has "$work\seul (conflicted copy).txt")))
    Put "$work\a.txt" 'modifié'
    Guard init $source
    Check 'second init : code 0, modification locale gardée' ($code -eq 0 -and [IO.File]::ReadAllText("$work\a.txt") -eq 'modifié')
    Check 'un seul watcher' ((Watchers) -eq 1)
    Put "$fixture\autre\$name\z.txt" 'z'
    Guard init "$fixture\autre\$name"
    Check 'homonyme refusé' ($code -eq 1)

    'sync-now'
    Put "$work\nouveau.txt" 'n'; [IO.File]::Delete("$work\old.txt"); Put "$work\node_modules\local.js" 'l'
    Guard sync-now $source
    Check 'code 0' ($code -eq 0)
    Check 'modification, ajout et suppression propagés' ([IO.File]::ReadAllText("$source\a.txt") -eq 'modifié' -and (Has "$source\nouveau.txt") -and -not (Has "$source\old.txt"))
    Check 'dossiers exclus de Dropbox intacts' ((Has "$source\node_modules\m.js") -and (Has "$source\dist\d.js") -and -not (Has "$source\node_modules\local.js"))
    Check 'copies en conflit intactes' ((Has "$source\seul (conflicted copy).txt") -and (Has "$source\src\b (Copie en conflit de Léa 2026-01-02).txt"))
    Check 'jonction et sa cible intactes' ((Has "$source\lien") -and (Has "$fixture\cible\precieux.txt"))
    Put "$source\distant.txt" 'autre machine'
    Guard sync-now $source
    Check 'changement distant : synchro refusée' ($code -eq 1 -and (Has "$source\distant.txt"))
    Put "$work\distant.txt" 'autre machine'
    [IO.File]::SetLastWriteTimeUtc("$work\distant.txt", [IO.File]::GetLastWriteTimeUtc("$source\distant.txt"))
    Guard sync-now $source
    Check 'changement reporté : synchro acceptée' ($code -eq 0)

    'dedupe'
    Guard dedupe $source -DryRun
    Check 'DryRun : 2 à déplacer, 1 conservée, rien modifié' ($code -eq 0 -and $out -match 'Simulation : 2 .*1 conserv' -and @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Name -match 'conflicted copy|copie en conflit' }).Count -eq 3)
    Guard dedupe $source
    Check 'simulation par défaut' ($out -match 'Simulation')
    Guard dedupe $source -Apply
    Check 'Apply : 2 en quarantaine, orpheline conservée' ($code -eq 0 -and @(Get-ChildItem -LiteralPath $quarantine -Recurse -File).Count -eq 2 -and (Has "$source\seul (conflicted copy).txt"))

    'watcher'
    Guard watch $work -IdleMinutes 0.1
    # Le watcher peut relire son délai jusqu'à 15 s plus tard.
    Put "$work\auto.txt" '1'
    Check 'synchro automatique après inactivité' (WaitFor { Has "$source\auto.txt" } 45)
    $end = (Get-Date).AddSeconds(10)
    $early = $false
    while ((Get-Date) -lt $end) { Put "$work\auto2.txt" "$(Get-Date -Format o)"; if (Has "$source\auto2.txt") { $early = $true }; Start-Sleep -Milliseconds 500 }
    Check 'pas de synchro pendant une activité continue' (-not $early)
    Check 'synchro quand l''activité cesse' (WaitFor { Has "$source\auto2.txt" } 30)
    Guard status $source
    Check 'status : watcher actif' ($code -eq 0 -and $out -match 'Watcher\s+: actif')

    'hook'
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like "*run-watcher*$id*" } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Check 'watcher tué : verrou libéré' (WaitFor { (Watchers) -eq 0 } 10)
    # JSON en ASCII (\u00e9) : le pipe de PowerShell 5.1 n'émet pas d'UTF-8.
    $json = (@{ cwd = "$work\src" } | ConvertTo-Json -Compress).Replace('é', '\u00e9')
    $out = $json | & $ps -NoProfile -ExecutionPolicy Bypass -File $script hook | Out-String
    Check 'hook silencieux, code 0, watcher relancé' ($LASTEXITCODE -eq 0 -and -not $out.Trim() -and (Watchers) -eq 1)
    $out = '{"cwd":"C:\\Windows"}' | & $ps -NoProfile -ExecutionPolicy Bypass -File $script hook | Out-String
    Check 'hook hors projet : silencieux, code 0' ($LASTEXITCODE -eq 0 -and -not $out.Trim())

    'cleanup'
    Guard watch $work -IdleMinutes 60
    Put "$work\a.txt" 'final'
    $lock = [IO.File]::Open("$source\a.txt", 'Open', 'ReadWrite', 'None')
    try { Guard cleanup $source } finally { $lock.Dispose() }
    Check 'échec robocopy (>= 8) : refus' ($code -eq 1 -and $out -match 'robocopy a .chou. \(code (8|9|1\d)\)')
    Check 'workspace et Dropbox intacts, watcher relancé' ([IO.File]::ReadAllText("$work\a.txt") -eq 'final' -and (Has "$source\a.txt") -and (Has "$source\src\b.txt") -and (Watchers) -eq 1)
    Put "$work\.git\commit" 'nouveau'
    (Get-Item -LiteralPath "$work\.git\commit").IsReadOnly = $true
    Guard cleanup $source
    Check 'commit local non sauvegardé : refus' ($code -eq 1 -and (Has "$work\.git\commit"))
    [void](New-Item -ItemType Junction -Path "$work\node_modules\pkg" -Target "$fixture\cible")
    $lock = [IO.File]::Open("$work\a.txt", 'Open', 'Read', 'Read')
    try { Guard cleanup $source -IncludeGit } finally { $lock.Dispose() }
    Check 'fichier ouvert dans le workspace : rien supprimé' ($code -eq 1 -and (Has "$work\a.txt") -and (Has "$work\node_modules\local.js"))
    Guard cleanup $source -IncludeGit
    Check 'cleanup réussi : code 0' ($code -eq 0)
    Check 'workspace et état supprimés, watcher arrêté' (-not (Has $work) -and -not (Has $state) -and (Watchers) -eq 0)
    Check 'Dropbox à jour, .git compris' ([IO.File]::ReadAllText("$source\a.txt") -eq 'final' -and (Has "$source\.git\commit"))
    Check 'cible des jonctions intacte' (Has "$fixture\cible\precieux.txt")

    'workspace vidé'
    Guard init $source -IdleMinutes 60
    Get-ChildItem -LiteralPath $work -Force | Remove-Item -Recurse -Force
    Guard sync-now $source -Force
    Check 'synchro refusée, Dropbox intact' ($code -eq 1 -and (Has "$source\a.txt"))
}
finally {
    # Ne supprime que ce que ce test a créé.
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like "*run-watcher*$id*" } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Start-Sleep -Milliseconds 500
    foreach ($link in "$source\lien", "$work\node_modules\pkg") { if (Has $link) { [IO.Directory]::Delete($link, $false) } }
    foreach ($path in $work, $state, $quarantine, $fixture) { if (Has $path) { Remove-Item -LiteralPath $path -Recurse -Force } }
    if (-not $rootExisted) {
        foreach ($path in "$root\.dropbox-mirror-guard\projects", "$root\.dropbox-mirror-guard\quarantine", "$root\.dropbox-mirror-guard", $root) { if (Has $path) { [IO.Directory]::Delete($path, $false) } }
    }
}
"Restes : $(@($work, $state, $quarantine, $fixture | Where-Object { Has $_ }).Count)"
"Échecs : $script:failures"
exit [int]($script:failures -gt 0)
