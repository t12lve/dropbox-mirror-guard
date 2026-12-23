# Spec : dropbox-mirror-guard

## Comportement

- Le workspace est toujours `<Drive>:\_vibe_work\<Projet>`, sur le disque du projet Dropbox.
- `init` clone le projet et démarre un seul watcher par projet. Relancé, il récupère les changements de Dropbox si le workspace n'a rien de nouveau.
- Le watcher lance `robocopy /MIR` vers Dropbox après `IdleMinutes` sans modification.
- `watch` redémarre le watcher.
- `dedupe` simule par défaut. `-Apply` déplace les copies en quarantaine.
- `cleanup` supprime le workspace seulement après une synchro réussie (`robocopy` < 8).

## Critères d'acceptation

- Ajouts, modifications et suppressions du workspace arrivent dans Dropbox.
- Aucune opération ne modifie la cible d'une jonction ou d'un lien symbolique, même si le dossier qui les contient est supprimé ou remplacé par un fichier.
- Les copies en conflit, les `.git` et les liens présents dans Dropbox survivent à toute synchro.
- Les dossiers exclus survivent dans Dropbox tant que leur dossier parent existe dans le workspace.
- Aucune synchro ne part d'un workspace absent, vide ou cloné partiellement.
- `init` ne remplace jamais une modification locale. Il ne vide jamais un workspace si le dossier Dropbox est vide.
- Si `robocopy` échoue pendant `cleanup`, le workspace reste intact et le watcher repart.
- Un refus du watcher produit une notification Windows. `status` et le hook le montrent jusqu'à sa résolution.
- Le hook sort toujours avec le code 0. Il est silencieux si tout va bien.

## Configuration

`IdleMinutes` : inactivité avant synchro. Plage : 0.02 à 1440 minutes. Défaut : 10.

## Hypothèses

| Point non précisé | Choix | Raison |
|---|---|---|
| `.git` est exclu de la synchro | Copié à l'`init`. `cleanup` refuse s'il diffère de Dropbox. | Sinon les commits locaux seraient perdus. |
| Dropbox modifié ailleurs | Synchro refusée, sauf `-Force`. | `/MIR` effacerait ce travail. |
| Dossier supprimé qui contient des éléments invisibles | `node_modules` et autres dossiers régénérables sont supprimés. Conflits, `.git` et liens restent. | Rien d'irremplaçable ne disparaît sans être vu. |
| Élément du workspace au même chemin qu'un lien, un `.git` ou un dossier exclu de Dropbox | Synchro refusée, même avec `-Force`. | `robocopy` viderait ce dossier et la cible du lien. |
| Dropbox retarde chaque ouverture d'un fichier qu'il gère (2 s mesurées) | `robocopy /MT:128`. Le script n'ouvre jamais un fichier de Dropbox pour l'analyser. | Sans cela, `init` prend plus de 3 s par fichier. |
| « Nettoyer » les conflits | Quarantaine, pas de suppression. | Réversible. |
| Deux projets de même nom | Le second `init` est refusé. | Le chemin imposé est identique. |
| Hôte PowerShell | Windows PowerShell 5.1. | Présent sur tout Windows 11. |
