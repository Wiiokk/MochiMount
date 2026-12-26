<p align="center">
  <img src="../images/icon.png" width="96" height="96" alt="">
</p>
<h1 align="center">MochiMount</h1>
<p align="center"><strong>Vos fichiers 123Pan directement dans le Finder.</strong></p>
<p align="center">
  <a href="https://github.com/Wiiokk/MochiMount/releases/tag/v1.0">Télécharger la v1.0</a> ·
  <a href="../v1.0.md">Notes de version</a> ·
  <a href="../../CHANGELOG.md">Historique</a> ·
  <a href="../../LICENSE">MIT</a>
</p>

[English](../../README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · **Français** · [Español](README.es.md) · [Português (Brasil)](README.pt-BR.md)

Ouvrez un fichier du cloud dans votre application Mac habituelle. Gardez tout un projet sur votre portable pour le train. Après un envoi important, vous pouvez relire le fichier depuis 123Pan et comparer son contenu à l’original.

MochiMount intègre **123Pan (123云盘)** au Finder grâce à WebDAV et au framework File Provider d’Apple. Vos fichiers apparaissent au même emplacement et se téléchargent à la demande. La barre des menus indique la progression des transferts. L’app fonctionne nativement sur les **Mac avec puce Apple sous macOS 14 ou ultérieur**, sans Rosetta, pilote du noyau ni service système supplémentaire.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../images/v1/fr-dark.png">
  <img src="../images/v1/fr-light.png" width="960" alt="Exemple dans MochiMount avec l’envoi d’une vidéo, deux téléchargements terminés et l’espace occupé sur le Mac">
</picture>

## Commencer par un petit dossier

1. Téléchargez `MochiMount-v1.0-arm64.zip` et `SHA256SUMS.txt` depuis la [page de la v1.0](https://github.com/Wiiokk/MochiMount/releases/tag/v1.0) dans un même dossier. Placez-vous dans ce dossier avec Terminal et exécutez la commande suivante. Vérifiez que le résultat indique `OK`.

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. Décompressez l’archive, placez l’app dans `/Applications` ou `~/Applications`, puis ouvrez-la. **Cette version porte une signature locale et n’a pas été notariée par Apple.** macOS peut bloquer son ouverture. Si vous avez un doute sur son origine, conservez vos réglages de sécurité et examinez le code avant de le compiler.
3. Dans **Connexions**, choisissez **Obtenir un mot de passe d’app**. Sur la [page WebDAV de 123Pan](https://www.123pan.com/thirdPartyMount/?source_page=tool), limitez l’accès au dossier de test et aux droits nécessaires. Saisissez le compte et le **mot de passe d’application** affichés. L’adresse par défaut est `https://webdav.123pan.cn/webdav`. Le mot de passe est enregistré dans le trousseau de session.
4. Choisissez **Tester et enregistrer**, puis **Mon disque** → **Activer l’emplacement Finder**. Autorisez l’extension dans le Finder si vous y êtes invité. Ouvrez **123云盘** dans la barre latérale et essayez d’y copier un petit fichier. L’envoi nécessite un accès en écriture.

Pour une mise à jour, attendez la fin des transferts dans l’app et le Finder, quittez l’ancienne version et remplacez-la au même endroit. Conservez l’emplacement du Finder et le trousseau. Si une nouvelle authentification est demandée, vérifiez le compte et le dossier autorisé avant de choisir **Même dossier**. Dans le doute, annulez.

## Travailler dans le Finder

| Besoin | Marche à suivre |
| --- | --- |
| Travailler hors ligne | Faites un clic en maintenant la touche Contrôle enfoncée, choisissez **Garder téléchargé** ou **Conserver jusqu’à une date…**, puis attendez la fin du téléchargement. **Ne plus garder téléchargé** rétablit la gestion normale du cache. |
| Libérer de l’espace | Utilisez **Retirer les copies locales du Finder** ou la commande du Finder pour supprimer le téléchargement. **Stockage local** présente les envois récents. Après 24 h sans utilisation, l’app demande par défaut de libérer les téléchargements temporaires. macOS décide du moment précis. |
| Vérifier un projet | Ouvrez **Transferts** → **Lots d’envoi**. Lors de l’envoi, conservez la liste des fichiers avec **Enregistrer le SHA-256 local**, puis lancez **Vérifier un lot**. |
| Éviter les modifications accidentelles | Commencez avec **Lecture seule**. Pour les dossiers modifiables, choisissez **Activer la protection contre la suppression (7 jours)**. Les éléments protégés visibles dans **Suppressions récentes** occupent de l’espace dans le cloud. |
| Démarrer discrètement | Dans **Réglages**, activez **Ouvrir MochiMount à l’ouverture de session** et **Masquer la fenêtre à l’ouverture de session**. L’option **Activer l’emplacement du Finder au lancement de MochiMount** se règle séparément. |

**Supprimer un fichier peut aussi l’effacer du cloud et des autres appareils.** Pour gagner de la place, retirez uniquement le téléchargement. Un glisser-déposer vers un autre volume peut créer une copie et laisser la synchronisation de l’original se poursuivre. Conservez une sauvegarde indépendante des fichiers importants.

## Le fichier est-il bien arrivé ?

- **Une file d’attente vide** indique qu’aucune tâche en suspens n’était connue au dernier contrôle. Le Finder gère les deux sens de transfert.
- **Taille conforme à l’envoi** indique que le serveur a signalé le nombre d’octets attendu lors de l’envoi. **Revérifier le cloud** actualise les métadonnées.
- **Vérifier la copie distante** télécharge de nouveau tout le fichier. Si son empreinte SHA-256 correspond à celle de l’original, l’app peut afficher **Contenu vérifié**. En l’absence d’empreinte initiale, comparez vous-même la valeur obtenue à celle de l’original. Pour 1 Go, prévoyez environ 1 Go de téléchargement supplémentaire.

En cas de coupure, gardez le fichier source. L’app peut reprendre un téléchargement si le serveur confirme la version et la plage d’octets. Une nouvelle tentative d’envoi retransmet le fichier en entier. Le Finder organise ses propres transferts. Vérifiez la destination avant de réessayer.

## Nouveautés de la version 1.0

Si « À propos de MochiMount » indique encore le build 41, installez la version du ZIP actuel. Lorsque le serveur a interrompu la connexion sécurisée sans préavis, l’app renouvelle la vérification en lecture seule après un délai. Les problèmes de certificat et les erreurs TLS inexpliquées demandent toujours votre attention.

Dans le **build 42**, **Problèmes de synchro** distingue le travail en cours du Finder, les éléments à vérifier et l’historique. Toute vérification incomplète reste en attente d’un nouveau contrôle automatique. Les liens vers les anciens dossiers sont réparés uniquement si les identifiants concordent. Après vérification de la source et de la destination, **Effacer** archive le problème sélectionné et les tentatives précédentes correspondantes. Une écriture refusée reste identifiée comme telle.

L’app, la barre des menus, les actions du Finder et les messages suivent les langues préférées de macOS. Les neuf options ci-dessus incluent le chinois simplifié et le chinois traditionnel. L’anglais sert de langue de secours. L’emplacement du Finder conserve le nom **123云盘**.

## Compiler à partir du code source

Utilisez un Mac avec puce Apple, une chaîne d’outils Swift récente, le SDK macOS et Python 3.

```sh
git clone https://github.com/Wiiokk/MochiMount.git
cd MochiMount
git switch --detach v1.0
bash Scripts/test.sh
bash Scripts/test-localizations.sh
bash Scripts/build-app.sh
```

L’app se trouve dans `dist/v1.0/MochiMount.app`. Ouvrez ce paquet pour tester l’intégration au Finder. L’exécutable Swift seul ne contient ni l’extension ni les ressources linguistiques.

MochiMount est un projet indépendant. Un accès WebDAV auprès de 123Pan est nécessaire. Le fournisseur gère les autorisations et la disponibilité du service. La licence MIT autorise la modification et l’usage commercial sous réserve de conserver les mentions de droit d’auteur et d’autorisation.

[Contribuer](../../CONTRIBUTING.md) · [Sécurité](../../SECURITY.md) · [Licence MIT](../../LICENSE)
