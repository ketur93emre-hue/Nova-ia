-- NOVA AI — système central de crédits (migration additive)
-- À exécuter une seule fois dans Supabase > SQL Editor.
-- Les tarifs sont enregistrés comme brouillon et restent désactivés tant que
-- les fournisseurs et les coûts réels n'ont pas été validés.

create table if not exists public.credit_transactions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  transaction_type text not null check (transaction_type in ('welcome', 'monthly_grant', 'purchase', 'debit', 'refund', 'adjustment')),
  credits_delta integer not null check (credits_delta <> 0),
  balance_after integer not null check (balance_after >= 0),
  feature text,
  description text,
  request_id uuid,
  created_at timestamptz not null default now()
);

create unique index if not exists credit_transactions_user_request_unique
  on public.credit_transactions(user_id, request_id)
  where request_id is not null;

create index if not exists credit_transactions_user_created_idx
  on public.credit_transactions(user_id, created_at desc);

alter table public.credit_transactions enable row level security;

drop policy if exists "Read own NOVA credit transactions" on public.credit_transactions;
create policy "Read own NOVA credit transactions"
  on public.credit_transactions for select to authenticated
  using ((select auth.uid()) = user_id);

revoke insert, update, delete on public.credit_transactions from anon, authenticated;
grant select on public.credit_transactions to authenticated;

-- Catalogue de consommation modifiable uniquement depuis un environnement de confiance.
create table if not exists public.credit_costs (
  id bigint generated always as identity primary key,
  feature text not null,
  variant text not null,
  credits integer not null check (credits > 0),
  enabled boolean not null default false,
  note text,
  updated_at timestamptz not null default now(),
  unique(feature, variant)
);

alter table public.credit_costs enable row level security;

drop policy if exists "Read enabled NOVA credit costs" on public.credit_costs;
create policy "Read enabled NOVA credit costs"
  on public.credit_costs for select to anon, authenticated
  using (enabled = true);

grant select on public.credit_costs to anon, authenticated;
revoke insert, update, delete on public.credit_costs from anon, authenticated;

insert into public.credit_costs(feature, variant, credits, enabled, note)
values
 ('image', 'standard', 8, false, 'Tarif brouillon : à valider avec le fournisseur image'),
 ('image', 'high', 15, false, 'Tarif brouillon : à valider avec le fournisseur image'),
 ('image', 'ultra', 25, false, 'Tarif brouillon : à valider avec le fournisseur image'),
 ('video', 'sora2_5s_720p', 35, false, 'Tarif brouillon : dépend du fournisseur et de la durée'),
 ('video', 'sora2_10s_720p', 70, false, 'Tarif brouillon : dépend du fournisseur et de la durée'),
 ('video', 'sora2_15s_720p', 105, false, 'Tarif brouillon : dépend du fournisseur et de la durée'),
 ('video', 'sora2pro_5s_720p', 100, false, 'Tarif brouillon : dépend du fournisseur et de la durée'),
 ('video', 'sora2pro_10s_720p', 200, false, 'Tarif brouillon : dépend du fournisseur et de la durée'),
 ('voice', 'standard_1000_chars', 3, false, 'Tarif brouillon : à valider avec le fournisseur vocal'),
 ('voice', 'premium_1000_chars', 6, false, 'Tarif brouillon : à valider avec le fournisseur vocal'),
 ('voice', 'transcription_1min', 1, false, 'Tarif brouillon : à valider avec le fournisseur vocal'),
 ('music', 'generation_30s', 6, false, 'Tarif brouillon : fournisseur musical non finalisé'),
 ('music', 'generation_1min', 12, false, 'Tarif brouillon : fournisseur musical non finalisé'),
 ('music', 'generation_2min', 24, false, 'Tarif brouillon : fournisseur musical non finalisé'),
 ('assistant', 'standard_message', 1, false, 'Tarif brouillon : à mesurer selon les tokens'),
 ('assistant', 'complex_message', 2, false, 'Tarif brouillon : à mesurer selon les tokens')
on conflict (feature, variant) do update
set credits = excluded.credits,
    note = excluded.note,
    updated_at = now();
-- Ne réactive pas automatiquement un tarif déjà désactivé.

-- Le portefeuille conserve un solde non négatif et trace le cadeau de bienvenue.
alter table public.credit_wallets
  add column if not exists welcome_granted_at timestamptz;

-- Fonction de débit atomique et idempotent : le même request_id ne débite jamais deux fois.
drop function if exists public.nova_spend_credits(text, integer, jsonb);
drop function if exists public.nova_spend_credits(text, integer, uuid, jsonb);

