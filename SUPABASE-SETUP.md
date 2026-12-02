# NOVA AI — démarrage Supabase

## Étape 1 — Créer le projet
1. Ouvrir https://supabase.com et créer un compte.
2. Créer un nouveau projet nommé `nova-ai`.
3. Choisir un mot de passe fort pour la base de données et le conserver en lieu sûr.
4. Attendre la fin de la création du projet.

## Étape 2 — Créer les tables
1. Dans le tableau de bord Supabase, ouvrir **SQL Editor**.
2. Ouvrir le fichier `supabase/schema.sql` dans le dépôt NOVA AI.
3. Copier tout son contenu dans une nouvelle requête SQL.
4. Cliquer sur **Run**.
5. Vérifier que les tables `profiles`, `credit_wallets`, `subscriptions` et `usage_events` apparaissent dans **Table Editor**.

## Étape 3 — Ce que cette première version met en place
- Un profil et un portefeuille sont créés automatiquement à l'inscription.
- Chaque client ne peut lire que ses propres données.
- Les clients ne peuvent pas modifier directement leurs crédits ou leur abonnement.
- Une fonction SQL permet de débiter des crédits de façon atomique.
- Les quotas sont volontairement à zéro pour le moment : nous les fixerons avant d'ouvrir l'accès public.

## Sécurité importante
- Ne jamais publier la clé `service_role` ou une clé secrète Supabase dans GitHub ou dans le navigateur.
- La clé publique `publishable` (ou l'ancienne clé `anon`) peut être utilisée côté navigateur avec les règles RLS activées.
- Les crédits, changements de forfait et confirmations de paiement devront être pilotés par un serveur de confiance / webhook, pas par du JavaScript côté client.
- Ne pas activer les paiements réels avant d'avoir testé l'inscription, la connexion, les permissions et les quotas.

## À faire ensuite
1. Ajouter les identifiants publics Supabase à la configuration du site.
2. Construire les pages inscription / connexion.
3. Afficher le solde de crédits dans l'espace client.
4. Ajouter un backend sécurisé pour les générations IA et les événements de paiement.
