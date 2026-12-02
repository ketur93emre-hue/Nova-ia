-- NOVA AI — première structure de données
-- À exécuter dans Supabase > SQL Editor.
-- Les quotas restent à 0 tant que les offres Free/Premium ne sont pas définies.

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.credit_wallets (
  user_id uuid primary key references auth.users(id) on delete cascade,
  plan text not null default 'free' check (plan in ('free', 'premium')),
  balance integer not null default 0 check (balance >= 0),
  monthly_allowance integer not null default 0 check (monthly_allowance >= 0),
  period_start timestamptz,
  period_end timestamptz,
  updated_at timestamptz not null default now()
);

create table if not exists public.subscriptions (
  user_id uuid primary key references auth.users(id) on delete cascade,
  provider text,
  provider_customer_id text unique,
  provider_subscription_id text unique,
  status text not null default 'inactive',
  plan text not null default 'free' check (plan in ('free', 'premium')),
  current_period_start timestamptz,
  current_period_end timestamptz,
  updated_at timestamptz not null default now()
);

create table if not exists public.usage_events (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  feature text not null,
  credits_used integer not null check (credits_used > 0),
  status text not null default 'completed' check (status in ('pending', 'completed', 'failed', 'refunded')),
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists usage_events_user_created_idx
  on public.usage_events (user_id, created_at desc);

-- Crée automatiquement le profil, le portefeuille et l'entrée abonnement
-- lors de la création d'un compte Auth.
create or replace function public.handle_new_nova_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, display_name)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'display_name', ''));

  insert into public.credit_wallets (user_id) values (new.id);
  insert into public.subscriptions (user_id) values (new.id);

  return new;
end;
$$;

drop trigger if exists on_nova_user_created on auth.users;
create trigger on_nova_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_nova_user();

-- RLS : chaque client ne peut lire que ses propres informations.
alter table public.profiles enable row level security;
alter table public.credit_wallets enable row level security;
alter table public.subscriptions enable row level security;
alter table public.usage_events enable row level security;

drop policy if exists "Read own NOVA profile" on public.profiles;
create policy "Read own NOVA profile"
  on public.profiles for select to authenticated
  using ((select auth.uid()) = id);

drop policy if exists "Update own NOVA profile" on public.profiles;
create policy "Update own NOVA profile"
  on public.profiles for update to authenticated
  using ((select auth.uid()) = id)
  with check ((select auth.uid()) = id);

drop policy if exists "Read own NOVA wallet" on public.credit_wallets;
create policy "Read own NOVA wallet"
  on public.credit_wallets for select to authenticated
  using ((select auth.uid()) = user_id);

drop policy if exists "Read own NOVA subscription" on public.subscriptions;
create policy "Read own NOVA subscription"
  on public.subscriptions for select to authenticated
  using ((select auth.uid()) = user_id);

drop policy if exists "Read own NOVA usage" on public.usage_events;
create policy "Read own NOVA usage"
  on public.usage_events for select to authenticated
  using ((select auth.uid()) = user_id);

-- Dépense atomique de crédits. Le client ne peut dépenser que ses propres crédits.
-- Aucun endpoint client ne permet d'ajouter des crédits ou de changer le plan.
create or replace function public.nova_spend_credits(
  p_feature text,
  p_credits integer,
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
begin
  if v_user_id is null then
    raise exception 'Authentification requise';
  end if;

  if p_credits is null or p_credits <= 0 or p_credits > 10000 then
    raise exception 'Nombre de crédits invalide';
  end if;

  if p_feature is null or length(trim(p_feature)) = 0 then
    raise exception 'Fonctionnalité manquante';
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

  insert into public.usage_events (user_id, feature, credits_used, status, details)
  values (v_user_id, trim(p_feature), p_credits, 'completed', coalesce(p_details, '{}'::jsonb));

  return v_balance;
end;
$$;

revoke all on function public.nova_spend_credits(text, integer, jsonb) from public;
grant execute on function public.nova_spend_credits(text, integer, jsonb) to authenticated;

-- Les tables financières ne sont modifiables que par le serveur de confiance
-- (par exemple webhook de paiement), jamais directement par les clients.
revoke insert, update, delete on public.credit_wallets from anon, authenticated;
revoke insert, update, delete on public.subscriptions from anon, authenticated;
revoke insert, update, delete on public.usage_events from anon, authenticated;
