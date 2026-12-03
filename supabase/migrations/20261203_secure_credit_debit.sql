-- NOVA AI — correction de sécurité du débit des crédits
-- Le navigateur ne transmet plus de montant de crédits.
-- Le serveur récupère le coût dans credit_costs (tarif activé uniquement).

drop function if exists public.nova_spend_credits(text, integer, uuid, jsonb);
drop function if exists public.nova_spend_credits(text, integer, jsonb);
drop function if exists public.nova_spend_credits(text, text, uuid, jsonb);

create function public.nova_spend_credits(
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
  v_user_id uuid := auth.uid();
  v_credits integer;
  v_balance integer;
  v_previous_balance integer;
begin
  if v_user_id is null then
    raise exception 'Authentification requise';
  end if;

  if p_request_id is null then
    raise exception 'Identifiant de requête obligatoire';
  end if;

  if p_feature is null or length(trim(p_feature)) = 0
     or p_variant is null or length(trim(p_variant)) = 0 then
    raise exception 'Fonctionnalité ou variante manquante';
  end if;

  -- Verrouille le portefeuille pour sérialiser les débits de ce compte.
  select balance into v_balance
    from public.credit_wallets
    where user_id = v_user_id
    for update;

  if not found then
    raise exception 'Portefeuille introuvable';
  end if;

  -- Idempotence : une même requête ne peut être facturée deux fois.
  select balance_after into v_previous_balance
    from public.credit_transactions
    where user_id = v_user_id and request_id = p_request_id;

  if found then
    return v_previous_balance;
  end if;

  -- Le coût vient exclusivement du catalogue contrôlé côté serveur.
  select credits into v_credits
    from public.credit_costs
    where feature = trim(p_feature)
      and variant = trim(p_variant)
      and enabled = true;

  if not found then
    raise exception 'Tarif indisponible pour cette fonctionnalité';
  end if;

  update public.credit_wallets
    set balance = balance - v_credits,
        updated_at = now()
    where user_id = v_user_id
      and balance >= v_credits
    returning balance into v_balance;

  if v_balance is null then
    raise exception 'Crédits insuffisants';
  end if;

  insert into public.credit_transactions
    (user_id, transaction_type, credits_delta, balance_after, feature, description, request_id)
  values
    (v_user_id, 'debit', -v_credits, v_balance, trim(p_feature),
     coalesce(p_details ->> 'description', 'Utilisation de ' || trim(p_feature)),
     p_request_id);

  insert into public.usage_events (user_id, feature, credits_used, status, details)
  values (
    v_user_id,
    trim(p_feature),
    v_credits,
    'pending',
    coalesce(p_details, '{}'::jsonb)
      || jsonb_build_object('request_id', p_request_id::text, 'variant', trim(p_variant))
  );

  return v_balance;
end;
$$;

revoke all on function public.nova_spend_credits(text, text, uuid, jsonb) from public, anon;
grant execute on function public.nova_spend_credits(text, text, uuid, jsonb) to authenticated;
