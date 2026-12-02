-- NOVA AI — sécurisation des débits et remboursements
-- Migration corrective : ne pas modifier la migration historique déjà exécutée.
-- À appliquer après revue dans Supabase SQL Editor.
--
-- Principe :
-- 1) Le navigateur ne choisit jamais le nombre de crédits.
-- 2) Seul un backend de confiance (Edge Function utilisant service_role)
--    peut appeler nova_spend_credits / nova_refund_credits.
-- 3) Le prix est lu dans credit_costs et doit être explicitement activé.

begin;

alter table public.credit_transactions
  add column if not exists variant text,
  add column if not exists related_request_id uuid;

create unique index if not exists credit_transactions_one_refund_per_debit
  on public.credit_transactions(user_id, related_request_id)
  where transaction_type = 'refund' and related_request_id is not null;

-- Le catalogue est consultable en lecture seule, et uniquement pour les tarifs activés.
alter table public.credit_costs enable row level security;
drop policy if exists "Read enabled NOVA credit costs" on public.credit_costs;
create policy "Read enabled NOVA credit costs"
  on public.credit_costs for select to anon, authenticated
  using (enabled = true);

revoke all on table public.credit_costs from public, anon, authenticated;
grant select on table public.credit_costs to anon, authenticated;

-- L'historique des transactions est visible uniquement par son propriétaire.
alter table public.credit_transactions enable row level security;
drop policy if exists "Read own NOVA credit transactions" on public.credit_transactions;
create policy "Read own NOVA credit transactions"
  on public.credit_transactions for select to authenticated
  using ((select auth.uid()) = user_id);

revoke all on table public.credit_transactions from public, anon, authenticated;
grant select on table public.credit_transactions to authenticated;

-- Retire l'ancien RPC client qui acceptait directement un nombre de crédits.
drop function if exists public.nova_spend_credits(text, integer, uuid, jsonb);
drop function if exists public.nova_spend_credits(text, integer, jsonb);

