---
name: dropbox-mirror-guard
description: Use when a project lives in a Dropbox folder on Windows and coding there hits file locks, EBUSY, EPERM, "file in use" or "conflicted copy" files, or when the user asks to vibe code outside Dropbox, create a local mirror workspace, sync a workspace back to Dropbox, remove Dropbox conflict copies, or free the local mirror. Déclencheurs - verrous Dropbox, fichier verrouillé, copie en conflit, workspace local, _vibe_work, synchro miroir, nettoyer le miroir.
license: MIT
---

# Dropbox Mirror Guard

Travaillez dans `<Drive>:\_vibe_work\<Projet>`, jamais dans le dossier Dropbox. Un watcher recopie le workspace vers Dropbox après 10 minutes sans modification. Tout reste sur le même disque.

## Commandes

Ces commandes fonctionnent telles quelles dans PowerShell et dans Git Bash. Remplacez seulement le chemin du projet : dossier Dropbox ou workspace. Si le skill est installé ailleurs que dans `~/.claude/skills`, adaptez aussi le chemin du script.

```powershell
# Cloner le projet et démarrer le watcher. Relancé : récupère les changements de Dropbox si le workspace n'a rien de nouveau
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" init "D:\Dropbox\MesProjets\MonApp"

# Redémarrer le watcher (aussi après une mise à jour du skill), ou changer le délai d'inactivité en minutes
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" watch "D:\Dropbox\MesProjets\MonApp" -IdleMinutes 5

# Synchroniser maintenant
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" sync-now "D:\Dropbox\MesProjets\MonApp"

# État du watcher, fichiers à envoyer et à recevoir, refus en cours
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" status "D:\Dropbox\MesProjets\MonApp"

# Lister les copies en conflit (simulation, rien n'est modifié)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" dedupe "D:\Dropbox\MesProjets\MonApp" -DryRun

# Dernière synchro vérifiée, puis suppression du workspace local
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/skills/dropbox-mirror-guard/scripts/dropbox-mirror-guard.ps1" cleanup "D:\Dropbox\MesProjets\MonApp"
```

Code de sortie : `0` = succès, `1` = refus ou échec, avec la raison sur stderr.

## Procédure pour l'agent

1. Lancez `init` au début de la session. Lisez le chemin `Workspace` affiché et toute ligne `ATTENTION`. Le premier `init` d'un gros projet peut prendre plusieurs minutes, car Dropbox ralentit la lecture de ses fichiers. S'il est interrompu, relancez-le : il reprend.
2. Faites **toutes** les modifications, installations et builds dans ce workspace. Si la session est ouverte ailleurs, demandez l'accès à ce dossier (`/add-dir` dans Claude Code).
3. Avant de dire que le travail est dans Dropbox, lancez `sync-now` et vérifiez le code `0`.
4. Lancez `cleanup` seulement si l'utilisateur le demande, depuis un dossier hors du workspace. Une session ouverte dans le workspace bloque sa suppression.

Demandez l'accord de l'utilisateur avant ces options :

| Option | Effet |
|---|---|
| `dedupe -Apply` | Déplace les copies en conflit vers `<Drive>:\_vibe_work\.dropbox-mirror-guard\quarantine\`, jamais vidé automatiquement. Une copie sans fichier original est conservée. |
| `sync-now -Force`, `cleanup -Force` | Écrase les changements faits dans Dropbox depuis la dernière synchro. |
| `cleanup -IncludeGit` | Copie le `.git` local dans Dropbox. L'ancien `.git` va en quarantaine. |
| `cleanup -DiscardGit` | Abandonne l'historique git local non sauvegardé. |

## Si une commande refuse

| Message | Action |
|---|---|
| `Dropbox a changé depuis la dernière synchro` | Si le message conseille `init`, lancez `init`. Sinon, comparez les fichiers listés, copiez la version voulue dans le workspace, puis relancez. |
| `ATTENTION : Dropbox et le workspace ont changé` | Même comparaison. `init` n'a rien copié. |
| `ATTENTION : le dossier Dropbox est vide` | Le workspace est intact. Cherchez la cause avec l'utilisateur. Avec son accord, `sync-now -Force` renvoie le workspace vers Dropbox. |
| `ATTENTION : liens de Dropbox non copiés` | Si le projet a besoin d'un de ces liens, recréez le même lien dans le workspace. |
| `Conflit de nom` | Un lien, un `.git`, un dossier exclu ou une copie en conflit occupe ce chemin. Montrez-le à l'utilisateur, puis déplacez-le avec son accord. |
| `Historique git local non sauvegardé` | Proposez un `git push`, puis demandez : `-IncludeGit` ou `-DiscardGit`. |
| `Éléments du workspace absents de Dropbox` | Pour un fichier en cours d'écriture, relancez. Pour un lien ou une copie en conflit, montrez-le à l'utilisateur, puis retirez-le du workspace avec son accord. |
| `Workspace utilisé par un autre programme` | Fermez les terminaux, éditeurs et serveurs ouverts dans le workspace. |
| `robocopy a échoué` | Lisez le journal indiqué. Un fichier est souvent verrouillé : attendez, puis relancez. |

Ne contournez pas un refus en supprimant le workspace ou en lançant `robocopy /MIR` à la main. `/MIR` peut traverser un lien et effacer des fichiers hors du projet.

Si le watcher est bloqué, Windows affiche une notification. `status` et le hook montrent la raison jusqu'à la synchro réussie suivante.

## Ce qui n'est pas synchronisé

- `node_modules`, `.git`, `target`, `dist`, `.next`, `.venv`, `__pycache__`, `.cache`, à tous les niveaux. `init` copie quand même `.git` vers le workspace pour que git fonctionne. Les autres sont à régénérer (`npm install`, build). `cleanup` supprime leur version locale.
- Les jonctions, les liens symboliques et les copies en conflit.
- Un renommage qui change seulement les majuscules (`Nom.txt` en `nom.txt`). Renommez en deux fois, avec un `sync-now` entre les deux.

Un dossier supprimé du workspace est aussi supprimé de Dropbox, avec ses `node_modules` et autres dossiers régénérables. Ses copies en conflit, ses `.git` et ses liens restent dans Dropbox.

Si git suit un dossier `dist` ou `target`, il l'affiche comme supprimé dans le workspace. N'utilisez pas `git add -A` dans ce cas.

Un programme qui écrit sans arrêt dans le workspace (journal, base SQLite) empêche la synchro automatique. Lancez alors `sync-now`.

## Démarrage automatique (Claude Code)

Fusionnez [assets/settings.local.json](assets/settings.local.json) dans `.claude/settings.local.json` du workspace. Gardez les hooks déjà présents. À chaque prompt, si le dossier courant appartient à un projet initialisé, le hook :

- démarre le watcher s'il est arrêté ;
- affiche la raison d'une synchro bloquée ;
- rappelle le chemin du workspace si la session est ouverte dans le dossier Dropbox.

Sinon, il ne fait rien. Il ne bloque jamais le prompt.

Antigravity n'utilise pas ce hook : lancez `init` ou `watch` au début de la session.
