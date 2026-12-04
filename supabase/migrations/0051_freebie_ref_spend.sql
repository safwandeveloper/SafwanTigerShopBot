-- Freebie claims now spend referral balance (shared pool with product
-- redemptions and conversions). Additive only: one new column, and the
-- three functions are replaced in place with the same signatures.

alter table public.freebie_claims
    add column if not exists refs_spent int not null default 0;

-- Atomic claim: now also checks the referral balance inside the same
-- transaction (same advisory lock key as before) and records how many
-- refs this claim cost, so releasing the claim refunds them automatically.
create or replace function public.claim_freebie(
    p_freebie_id bigint,
    p_user_id bigint
)
returns table (claim_id bigint, delivered text)
language plpgsql
security definer
set search_path = public
as $$
declare
    v_freebie public.freebies;
    v_used int;
    v_item public.freebie_items;
    v_delivered text;
    v_claim_id bigint;
    v_total int;
    v_spent int;
begin
    perform pg_advisory_xact_lock(hashtext('freebie_claim:' || p_user_id::text));

    select * into v_freebie from public.freebies where id = p_freebie_id for update;
    if not found or not v_freebie.active then
        raise exception 'FREEBIE_INACTIVE';
    end if;

    select count(*)::int into v_used
      from public.freebie_claims
     where freebie_id = p_freebie_id and user_id = p_user_id;
    if v_freebie.per_user_limit > 0 and v_used >= v_freebie.per_user_limit then
        raise exception 'FREEBIE_LIMIT';
    end if;

    if v_freebie.min_refs > 0 then
        perform pg_advisory_xact_lock(p_user_id);
        select greatest(
            0,
            (
                select count(*)::int
                  from public.referrals
                 where referrer_id = p_user_id
            )
            +
            coalesce((
                select sum(delta)
                  from public.referral_adjustments
                 where user_id = p_user_id
            ), 0)::int
        )
          into v_total;

        select
            coalesce((
                select sum(referral_cost)
                  from public.referral_redemptions
                 where user_id = p_user_id
            ), 0)::int
            +
            coalesce((
                select sum(refs_spent)
                  from public.referral_conversions
                 where user_id = p_user_id
            ), 0)::int
            +
            coalesce((
                select sum(refs_spent)
                  from public.freebie_claims
                 where user_id = p_user_id
            ), 0)::int
          into v_spent;

        if (v_total - v_spent) < v_freebie.min_refs then
            raise exception 'FREEBIE_REFS';
        end if;
    end if;

    if v_freebie.delivery_mode = 'items' then
        select * into v_item
          from public.freebie_items
         where freebie_id = p_freebie_id and claimed_at is null
         order by id
         limit 1
         for update skip locked;
        if not found then
            raise exception 'FREEBIE_OUT';
        end if;
        update public.freebie_items
           set claimed_by = p_user_id, claimed_at = now()
         where id = v_item.id;
        v_delivered := v_item.payload;
    else
        if v_freebie.stock is not null then
            if v_freebie.stock <= 0 then
                raise exception 'FREEBIE_OUT';
            end if;
            update public.freebies
               set stock = stock - 1, updated_at = now()
             where id = p_freebie_id;
        end if;
        v_delivered := v_freebie.content;
    end if;

    insert into public.freebie_claims (freebie_id, user_id, item_id, delivered, refs_spent)
    values (p_freebie_id, p_user_id, v_item.id, v_delivered, case when v_freebie.min_refs > 0 then v_freebie.min_refs else 0 end)
    returning id into v_claim_id;

    return query select v_claim_id, v_delivered;
end;
$$;

-- Product referral purchases must also count freebie spends, so the same
-- refs cannot be spent twice across pools.
create or replace function public.spend_referral_balance(
    p_user_id bigint,
    p_product_id bigint,
    p_order_id bigint,
    p_referral_cost int
)
returns table (
    total_referrals int,
    spent_referrals int,
    available_referrals int
)
language plpgsql
security definer
set search_path = public
as $$
declare
    v_total int;
    v_spent int;
begin
    if p_referral_cost <= 0 then
        raise exception 'INVALID_REFERRAL_COST';
    end if;

    perform pg_advisory_xact_lock(p_user_id);

    select greatest(
        0,
        (
            select count(*)::int
              from public.referrals
             where referrer_id = p_user_id
        )
        +
        coalesce((
            select sum(delta)
              from public.referral_adjustments
             where user_id = p_user_id
        ), 0)::int
    )
      into v_total;

    select
        coalesce((
            select sum(referral_cost)
              from public.referral_redemptions
             where user_id = p_user_id
        ), 0)::int
        +
        coalesce((
            select sum(refs_spent)
              from public.referral_conversions
             where user_id = p_user_id
        ), 0)::int
        +
        coalesce((
            select sum(refs_spent)
              from public.freebie_claims
             where user_id = p_user_id
        ), 0)::int
      into v_spent;

    if (v_total - v_spent) < p_referral_cost then
        raise exception 'INSUFFICIENT_REFERRALS';
    end if;

    insert into public.referral_redemptions (
        user_id,
        product_id,
        order_id,
        referral_cost
    )
    values (
        p_user_id,
        p_product_id,
        p_order_id,
        p_referral_cost
    );

    return query
    select
        v_total,
        v_spent + p_referral_cost,
        v_total - v_spent - p_referral_cost;
end;
$$;

-- Same for converting referrals to wallet balance.
create or replace function public.convert_referrals_to_wallet(
    p_user_id bigint,
    p_referral_cost int default 20,
    p_usdt_amount numeric default 1.00
)
returns table (
    total_referrals int,
    spent_referrals int,
    available_referrals int,
    converted_amount numeric,
    new_balance numeric
)
language plpgsql
security definer
set search_path = public
as $$
declare
    v_total int;
    v_spent int;
    v_available int;
    v_new_balance numeric;
begin
    if p_referral_cost <= 0 then
        raise exception 'INVALID_REFERRAL_COST';
    end if;
    if p_usdt_amount <= 0 then
        raise exception 'INVALID_CONVERSION_AMOUNT';
    end if;

    perform pg_advisory_xact_lock(p_user_id);

    select greatest(
        0,
        (
            select count(*)::int
              from public.referrals
             where referrer_id = p_user_id
        )
        +
        coalesce((
            select sum(delta)
              from public.referral_adjustments
             where user_id = p_user_id
        ), 0)::int
    )
      into v_total;

    select
        coalesce((
            select sum(referral_cost)
              from public.referral_redemptions
             where user_id = p_user_id
        ), 0)::int
        +
        coalesce((
            select sum(refs_spent)
              from public.referral_conversions
             where user_id = p_user_id
        ), 0)::int
        +
        coalesce((
            select sum(refs_spent)
              from public.freebie_claims
             where user_id = p_user_id
        ), 0)::int
      into v_spent;

    v_available := v_total - v_spent;

    if v_available < p_referral_cost then
        raise exception 'INSUFFICIENT_REFERRALS';
    end if;

    insert into public.referral_conversions (
        user_id,
        refs_spent,
        amount
    )
    values (
        p_user_id,
        p_referral_cost,
        p_usdt_amount
    );

    update public.users
       set balance = coalesce(balance, 0) + p_usdt_amount
     where telegram_id = p_user_id
     returning balance into v_new_balance;

    if v_new_balance is null then
        raise exception 'USER_NOT_FOUND';
    end if;

    return query
    select
        v_total,
        v_spent + p_referral_cost,
        v_total - v_spent - p_referral_cost,
        p_usdt_amount,
        v_new_balance;
end;
$$;