-- Débit sécurisé : le backend transmet l'utilisateur, la fonctionnalité et la variante.
-- Le montant est calculé exclusivement à partir du catalogue activé.
create function public.nova_spend_credits(
  p_user_id uuid,
  p_feature text,
  p_variant text,
  p_request_id uuid,
  p_details jsonb default '{}'::jsonb
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cost integer;
  v_balance integer;
  v_existing public.credit_transactions%rowtype;
begin
  if p_user_id is null or p_request_id is null then
    raise exception 'Utilisateur et identifiant de requête obligatoires';
  end if;
  if p_feature is null or length(trim(p_feature)) = 0
     or p_variant is null or length(trim(p_variant)) = 0 then
    raise exception 'Fonctionnalité et variante obligatoires';
  end if;

  -- Verrouille le portefeuille pour empêcher deux dépenses concurrentes.
  select balance into v_balance
    from public.credit_wallets
    where user_id = p_user_id
    for update;

  if not found then
    raise exception 'Portefeuille introuvable';
  end if;

  -- Une répétition du même appel ne débite jamais deux fois.
  select * into v_existing
    from public.credit_transactions
    where user_id = p_user_id and request_id = p_request_id;

  if found then
    if v_existing.transaction_type = 'debit'
       and v_existing.feature = trim(p_feature)
       and v_existing.variant = trim(p_variant) then
      return v_existing.balance_after;
    end if;
    raise exception 'Identifiant de requête déjà utilisé pour une autre opération';
  end if;

  -- Tarif verrouillé pendant cette transaction et obligatoirement activé.
  select credits into v_cost
    from public.credit_costs
    where feature = trim(p_feature)
      and variant = trim(p_variant)
      and enabled = true
    for share;

  if not found then
    raise exception 'Tarif indisponible pour cette fonctionnalité';
  end if;

  update public.credit_wallets
    set balance = balance - v_cost,
        updated_at = now()
    where user_id = p_user_id
      and balance >= v_cost
    returning balance into v_balance;

  if v_balance is null then
    raise exception 'Crédits insuffisants';
  end if;

  insert into public.credit_transactions
    (user_id, transaction_type, credits_delta, balance_after,
     feature, variant, description, request_id)
  values
    (p_user_id, 'debit', -v_cost, v_balance,
     trim(p_feature), trim(p_variant),
     coalesce(p_details ->> 'description', 'Utilisation de ' || trim(p_feature)),
     p_request_id);

  insert into public.usage_events
    (user_id, feature, credits_used, status, details)
  values
    (p_user_id, trim(p_feature), v_cost, 'completed',
     coalesce(p_details, '{}'::jsonb)
       || jsonb_build_object('variant', trim(p_variant), 'request_id', p_request_id::text));

  return v_balance;
end;
$$;

revoke all on function public.nova_spend_credits(uuid, text, text, uuid, jsonb)
  from public, anon, authenticated;
grant execute on function public.nova_spend_credits(uuid, text, text, uuid, jsonb)
  to service_role;

-- Retire aussi l'ancienne signature réservée au serveur pour éviter toute confusion.
drop function if exists public.nova_refund_credits(uuid, uuid, jsonb);

-- Remboursement sécurisé : une seule restitution par débit initial.
create function public.nova_refund_credits(
  p_user_id uuid,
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
  v_credits integer;
  v_balance integer;
  v_original_feature text;
  v_original_variant text;
  v_existing public.credit_transactions%rowtype;
begin
  if p_user_id is null or p_original_request_id is null or p_refund_request_id is null then
    raise exception 'Identifiants de remboursement obligatoires';
  end if;
  if p_original_request_id = p_refund_request_id then
    raise exception 'Les identifiants du débit et du remboursement doivent être différents';
  end if;

  select balance into v_balance
    from public.credit_wallets
    where user_id = p_user_id
    for update;

  if not found then
    raise exception 'Portefeuille introuvable';
  end if;

  -- Retry du même remboursement : renvoie le solde déjà enregistré.
  select * into v_existing
    from public.credit_transactions
    where user_id = p_user_id and request_id = p_refund_request_id;

  if found then
    if v_existing.transaction_type = 'refund'
       and v_existing.related_request_id = p_original_request_id then
      return v_existing.balance_after;
    end if;
    raise exception 'Identifiant de remboursement déjà utilisé';
  end if;

  select -credits_delta, feature, variant
    into v_credits, v_original_feature, v_original_variant
    from public.credit_transactions
    where user_id = p_user_id
      and request_id = p_original_request_id
      and transaction_type = 'debit'
    for update;

  if not found then
    raise exception 'Débit initial introuvable';
  end if;

  if exists (
    select 1 from public.credit_transactions
    where user_id = p_user_id
      and related_request_id = p_original_request_id
      and transaction_type = 'refund'
  ) then
    raise exception 'Ce débit a déjà été remboursé';
  end if;

  update public.credit_wallets
    set balance = balance + v_credits,
        updated_at = now()
    where user_id = p_user_id
    returning balance into v_balance;

  insert into public.credit_transactions
    (user_id, transaction_type, credits_delta, balance_after,
     feature, variant, description, request_id, related_request_id)
  values
    (p_user_id, 'refund', v_credits, v_balance,
     v_original_feature, v_original_variant,
     coalesce(p_details ->> 'description', 'Remboursement génération échouée'),
     p_refund_request_id, p_original_request_id);

  update public.usage_events
    set status = 'refunded'
    where user_id = p_user_id
      and details ->> 'request_id' = p_original_request_id::text
      and status = 'completed';

  return v_balance;
end;
$$;

revoke all on function public.nova_refund_credits(uuid, uuid, uuid, jsonb)
  from public, anon, authenticated;
grant execute on function public.nova_refund_credits(uuid, uuid, uuid, jsonb)
  to service_role;

-- La fonction de trigger ne doit pas être exposée comme RPC.
revoke all on function public.handle_new_nova_user() from public, anon, authenticated;

commit;