create function public.nova_spend_credits(
  p_feature text,
  p_credits integer,
  p_request_id uuid,
  p_details jsonb default '{}'::jsonb
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_balance integer;
  v_previous_balance integer;
begin
  if v_user_id is null then
    raise exception 'Authentification requise';
  end if;
  if p_request_id is null then
    raise exception 'Identifiant de requête obligatoire';
  end if;
  if p_credits is null or p_credits <= 0 or p_credits > 10000 then
    raise exception 'Nombre de crédits invalide';
  end if;
  if p_feature is null or length(trim(p_feature)) = 0 then
    raise exception 'Fonctionnalité manquante';
  end if;

  select balance into v_balance
    from public.credit_wallets
    where user_id = v_user_id
    for update;

  if not found then
    raise exception 'Portefeuille introuvable';
  end if;

  select balance_after into v_previous_balance
    from public.credit_transactions
    where user_id = v_user_id and request_id = p_request_id;

  if found then
    return v_previous_balance;
  end if;

  update public.credit_wallets
    set balance = balance - p_credits,
        updated_at = now()
    where user_id = v_user_id
      and balance >= p_credits
    returning balance into v_balance;

  if v_balance is null then
    raise exception 'Crédits insuffisants';
  end if;

  insert into public.credit_transactions
    (user_id, transaction_type, credits_delta, balance_after, feature, description, request_id)
  values
    (v_user_id, 'debit', -p_credits, v_balance, trim(p_feature),
     coalesce(p_details ->> 'description', 'Utilisation de ' || trim(p_feature)),
     p_request_id);

  insert into public.usage_events (user_id, feature, credits_used, status, details)
  values (v_user_id, trim(p_feature), p_credits, 'completed', coalesce(p_details, '{}'::jsonb) || jsonb_build_object('request_id', p_request_id::text));

  return v_balance;
end;
$$;

revoke all on function public.nova_spend_credits(text, integer, uuid, jsonb) from public;
grant execute on function public.nova_spend_credits(text, integer, uuid, jsonb) to authenticated;

-- Remboursement réservé au serveur (service_role), jamais au navigateur.
create or replace function public.nova_refund_credits(
  p_original_request_id uuid,
  p_refund_request_id uuid,
  p_details jsonb default '{}'::jsonb
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid;
  v_credits integer;
  v_balance integer;
begin
  if p_original_request_id is null or p_refund_request_id is null then
    raise exception 'Identifiants de remboursement obligatoires';
  end if;

  select user_id, -credits_delta into v_user_id, v_credits
    from public.credit_transactions
    where request_id = p_original_request_id
      and transaction_type = 'debit';

  if not found then
    raise exception 'Débit initial introuvable';
  end if;

  perform 1 from public.credit_wallets where user_id = v_user_id for update;

  select balance_after into v_balance
    from public.credit_transactions
    where user_id = v_user_id and request_id = p_refund_request_id;

  if found then
    return v_balance;
  end if;

  update public.credit_wallets
    set balance = balance + v_credits,
        updated_at = now()
    where user_id = v_user_id
    returning balance into v_balance;

  insert into public.credit_transactions
    (user_id, transaction_type, credits_delta, balance_after, description, request_id)
  values
    (v_user_id, 'refund', v_credits, v_balance,
     coalesce(p_details ->> 'description', 'Remboursement génération échouée'),
     p_refund_request_id);

  update public.usage_events
    set status = 'refunded'
    where user_id = v_user_id
      and created_at >= now() - interval '30 days'
      and status = 'completed'
      and details ->> 'request_id' = p_original_request_id::text;

  return v_balance;
end;
$$;

revoke all on function public.nova_refund_credits(uuid, uuid, jsonb) from public, anon, authenticated;
grant execute on function public.nova_refund_credits(uuid, uuid, jsonb) to service_role;

-- Attribution unique de 25 crédits de bienvenue aux comptes existants qui n'en ont pas reçu.
with eligible as (
  update public.credit_wallets
    set balance = balance + 25,
        welcome_granted_at = now(),
        updated_at = now()
    where welcome_granted_at is null
      and balance = 0
    returning user_id, balance
)
insert into public.credit_transactions
  (user_id, transaction_type, credits_delta, balance_after, description)
select user_id, 'welcome', 25, balance, '25 crédits de bienvenue NOVA AI'
from eligible;

-- Mise à jour du trigger pour les futurs comptes : 25 crédits une seule fois.
create or replace function public.handle_new_nova_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, display_name)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'display_name', ''));

  insert into public.credit_wallets (user_id, balance, welcome_granted_at)
  values (new.id, 25, now());

  insert into public.subscriptions (user_id) values (new.id);

  insert into public.credit_transactions
    (user_id, transaction_type, credits_delta, balance_after, description)
  values
    (new.id, 'welcome', 25, 25, '25 crédits de bienvenue NOVA AI');

  return new;
end;
$$;

-- Aucun crédit ni abonnement payant n'est créé automatiquement ici.
