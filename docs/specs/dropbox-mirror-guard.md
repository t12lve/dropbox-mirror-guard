# Spec : dropbox-mirror-guard

## Comportement

- Le workspace est toujours `<Drive>:\_vibe_work\<Projet>`, sur le disque du projet Dropbox.
- `init` clone le projet et démarre un seul watcher par projet. Un second `init` ne recopie rien.
- Le watcher lance `robocopy /MIR` vers Dropbox après `IdleMinutes` sans modification.
- `dedupe` simule par défaut. `-Apply` déplace les copies en quarantaine.
- `cleanup` supprime le workspace seulement après une synchro réussie (`robocopy` < 8).

## Critères d'acceptation

- Ajouts, modifications et suppressions du workspace arrivent dans Dropbox.
- Les dossiers exclus, les copies en conflit et la cible des jonctions survivent à une synchro côté Dropbox.
- Aucune synchro ne part d'un workspace absent, vide ou cloné partiellement.
- Si `robocopy` échoue pendant `cleanup`, le workspace reste intact et le watcher repart.
- Le hook est silencieux et sort toujours avec le code 0.

## Configuration

`IdleMinutes` : inactivité avant synchro. Plage : 0.02 à 1440 minutes. Défaut : 10.

## Hypothèses

| Point non précisé | Choix | Raison |
|---|---|---|
| `.git` est exclu de la synchro | Copié à l'`init`. `cleanup` refuse s'il diffère de Dropbox. | Sinon les commits locaux seraient perdus. |
| Dropbox modifié ailleurs | Synchro refusée, sauf `-Force`. | `/MIR` effacerait ce travail. |
| « Nettoyer » les conflits | Quarantaine, pas de suppression. | Réversible. |
| Deux projets de même nom | Le second `init` est refusé. | Le chemin imposé est identique. |
| Hôte PowerShell | Windows PowerShell 5.1. | Présent sur tout Windows 11. |
