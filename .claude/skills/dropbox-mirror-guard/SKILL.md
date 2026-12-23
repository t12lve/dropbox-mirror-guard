---
name: dropbox-mirror-guard
description: Use when a project lives in a Dropbox folder on Windows and coding there hits file locks, EBUSY, EPERM, "file in use" or "conflicted copy" files, or when the user asks to vibe code outside Dropbox, create a local mirror workspace, sync a workspace back to Dropbox, remove Dropbox conflict copies, or free the local mirror. Déclencheurs - verrous Dropbox, fichier verrouillé, copie en conflit, workspace local, _vibe_work, synchro miroir, nettoyer le miroir.
---

# Dropbox Mirror Guard

Travaillez dans `<Drive>:\_vibe_work\<Projet>`, jamais dans le dossier Dropbox. Un watcher recopie le workspace vers Dropbox après 10 minutes sans modification. Tout reste sur le même disque.

## Commandes

Ces commandes fonctionnent telles quelles dans PowerShell et dans Git Bash. Remplacez seulement le chemin du projet : dossier Dropbox ou workspace. Si le skill est installé ailleurs que dans `~/.claude/skills`, adaptez aussi le chemin du script.

```powershell
# Cloner le projet et démarrer le watcher (relançable sans risque)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" init "D:\Dropbox\MesProjets\MonApp"

# Redémarrer le watcher, ou changer le délai d'inactivité (minutes)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" watch "D:\Dropbox\MesProjets\MonApp" -IdleMinutes 5

# Synchroniser maintenant
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" sync-now "D:\Dropbox\MesProjets\MonApp"

# État du watcher et fichiers en attente
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" status "D:\Dropbox\MesProjets\MonApp"

# Lister les copies en conflit (simulation, rien n'est modifié)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" dedupe "D:\Dropbox\MesProjets\MonApp" -DryRun

# Dernière synchro vérifiée, puis suppression du workspace local
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" cleanup "D:\Dropbox\MesProjets\MonApp"
```

Code de sortie : `0` = succès, `1` = refus ou échec, avec la raison sur stderr.

## Procédure pour l'agent

1. Lancez `init`. Lisez le chemin `Workspace` affiché.
2. Faites **toutes** les modifications, installations et builds dans ce workspace.
3. Avant de dire que le travail est dans Dropbox, lancez `sync-now` et vérifiez le code `0`.
4. Lancez `cleanup` seulement si l'utilisateur le demande, depuis un dossier hors du workspace. Une session ouverte dans le workspace bloque sa suppression.

Demandez l'accord de l'utilisateur avant ces options :

| Option | Effet |
|---|---|
| `dedupe -Apply` | Déplace les copies en conflit vers `<Drive>:\_vibe_work\.dropbox-mirror-guard\quarantine\`. Une copie sans fichier original est conservée. |
| `sync-now -Force`, `cleanup -Force` | Écrase les changements faits dans Dropbox depuis la dernière synchro. |
| `cleanup -IncludeGit` | Copie le `.git` local dans Dropbox. L'ancien `.git` va en quarantaine. |
| `cleanup -DiscardGit` | Abandonne l'historique git local non sauvegardé. |

## Si une commande refuse

| Message | Action |
|---|---|
| `Dropbox a changé depuis la dernière synchro` | Comparez les fichiers listés. Reportez la version voulue dans le workspace, puis relancez. Un fichier identique des deux côtés n'est plus signalé. |
| `Historique git local non sauvegardé` | Proposez un `git push`, puis demandez : `-IncludeGit` ou `-DiscardGit`. |
| `Workspace utilisé par un autre programme` | Fermez les terminaux, éditeurs et serveurs ouverts dans le workspace. |
| `robocopy a échoué` | Lisez le journal indiqué. Un fichier est souvent verrouillé : attendez, puis relancez. |

Ne contournez pas un refus en supprimant le workspace ou en lançant `robocopy /MIR` à la main.

## Ce qui n'est pas synchronisé

- `node_modules`, `.git`, `target`, `dist`, `.next`, `.venv`, `__pycache__`, `.cache`, à tous les niveaux. `init` copie quand même `.git` vers le workspace pour que git fonctionne. Les autres sont à régénérer (`npm install`, build). `cleanup` supprime leur version locale. Leur version Dropbox n'est jamais touchée.
- Les jonctions, les liens symboliques de dossiers et les copies en conflit.

## Démarrage automatique (Claude Code)

Fusionnez [assets/settings.local.json](assets/settings.local.json) dans `.claude/settings.local.json` du workspace. Gardez les hooks déjà présents. À chaque prompt, le hook démarre le watcher si le dossier courant appartient à un projet initialisé. Sinon, il ne fait rien.

Antigravity n'utilise pas ce hook : lancez `init` ou `watch` au début de la session.
