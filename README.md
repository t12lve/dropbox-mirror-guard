# Dropbox Mirror Guard

Un skill pour Claude Code et Antigravity, sous Windows 11. Vous codez dans un dossier local, hors de Dropbox. Votre projet Dropbox se met à jour tout seul, sur le même disque.

[Présentation du projet](https://t12lve.github.io/dropbox-mirror-guard/)

## Installer

Pour Claude Code, dans PowerShell :

```powershell
irm https://github.com/t12lve/dropbox-mirror-guard/releases/latest/download/dropbox-mirror-guard.zip -OutFile "$env:TEMP\dmg.zip"
Expand-Archive "$env:TEMP\dmg.zip" "$HOME\.claude\skills" -Force
```

Pour Antigravity, remplacez `.claude\skills` par `.gemini\config\skills`.

Les mêmes commandes mettent le skill à jour. Lancez ensuite `watch` sur vos projets ouverts : un watcher déjà démarré garde l'ancienne version.

## Utiliser

Demandez à votre agent : « Utilise dropbox-mirror-guard sur D:\Dropbox\MesProjets\MonApp ».

| Commande | Effet |
|---|---|
| `init` | Clone le projet dans `<Drive>:\_vibe_work\<Projet>` et démarre la surveillance. Relancé, récupère les changements de Dropbox. |
| `watch` | Redémarre la surveillance ou change le délai de 10 minutes. |
| `sync-now` | Copie tout de suite vers Dropbox. |
| `status` | Montre les fichiers à envoyer, à recevoir, et un refus éventuel. |
| `dedupe` | Liste les copies en conflit. `-Apply` les met en quarantaine. |
| `cleanup` | Fait une dernière copie, la vérifie, puis supprime le dossier local. |

Les commandes complètes, les messages et les limites sont dans [SKILL.md](.claude/skills/dropbox-mirror-guard/SKILL.md).

## Ce qui protège vos fichiers

- Une copie n'écrase pas un projet Dropbox modifié ailleurs, sauf avec `-Force`.
- Un dossier local vide ou cloné à moitié n'est jamais copié vers Dropbox.
- Les liens ne sont jamais suivis, ni pour copier ni pour supprimer. `robocopy /MIR` seul peut vider leur cible, même hors du projet.
- Les copies en conflit ne sont jamais effacées, seulement mises en quarantaine à votre demande.
- `cleanup` ne supprime rien si la copie échoue ou si des commits n'existent qu'en local.
- Windows affiche une notification si la copie automatique est bloquée.

## Tester

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\dropbox-mirror-guard.tests.ps1
```

Les tests utilisent des projets factices dans `%TEMP%` et suppriment ce qu'ils créent. Le script n'a aucune dépendance : Windows PowerShell 5.1 et `robocopy` font partie de Windows.

## Licence

[MIT](LICENSE). Projet indépendant, sans lien avec Dropbox.
