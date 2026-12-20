# Gestion des académies de basket

La proposition `supabase/proposals/academies-basket.sql` étend le schéma existant `koki_sport`. Elle accompagne la PR du site public KOKI CONNECT.

## Fonctionnement

- La création et la validation d'une académie restent dans le circuit Clubs et Académies de l'administration.
- La table de marque gère les périodes, prolongations, fautes d'équipe, temps morts, possession, horloge, forfait et statut du match.
- Les statistiques individuelles comprennent tirs à deux et trois points, lancers francs, rebonds, passes, interceptions, contres, pertes, fautes et temps de jeu. Les statistiques cumulées portent sur les matchs terminés de la catégorie.
- Le journal des actions est saisi séparément de la feuille de score et des statistiques. Les exports CSV sont générés sur le poste de l'utilisateur.
- Les règles de points et de durée sont configurables par compétition. Le classement utilise les matchs terminés et départage les équipes à égalité par confrontations directes, différence de points et points marqués. Vérifier les règles propres à chaque championnat.
- Le responsable des académies de football et de basket dispose du registre financier en FCFA, des cotisations mensuelles par joueur et de l'inventaire. Les versements de cotisations sont inclus dans le solde financier. Les paiements partiels sont suivis. Les entraîneurs autorisés peuvent renseigner la disponibilité des joueurs de leurs catégories. Aucun diagnostic médical n'est enregistré.
- Les visiteurs voient les scores et classements des académies actives. Leurs écrans de scores sont actualisés toutes les 20 secondes lorsque la page est visible et connectée.

## Vérification et mise en service

1. Exécuter `npm test` dans ce dépôt. Le test `tests/academies-basket.test.js` exécute la proposition dans PostgreSQL embarqué avec un schéma minimal de test. Les contrôles d'autorisation réels doivent aussi être vérifiés sur une base de préproduction avec les rôles existants.
2. Vérifier la présence de `koki_sport`, de ses tables et de ses fonctions d'autorisation dans la base cible. Tester la proposition sur une copie de préproduction avec les données et contraintes réelles.
3. Après validation et sauvegarde, appliquer la proposition comme migration Supabase dans l'environnement cible. Elle ne doit pas être exécutée par le navigateur ou automatiquement lors du déploiement du site.
4. Déployer ensuite le site public compatible. Vérifier les rôles responsable, entraîneur et visiteur, un match terminé avec prolongation ou forfait, et les registres privés.
5. En cas de problème, désactiver l'accès aux nouvelles fonctions et conserver les données. Préparer une migration corrective avant toute suppression de tables.

Les tables ajoutées sont protégées par RLS. Les RPC contrôlent l'académie et les droits côté serveur. Les versions de fiches empêchent l'écrasement silencieux de modifications concurrentes.
