-- ============================================================
-- ECON S1-S6 (2026-12-31, Jun approved): server-authoritative
-- economy RPCs. PREPARED ONLY - apply in Supabase SQL Editor
-- after 00-PREFLIGHT (read-only) and 01-ENUM-REALTY (alone).
-- Companion: REPORT.md (design, seed policy, rollout, client
-- contract), 03-VERIFY.sql, 04-ROLLBACK.sql.
--
--   S1 open_chest      server RNG + charge + inventory, atomic
--   S2 invest_kingdom  server state + cost table; full remaining
--                      amount allowed in ONE call (no 50 cap, so
--                      no 240-tap UX); server checks cost/balance
--   S3 trade_share     server unit price (real_asset_prices),
--                      client unitPrice no longer accepted;
--                      +-3% band abolished; 1% buy + 1% sell fee,
--                      10-min per-asset cooldown, 60-min min hold
--   S4 som_inventory + sell_item / buy_item / dismantle_item
--                      (ownership is a server row, save bag is
--                      only a display cache after this)
--   S5 som_treasury + som_treasury_ledger + classification
--                      table/function + operator report
--   S6 realty schema (properties/leases, rent/buy/sell RPCs)
--                      behind config flag realty_enabled=false
--
-- Rollout safety: applying this file does NOT break the current
-- client. Legacy som_transact paths keep working until an
-- operator flips config enforce_dedicated_rpc=true, which must
-- happen only after the client build that calls the new RPCs is
-- live. From that moment a ledger guard trigger rejects legacy
-- gacha/gacha_refund/kingdom_invest/share_*/shop_buy(item,
-- merchant gear)/shop_sell(non-potion) entries that did not come
-- through the dedicated RPCs. The exploit window therefore
-- closes at the flip, not at apply; do not flip early (old
-- client would dead-letter) and do not leave it off.
--
-- som_transact itself is NOT replaced (PATCH-193 version stays
-- byte-identical); the new RPCs write through the existing
-- som_apply_internal_ex, so wallet locking, idempotency keys,
-- the cumulative supply cap (PATCH-173) and som_kind_class
-- accounting all keep applying. Lock order everywhere is
-- wallet row first, then state rows - same as som_transact -
-- so the two paths cannot deadlock against each other.
--
-- Idempotent: safe to re-run. Config values and the one-time
-- legacy seed are never reset by a re-run.
-- ============================================================

begin;

-- ------------------------------------------------------------
-- 0. Hard prerequisites: abort before touching anything.
-- ------------------------------------------------------------
do $$
declare v_missing text := '';
begin
  if to_regclass('public.wallets') is null then v_missing := v_missing || ' wallets(SCHEMA)'; end if;
  if to_regclass('public.som_ledger') is null then v_missing := v_missing || ' som_ledger(SCHEMA)'; end if;
  if to_regclass('public.profiles') is null then v_missing := v_missing || ' profiles(SCHEMA)'; end if;
  if to_regclass('public.game_saves') is null then v_missing := v_missing || ' game_saves(SCHEMA)'; end if;
  if to_regclass('public.som_item_catalog') is null then v_missing := v_missing || ' som_item_catalog(PATCH-171)'; end if;
  if to_regclass('public.som_supply') is null then v_missing := v_missing || ' som_supply(PATCH-173)'; end if;
  if to_regclass('public.som_finance_state') is null then v_missing := v_missing || ' som_finance_state(PATCH-193)'; end if;
  if to_regprocedure('public.som_apply_internal_ex(uuid,public.ledger_kind,bigint,text,text,text,jsonb)') is null
    then v_missing := v_missing || ' som_apply_internal_ex(PATCH-171/173)'; end if;
  if to_regprocedure('public.is_operator()') is null
    then v_missing := v_missing || ' is_operator(SCHEMA)'; end if;
  if not exists (select 1 from pg_enum e join pg_type t on t.oid = e.enumtypid
                  where t.typname = 'ledger_kind' and e.enumlabel = 'realty_rent')
    then v_missing := v_missing || ' realty enum kinds(run 01-ENUM-REALTY alone first)'; end if;
  if v_missing <> '' then
    raise exception 'ECON S1-S6 prerequisites missing:%', v_missing;
  end if;
  if pg_get_functiondef(
       'public.som_transact(public.ledger_kind,bigint,text,text,text,jsonb)'
       ::regprocedure) not like '%som_finance_state%' then
    raise exception 'ECON S1-S6 requires PATCH-193 som_transact; apply 176->180->181->192->193 chain first (see 00-PREFLIGHT)';
  end if;
end $$;

create extension if not exists pgcrypto;

-- ------------------------------------------------------------
-- 1. Config (operator-flippable flags; re-runs never reset)
-- ------------------------------------------------------------
create table if not exists public.som_econ_config (
  key        text primary key,
  value      jsonb not null,
  updated_at timestamptz not null default now()
);
alter table public.som_econ_config enable row level security;
revoke all on table public.som_econ_config from public, anon, authenticated;
-- No policies on purpose: read/write only via security-definer
-- functions below (get_econ_state exposes the public subset).

insert into public.som_econ_config (key, value) values
  ('enforce_dedicated_rpc',     'false'::jsonb),
  ('realty_enabled',            'false'::jsonb),
  ('chest_price',               '300'::jsonb),
  ('share_buy_fee_bps',         '100'::jsonb),   -- 1.00%
  ('share_sell_fee_bps',        '100'::jsonb),   -- 1.00% (was 0.5%)
  ('share_cooldown_minutes',    '10'::jsonb),
  ('share_min_hold_minutes',    '60'::jsonb),
  ('share_price_max_age_minutes','180'::jsonb),
  ('share_allow_base_fallback', 'false'::jsonb),
  ('realty_sellback_bps',       '9000'::jsonb)   -- sell to treasury at 90%
on conflict (key) do nothing;

-- ------------------------------------------------------------
-- 2. Item catalog: rarity/secret columns + full 56-item upsert
--    (client ITEM_DEFS, meeting-exec-2026-12-31 build; prices
--    already include GRADE181). Chest pool = not starter,
--    not secret, by rarity: common 11 / rare 16 / epic 12 /
--    legendary 8.
-- ------------------------------------------------------------
alter table public.som_item_catalog
  add column if not exists rarity text,
  add column if not exists secret boolean not null default false;

insert into public.som_item_catalog (item_id, price, starter, rarity, secret) values
    ('basestaff',0,true,'common',false),
    ('baserobe',0,true,'common',false),
    ('basiccrown',0,true,'common',false),
    ('ember',50,false,'common',false),
    ('starwand',380,false,'rare',false),
    ('crescent',380,false,'rare',false),
    ('bow',7400,false,'epic',false),
    ('hammer',7400,false,'epic',false),
    ('fangs',650000,false,'legendary',false),
    ('inferno',995000,false,'legendary',false),
    ('robe',50,false,'common',false),
    ('plate',400,false,'rare',false),
    ('silk',6900,false,'epic',false),
    ('moonamulet',350,false,'rare',false),
    ('staramulet',6700,false,'epic',false),
    ('moonshield',60,false,'common',false),
    ('sapphireshield',420,false,'rare',false),
    ('aegis',8100,false,'epic',false),
    ('moonhood',50,false,'common',false),
    ('earhelm',400,false,'rare',false),
    ('crownhelm',780000,false,'legendary',false),
    ('stoneboots',50,false,'common',false),
    ('windboots',400,false,'rare',false),
    ('wingboots',605000,false,'legendary',false),
    ('coinamulet',480,false,'rare',false),
    ('cometrod',80,false,'common',false),
    ('ashstaff',65,false,'common',false),
    ('tidesword',510,false,'rare',false),
    ('stormbow',550,false,'rare',false),
    ('voidstaff',9000,false,'epic',false),
    ('sunhammer',8800,false,'epic',false),
    ('eclipsefangs',865000,false,'legendary',false),
    ('aurorawand',1040000,false,'legendary',false),
    ('embershield',80,false,'common',false),
    ('stormshield',480,false,'rare',false),
    ('frostaegis',8600,false,'epic',false),
    ('solaraegis',825000,false,'legendary',false),
    ('comethood',65,false,'common',false),
    ('frosthelm',450,false,'rare',false),
    ('stormhelm',480,false,'rare',false),
    ('voidcrown',1950,false,'epic',false),
    ('emberrobe',65,false,'common',false),
    ('frostplate',510,false,'rare',false),
    ('stormsilk',7800,false,'epic',false),
    ('auroraplate',955000,false,'legendary',false),
    ('emberamulet',80,false,'common',false),
    ('frostamulet',420,false,'rare',false),
    ('voidamulet',7600,false,'epic',false),
    ('emberboots',450,false,'rare',false),
    ('glacierboots',1750,false,'epic',false),
    ('phantomlantern',800000,false,'legendary',true),
    ('moonkey',10500,false,'epic',true),
    ('midnightboots',9500,false,'epic',true),
    ('umbraveil',9500,false,'epic',true),
    ('starweave',9500,false,'epic',true),
    ('dawnaegis',890000,false,'legendary',true)
on conflict (item_id) do update
  set price = excluded.price, starter = excluded.starter,
      rarity = excluded.rarity, secret = excluded.secret;

do $$ begin
  if not exists (select 1 from pg_constraint
                  where conname = 'som_item_catalog_rarity_check'
                    and conrelid = 'public.som_item_catalog'::regclass) then
    alter table public.som_item_catalog
      add constraint som_item_catalog_rarity_check
      check (rarity in ('common','rare','epic','legendary'));
  end if;
end $$;

-- Enhance cost rates (client ECO_RATES, ENH203 max +9). Used by
-- sell_item to value the enhance spend of a server-owned item.
create table if not exists public.som_enh_rates (
  rarity text not null check (rarity in ('common','rare','epic','legendary')),
  lv     int  not null check (lv between 0 and 8),
  rate   numeric not null check (rate > 0),
  primary key (rarity, lv)
);
alter table public.som_enh_rates enable row level security;
revoke all on table public.som_enh_rates from public, anon, authenticated;
insert into public.som_enh_rates (rarity, lv, rate) values
  ('common',0,.20),('common',1,.35),('common',2,.55),('common',3,.80),
  ('common',4,1.20),('common',5,1.70),('common',6,2.40),('common',7,3.30),
  ('common',8,4.50),
  ('rare',0,.103),('rare',1,.181),('rare',2,.284),('rare',3,.413),
  ('rare',4,.619),('rare',5,.867),('rare',6,1.214),('rare',7,1.700),
  ('rare',8,2.380),
  ('epic',0,.011),('epic',1,.019),('epic',2,.030),('epic',3,.043),
  ('epic',4,.065),('epic',5,.091),('epic',6,.127),('epic',7,.178),
  ('epic',8,.250),
  ('legendary',0,.0006),('legendary',1,.0010),('legendary',2,.0016),
  ('legendary',3,.0024),('legendary',4,.0036),('legendary',5,.0050),
  ('legendary',6,.0068),('legendary',7,.0092),('legendary',8,.0124)
on conflict (rarity, lv) do update set rate = excluded.rate;

-- ------------------------------------------------------------
-- 3. Server state tables (S1/S2/S4). RLS on, no policies, no
--    grants: only the security-definer RPCs below touch them.
--    Clients read their own state through get_econ_state().
-- ------------------------------------------------------------

-- S4: item ownership. The collection model is one copy per item
-- (client bag is a set; duplicates refund), so PK is (user,item).
-- Starter items are implicit and never stored here.
create table if not exists public.som_inventory (
  user_id     uuid not null references public.profiles(id) on delete cascade,
  item_id     text not null references public.som_item_catalog(item_id),
  source      text not null check (source in
                ('chest','shop','merchant','legacy_save','legacy_ledger','operator')),
  acq_price   bigint not null default 0 check (acq_price >= 0),
  enh_lv      int not null default 0 check (enh_lv between 0 and 9),
  acquired_at timestamptz not null default now(),
  primary key (user_id, item_id)
);
alter table public.som_inventory enable row level security;
revoke all on table public.som_inventory from public, anon, authenticated;

-- S1: chest counters. pulls drives the first-chest-free rule,
-- streak the no-3-commons rule, free_credits are kingdom
-- level-up chests granted by invest_kingdom (server-side, so a
-- free chest can no longer be claimed by calling drawChest).
create table if not exists public.som_chest_state (
  user_id      uuid primary key references public.profiles(id) on delete cascade,
  pulls        bigint not null default 0 check (pulls >= 0),
  streak       int not null default 0 check (streak between 0 and 2),
  free_credits int not null default 0 check (free_credits >= 0),
  updated_at   timestamptz not null default now()
);
alter table public.som_chest_state enable row level security;
revoke all on table public.som_chest_state from public, anon, authenticated;

-- S2: kingdom cost table (client KINGDOM_BUILDINGS costs) and
-- per-user building state. Total sink 56,210 SOM.
create table if not exists public.som_kingdom_buildings (
  building_id text primary key,
  costs       bigint[] not null check (cardinality(costs) = 3)
);
alter table public.som_kingdom_buildings enable row level security;
revoke all on table public.som_kingdom_buildings from public, anon, authenticated;
insert into public.som_kingdom_buildings (building_id, costs) values
  ('plaza',       array[60,400,1500]),
  ('garden',      array[150,900,2500]),
  ('library',     array[300,1500,4500]),
  ('vault',       array[600,3000,8000]),
  ('throne',      array[800,4000,10000]),
  ('observatory', array[1000,5000,12000])
on conflict (building_id) do update set costs = excluded.costs;

create table if not exists public.som_kingdom_state (
  user_id     uuid not null references public.profiles(id) on delete cascade,
  building_id text not null references public.som_kingdom_buildings(building_id),
  lv          int not null default 0 check (lv between 0 and 3),
  paid        bigint not null default 0 check (paid >= 0),
  updated_at  timestamptz not null default now(),
  primary key (user_id, building_id)
);
alter table public.som_kingdom_state enable row level security;
revoke all on table public.som_kingdom_state from public, anon, authenticated;

-- RPC idempotency receipts: replaying a call with the same key
-- returns the stored result byte-for-byte (a chest replay must
-- return the SAME item, not re-roll). Same key with a different
-- request is a conflict. Ledger entries use derived keys
-- (<key>:gacha, <key>:refund, ...) so som_apply_internal_ex
-- idempotency also holds underneath.
create table if not exists public.som_rpc_receipts (
  user_id         uuid not null references public.profiles(id) on delete cascade,
  rpc             text not null,
  idempotency_key text not null,
  request         jsonb not null,
  result          jsonb not null,
  created_at      timestamptz not null default now(),
  primary key (user_id, rpc, idempotency_key)
);
alter table public.som_rpc_receipts enable row level security;
revoke all on table public.som_rpc_receipts from public, anon, authenticated;

-- S3: trade timing on the PATCH-193 finance state.
alter table public.som_finance_state
  add column if not exists last_trade_at_btc  timestamptz,
  add column if not exists last_trade_at_gold timestamptz,
  add column if not exists last_buy_at_btc    timestamptz,
  add column if not exists last_buy_at_gold   timestamptz;

-- ------------------------------------------------------------
-- 4. S5: treasury + issuance/burn classification.
--    som_kind_class (supply-cap accounting, PATCH-173/193) is
--    preserved exactly and only extended with the realty kinds
--    as 'transfer'. The classification table is the economic
--    view on top: where each kind's SOM actually goes. The
--    treasury ledger records the flows the NEW RPCs move
--    (sinks in, buybacks/refunds/share payouts out). Legacy
--    som_transact flows are classified in the report view from
--    som_ledger directly, so nothing is double-counted: the
--    treasury balance is a memo account for dedicated-RPC
--    flows, and a negative balance means payouts exceeded
--    dedicated-RPC sink intake (implicit issuance to watch),
--    it never blocks a legitimate payout.
-- ------------------------------------------------------------
create table if not exists public.som_treasury (
  id         int primary key check (id = 1),
  balance    bigint not null default 0,
  updated_at timestamptz not null default now()
);
alter table public.som_treasury enable row level security;
revoke all on table public.som_treasury from public, anon, authenticated;
insert into public.som_treasury (id, balance) values (1, 0)
on conflict (id) do nothing;

create table if not exists public.som_treasury_ledger (
  id              uuid primary key default gen_random_uuid(),
  kind            public.ledger_kind not null,
  user_id         uuid references public.profiles(id) on delete set null,
  delta           bigint not null check (delta <> 0),
  balance_after   bigint not null,
  ref_type        text,
  ref_id          text,
  idempotency_key text not null unique,
  created_at      timestamptz not null default now()
);
create index if not exists som_treasury_ledger_time_idx
  on public.som_treasury_ledger (created_at desc);
alter table public.som_treasury_ledger enable row level security;
revoke all on table public.som_treasury_ledger from public, anon, authenticated;

create table if not exists public.som_kind_classification (
  kind         public.ledger_kind primary key,
  flow         text not null check (flow in
                 ('issuance','sink_burn','treasury_in','treasury_out',
                  'escrow','operator')),
  supply_class text not null check (supply_class in ('mint','burn','transfer')),
  description  text not null
);
alter table public.som_kind_classification enable row level security;
revoke all on table public.som_kind_classification from public, anon, authenticated;

insert into public.som_kind_classification (kind, flow, supply_class, description) values
  ('game_earn',        'issuance',    'mint',     'play/quest/card/secret rewards: new SOM, daily-capped'),
  ('local_migration',  'issuance',    'mint',     'one-time local-save migration'),
  ('poker_ai_mint',    'issuance',    'mint',     'house issuance on AI poker win'),
  ('poker_ai_burn',    'sink_burn',   'burn',     'AI poker loss sink'),
  ('potion_buy',       'sink_burn',   'burn',     'consumable sink'),
  ('reroll',           'sink_burn',   'burn',     'reroll sink'),
  ('levelup_shop',     'sink_burn',   'burn',     'heal/extra-pick sink'),
  ('gacha',            'treasury_in', 'burn',     'chest price to treasury (supply: burn)'),
  ('kingdom_invest',   'treasury_in', 'burn',     'kingdom sink to treasury (supply: burn)'),
  ('shop_buy',         'treasury_in', 'burn',     'item/skill/enhance/merchant/news spend to treasury'),
  ('gacha_refund',     'treasury_out','mint',     'duplicate refund paid by treasury'),
  ('shop_sell',        'treasury_out','mint',     'buyback paid by treasury, acquisition-capped'),
  ('bank_deposit',     'escrow',      'transfer', 'wallet -> vault (liability, not revenue)'),
  ('bank_withdraw',    'escrow',      'transfer', 'vault -> wallet'),
  ('bank_loan',        'treasury_out','transfer', 'loan principal out (receivable)'),
  ('bank_repay',       'treasury_in', 'transfer', 'principal + interest back'),
  ('share_buy',        'treasury_in', 'transfer', 'gross + buy fee to treasury'),
  ('share_sell',       'treasury_out','transfer', 'net payout; sell fee retained by treasury'),
  ('share_dividend',   'treasury_out','transfer', 'dividend (entitlement currently 0, STOCKS197)'),
  ('bank_interest',    'treasury_out','transfer', 'vault interest paid by treasury'),
  ('game_death_drop',  'escrow',      'transfer', 'death drop held for recovery'),
  ('game_death_recover','escrow',     'transfer', 'death drop recovered'),
  ('poker_buyin',      'escrow',      'transfer', 'wallet -> table stack'),
  ('poker_cashout',    'escrow',      'transfer', 'table stack -> wallet'),
  ('realty_rent',      'treasury_in', 'transfer', 'prepaid rent to treasury (S6, flag off)'),
  ('realty_deposit',   'escrow',      'transfer', 'lease deposit held (S6, flag off)'),
  ('realty_refund',    'escrow',      'transfer', 'lease deposit returned (S6, flag off)'),
  ('realty_buy',       'treasury_in', 'transfer', 'property purchase to treasury (S6, flag off)'),
  ('realty_sell',      'treasury_out','transfer', 'treasury buyback at sellback_bps (S6, flag off)'),
  ('operator_adjust',  'operator',    'mint',     'operator manual adjustment, sign decides mint/burn'),
  ('web3_claim',       'escrow',      'burn',     'reserved: claim lock/burn')
on conflict (kind) do update
  set flow = excluded.flow, supply_class = excluded.supply_class,
      description = excluded.description;

-- som_kind_class: PATCH-193 body verbatim + realty kinds as
-- 'transfer'. If a later patch replaces this function, it must
-- keep the realty entries or realty flows fall through to
-- mint/burn by sign.
create or replace function public.som_kind_class(
  p_kind public.ledger_kind, p_delta bigint)
returns text language sql immutable as $$
  select case
    when p_kind in ('poker_buyin','poker_cashout',
                    'game_death_drop','game_death_recover',
                    'bank_deposit','bank_withdraw','bank_loan','bank_repay',
                    'share_buy','share_sell','share_dividend',
                    'bank_interest',
                    'realty_rent','realty_deposit','realty_refund',
                    'realty_buy','realty_sell') then 'transfer'
    when p_delta > 0 then 'mint'
    else 'burn'
  end;
$$;
revoke all on function public.som_kind_class(public.ledger_kind, bigint)
  from public, anon, authenticated;

-- Classification lookup (economic flow for a kind).
create or replace function public.som_econ_classify(p_kind public.ledger_kind)
returns text language sql stable security definer set search_path = public
as $$
  select flow from public.som_kind_classification where kind = p_kind;
$$;
revoke all on function public.som_econ_classify(public.ledger_kind)
  from public, anon, authenticated;

-- ------------------------------------------------------------
-- 5. S6: realty schema (minimal lease/sale). Flag stays OFF:
--    every RPC below refuses while realty_enabled=false, and
--    no properties are seeded. An operator creates listings
--    with realty_upsert_property when Jun turns the feature on.
--    Prepaid rent only; no cron collection, no eviction, no
--    player-to-player market in this version.
-- ------------------------------------------------------------
create table if not exists public.som_realty_properties (
  property_id   text primary key,
  name          text not null,
  prop_kind     text not null check (prop_kind in ('shop','house','stall')),
  base_price    bigint not null check (base_price > 0),
  rent_per_week bigint not null check (rent_per_week > 0),
  deposit       bigint not null default 0 check (deposit >= 0),
  owner_id      uuid references public.profiles(id) on delete set null,
  status        text not null default 'listed'
                  check (status in ('listed','owned','leased','disabled')),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
alter table public.som_realty_properties enable row level security;
revoke all on table public.som_realty_properties from public, anon, authenticated;
-- Listings are public to signed-in players (read-only).
drop policy if exists realty_properties_read on public.som_realty_properties;
create policy realty_properties_read on public.som_realty_properties
  for select to authenticated using (true);
grant select on table public.som_realty_properties to authenticated;

create table if not exists public.som_realty_leases (
  lease_id      uuid primary key default gen_random_uuid(),
  property_id   text not null references public.som_realty_properties(property_id),
  tenant_id     uuid not null references public.profiles(id) on delete cascade,
  rent_per_week bigint not null check (rent_per_week > 0),
  deposit_paid  bigint not null default 0 check (deposit_paid >= 0),
  weeks         int not null check (weeks between 1 and 4),
  starts_at     timestamptz not null default now(),
  ends_at       timestamptz not null,
  status        text not null default 'active'
                  check (status in ('active','expired','terminated')),
  created_at    timestamptz not null default now()
);
create unique index if not exists som_realty_leases_one_active_idx
  on public.som_realty_leases (property_id) where status = 'active';
alter table public.som_realty_leases enable row level security;
revoke all on table public.som_realty_leases from public, anon, authenticated;
drop policy if exists realty_leases_read_own on public.som_realty_leases;
create policy realty_leases_read_own on public.som_realty_leases
  for select to authenticated using (tenant_id = auth.uid());
grant select on table public.som_realty_leases to authenticated;

-- ------------------------------------------------------------
-- 6. Internal helpers (never granted to clients).
--    Every public RPC: auth check -> set the guard GUC -> lock
--    wallet row -> receipt replay check -> state checks ->
--    ledger via som_apply_internal_ex -> state update ->
--    treasury record -> store receipt -> return result.
-- ------------------------------------------------------------
create or replace function public.som_econ_cfg(p_key text)
returns jsonb language sql stable security definer set search_path = public
as $$ select value from public.som_econ_config where key = p_key; $$;

create or replace function public.som_econ_cfg_bool(p_key text, p_default boolean)
returns boolean language sql stable security definer set search_path = public
as $$ select coalesce((public.som_econ_cfg(p_key))::boolean, p_default); $$;

create or replace function public.som_econ_cfg_int(p_key text, p_default bigint)
returns bigint language sql stable security definer set search_path = public
as $$ select coalesce((public.som_econ_cfg(p_key))::bigint, p_default); $$;

-- Marks this transaction as a dedicated-RPC flow for the ledger
-- guard trigger. Transaction-local; a PostgREST caller cannot
-- set it outside these functions.
create or replace function public.som_econ_begin()
returns uuid language plpgsql security definer set search_path = public
as $$
declare v_uid uuid := auth.uid();
begin
  if v_uid is null then raise exception 'not authenticated'; end if;
  perform set_config('som.econ_rpc', '1', true);
  return v_uid;
end; $$;

create or replace function public.som_econ_check_key(p_key text)
returns void language plpgsql immutable
as $$
begin
  if p_key is null or length(p_key) < 8 or length(p_key) > 180 then
    raise exception 'invalid idempotency key';
  end if;
end; $$;

-- Returns the stored result on replay, null on first call.
-- Caller must already hold the wallet row lock (serializes the
-- user's RPCs, so receipt check-then-insert cannot race).
create or replace function public.som_econ_receipt_get(
  p_uid uuid, p_rpc text, p_key text, p_request jsonb)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare v_row public.som_rpc_receipts%rowtype;
begin
  select * into v_row from public.som_rpc_receipts
   where user_id = p_uid and rpc = p_rpc and idempotency_key = p_key;
  if not found then return null; end if;
  if v_row.request <> p_request then
    raise exception 'idempotency key conflict: key reused with different request';
  end if;
  return v_row.result;
end; $$;

create or replace function public.som_econ_receipt_put(
  p_uid uuid, p_rpc text, p_key text, p_request jsonb, p_result jsonb)
returns void language plpgsql security definer set search_path = public
as $$
begin
  insert into public.som_rpc_receipts
    (user_id, rpc, idempotency_key, request, result)
  values (p_uid, p_rpc, p_key, p_request, p_result)
  on conflict (user_id, rpc, idempotency_key) do nothing;
end; $$;

-- Same 120/minute ledger rate limit as som_transact.
create or replace function public.som_econ_rate_check(p_uid uuid)
returns void language plpgsql security definer set search_path = public
as $$
declare v_recent int;
begin
  if public.is_operator() then return; end if;
  select count(*) into v_recent from public.som_ledger l
   where l.user_id = p_uid and l.created_at >= now() - interval '1 minute';
  if v_recent >= 120 then
    raise exception 'rate limit: too many SOM transactions, retry shortly';
  end if;
end; $$;

-- KST day start, same definition as som_transact daily caps.
create or replace function public.som_econ_day_start()
returns timestamptz language sql stable
as $$ select (date_trunc('day', now() at time zone 'Asia/Seoul')
              at time zone 'Asia/Seoul'); $$;

-- Plaza discount (client shopPrice): lv 0..3 -> 0/3/6/10% off.
create or replace function public.som_shop_price(p_uid uuid, p_price bigint)
returns bigint language plpgsql stable security definer set search_path = public
as $$
declare v_lv int; v_buff numeric;
begin
  select lv into v_lv from public.som_kingdom_state
   where user_id = p_uid and building_id = 'plaza';
  v_buff := case coalesce(v_lv, 0)
              when 1 then 0.03 when 2 then 0.06 when 3 then 0.10
              else 0 end;
  return greatest(1, ceil(p_price * (1 - v_buff))::bigint);
end; $$;

-- Cumulative enhance spend to reach p_lv (client enhSpent).
create or replace function public.som_enh_spent(p_item_id text, p_lv int)
returns bigint language plpgsql stable security definer set search_path = public
as $$
declare v_price bigint; v_total bigint;
begin
  select price into v_price from public.som_item_catalog where item_id = p_item_id;
  if v_price is null then return 0; end if;
  select coalesce(sum(ceil(greatest(50, v_price) * r.rate)), 0)::bigint
    into v_total
    from public.som_item_catalog c
    join public.som_enh_rates r on r.rarity = c.rarity and r.lv < p_lv
   where c.item_id = p_item_id;
  return coalesce(v_total, 0);
end; $$;

-- Client sellPrice: floor((min(price, acq) + 0.5*enhSpent)/3).
create or replace function public.som_sell_value(
  p_item_id text, p_acq bigint, p_enh_lv int)
returns bigint language plpgsql stable security definer set search_path = public
as $$
declare v_price bigint;
begin
  select price into v_price from public.som_item_catalog where item_id = p_item_id;
  if v_price is null then return 0; end if;
  return floor((least(v_price, p_acq)
                + 0.5 * public.som_enh_spent(p_item_id, p_enh_lv)) / 3)::bigint;
end; $$;

-- Treasury memo record (S5). Idempotent by key; never blocks.
create or replace function public.som_treasury_record(
  p_kind public.ledger_kind, p_uid uuid, p_delta bigint,
  p_ref_type text, p_ref_id text, p_key text)
returns bigint language plpgsql security definer set search_path = public
as $$
declare v_balance bigint; v_existing bigint;
begin
  if p_delta = 0 then
    select balance into v_balance from public.som_treasury where id = 1;
    return coalesce(v_balance, 0);
  end if;
  select balance_after into v_existing from public.som_treasury_ledger
   where idempotency_key = p_key;
  if found then return v_existing; end if;
  update public.som_treasury
     set balance = balance + p_delta, updated_at = now()
   where id = 1
   returning balance into v_balance;
  insert into public.som_treasury_ledger
    (kind, user_id, delta, balance_after, ref_type, ref_id, idempotency_key)
  values (p_kind, p_uid, p_delta, v_balance, p_ref_type, p_ref_id, p_key);
  return v_balance;
end; $$;

-- Server share price (S3). Single truth: PATCH-192
-- real_asset_prices.som_price, fresh within the configured age.
-- Optional base-price fallback (500/300) only if the operator
-- enables it; default is to refuse rather than trade on a
-- stale or invented price. Client-reported prices are gone.
create or replace function public.som_share_price(p_asset text)
returns bigint language plpgsql security definer set search_path = public
as $$
declare
  v_price bigint; v_fetched timestamptz; v_base bigint;
  v_max_age bigint := public.som_econ_cfg_int('share_price_max_age_minutes', 180);
begin
  v_base := case p_asset when 'btc' then 500 when 'gold' then 300 end;
  if v_base is null then
    raise exception 'not allowed: unknown share %', p_asset;
  end if;
  if to_regclass('public.real_asset_prices') is not null then
    execute 'select som_price, fetched_at from public.real_asset_prices'
          || ' where asset = $1'
      into v_price, v_fetched using p_asset;
  end if;
  if v_price is not null and v_price > 0 and v_fetched is not null
     and v_fetched >= now() - make_interval(mins => v_max_age::int) then
    return v_price;
  end if;
  if public.som_econ_cfg_bool('share_allow_base_fallback', false) then
    return v_base;
  end if;
  raise exception 'not allowed: server share price unavailable, retry later';
end; $$;

revoke all on function public.som_econ_cfg(text) from public, anon, authenticated;
revoke all on function public.som_econ_cfg_bool(text, boolean) from public, anon, authenticated;
revoke all on function public.som_econ_cfg_int(text, bigint) from public, anon, authenticated;
revoke all on function public.som_econ_begin() from public, anon, authenticated;
revoke all on function public.som_econ_check_key(text) from public, anon, authenticated;
revoke all on function public.som_econ_receipt_get(uuid, text, text, jsonb) from public, anon, authenticated;
revoke all on function public.som_econ_receipt_put(uuid, text, text, jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.som_econ_rate_check(uuid) from public, anon, authenticated;
revoke all on function public.som_econ_day_start() from public, anon, authenticated;
revoke all on function public.som_shop_price(uuid, bigint) from public, anon, authenticated;
revoke all on function public.som_enh_spent(text, int) from public, anon, authenticated;
revoke all on function public.som_sell_value(text, bigint, int) from public, anon, authenticated;
revoke all on function public.som_treasury_record(public.ledger_kind, uuid, bigint, text, text, text) from public, anon, authenticated;
revoke all on function public.som_share_price(text) from public, anon, authenticated;

-- ------------------------------------------------------------
-- 7. S1: open_chest. Server rolls rarity and item with
--    pgcrypto randomness, charges the plaza-discounted price,
--    and records ownership - all in one transaction. Odds and
--    pity rules replicate the client exactly: legendary 0.5%,
--    epic 7.5%, rare 24%, common 68%; a common roll becomes
--    rare on the first pull or after 2 commons in a row
--    (PRICE81B); no other pity (NOPITY184). First pull free;
--    kingdom level-up credits are spent before charging.
--    Duplicate -> refund min(600, floor(price/3)) (GRADE181).
--    Result: {item_id, rarity, outcome: 'inventory'|'dup_refund',
--             refund, cost, free, balance_after, pulls,
--             free_credits}
-- ------------------------------------------------------------
create or replace function public.open_chest(p_idempotency_key text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_uid uuid := public.som_econ_begin();
  v_request jsonb := jsonb_build_object('rpc', 'open_chest');
  v_result jsonb;
  v_balance bigint;
  v_state public.som_chest_state%rowtype;
  v_price bigint := public.som_econ_cfg_int('chest_price', 300);
  v_cost bigint; v_free boolean := false;
  v_roll double precision; v_rarity text; v_item text; v_item_price bigint;
  v_refund bigint := 0; v_outcome text; v_used_today bigint;
begin
  perform public.som_econ_check_key(p_idempotency_key);
  select w.balance into v_balance from public.wallets w
   where w.user_id = v_uid for update;
  if not found then raise exception 'wallet not found'; end if;

  v_result := public.som_econ_receipt_get(
    v_uid, 'open_chest', p_idempotency_key, v_request);
  if v_result is not null then return v_result; end if;
  perform public.som_econ_rate_check(v_uid);

  insert into public.som_chest_state (user_id) values (v_uid)
    on conflict (user_id) do nothing;
  select * into v_state from public.som_chest_state
   where user_id = v_uid for update;

  if v_state.free_credits > 0 then
    v_free := true; v_cost := 0;
    v_state.free_credits := v_state.free_credits - 1;
  elsif v_state.pulls = 0 then
    v_free := true; v_cost := 0;  -- first chest free (onboarding)
  else
    v_cost := public.som_shop_price(v_uid, v_price);
    if v_balance < v_cost then
      raise exception 'insufficient SOM balance';
    end if;
    -- legacy gacha daily spend cap 500,000 (som_transact)
    if not public.is_operator() then
      select coalesce(sum(abs(l.delta)), 0) into v_used_today
        from public.som_ledger l
       where l.user_id = v_uid and l.kind = 'gacha'
         and l.created_at >= public.som_econ_day_start();
      if v_used_today + v_cost > 500000 then
        raise exception 'daily cap exceeded for kind gacha';
      end if;
    end if;
  end if;

  -- Server RNG: 53-bit uniform from pgcrypto bytes.
  v_roll := (('x' || encode(gen_random_bytes(7), 'hex'))::bit(56)::bigint
             >> 3)::double precision / 9007199254740992.0;
  v_rarity := case
    when v_roll < 0.005 then 'legendary'
    when v_roll < 0.005 + 0.075 then 'epic'
    when v_roll < 0.005 + 0.075 + 0.24 then 'rare'
    else 'common' end;
  if v_rarity = 'common'
     and (v_state.streak >= 2 or v_state.pulls + 1 = 1) then
    v_rarity := 'rare';
  end if;

  select c.item_id, c.price into v_item, v_item_price
    from public.som_item_catalog c
   where c.rarity = v_rarity and not c.starter and not c.secret
   order by gen_random_uuid()
   limit 1;
  if v_item is null then
    raise exception 'chest pool empty for rarity %', v_rarity;
  end if;

  if v_cost > 0 then
    select e.balance_after into v_balance
      from public.som_apply_internal_ex(v_uid, 'gacha', -v_cost,
        p_idempotency_key || ':gacha', 'chest', v_item,
        jsonb_build_object('via', 'open_chest', 'rarity', v_rarity)) e;
    perform public.som_treasury_record('gacha', v_uid, v_cost,
      'chest', v_item, p_idempotency_key || ':treasury:gacha');
  end if;

  if exists (select 1 from public.som_inventory i
              where i.user_id = v_uid and i.item_id = v_item) then
    v_outcome := 'dup_refund';
    v_refund := least(600, floor(v_item_price / 3))::bigint;
    if v_refund > 0 then
      select e.balance_after into v_balance
        from public.som_apply_internal_ex(v_uid, 'gacha_refund', v_refund,
          p_idempotency_key || ':refund', 'item', v_item,
          jsonb_build_object('via', 'open_chest', 'rarity', v_rarity)) e;
      perform public.som_treasury_record('gacha_refund', v_uid, -v_refund,
        'item', v_item, p_idempotency_key || ':treasury:refund');
    end if;
  else
    v_outcome := 'inventory';
    insert into public.som_inventory (user_id, item_id, source, acq_price)
    values (v_uid, v_item, 'chest', v_price);
  end if;

  update public.som_chest_state set
    pulls = pulls + 1,
    streak = case when v_rarity = 'common' then streak + 1 else 0 end,
    free_credits = v_state.free_credits,
    updated_at = now()
   where user_id = v_uid
   returning pulls, free_credits into v_state.pulls, v_state.free_credits;

  v_result := jsonb_build_object(
    'item_id', v_item, 'rarity', v_rarity, 'outcome', v_outcome,
    'refund', v_refund, 'cost', v_cost, 'free', v_free,
    'balance_after', v_balance, 'pulls', v_state.pulls,
    'free_credits', v_state.free_credits);
  perform public.som_econ_receipt_put(
    v_uid, 'open_chest', p_idempotency_key, v_request, v_result);
  return v_result;
end; $$;
revoke all on function public.open_chest(text) from public, anon;
grant execute on function public.open_chest(text) to authenticated;

-- ------------------------------------------------------------
-- 8. S2: invest_kingdom. Server holds (lv, paid) and the cost
--    table. p_amount null = pay the full remaining cost of the
--    current level in one call (Jun policy: full amount
--    allowed, server verifies cost table and balance - the
--    old per-call 50 cap and its 240-tap UX are gone on this
--    path). A partial amount (1..remaining) is also accepted
--    for the "ADD 50" style button. Overpaying the level is
--    rejected, never silently clamped. Level-up grants one
--    free-chest credit, spent by open_chest.
--    Result: {building_id, lv, paid, cost, remaining, spent,
--             leveled_up, free_credits, balance_after}
-- ------------------------------------------------------------
create or replace function public.invest_kingdom(
  p_building_id text, p_amount bigint, p_idempotency_key text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_uid uuid := public.som_econ_begin();
  v_request jsonb := jsonb_build_object(
    'building_id', p_building_id, 'amount', p_amount);
  v_result jsonb;
  v_balance bigint;
  v_costs bigint[];
  v_state public.som_kingdom_state%rowtype;
  v_cost bigint; v_remaining bigint; v_pay bigint;
  v_leveled boolean := false; v_free_credits int;
begin
  perform public.som_econ_check_key(p_idempotency_key);
  select w.balance into v_balance from public.wallets w
   where w.user_id = v_uid for update;
  if not found then raise exception 'wallet not found'; end if;

  v_result := public.som_econ_receipt_get(
    v_uid, 'invest_kingdom', p_idempotency_key, v_request);
  if v_result is not null then return v_result; end if;
  perform public.som_econ_rate_check(v_uid);

  select costs into v_costs from public.som_kingdom_buildings
   where building_id = p_building_id;
  if v_costs is null then
    raise exception 'not allowed: unknown building %', p_building_id;
  end if;

  insert into public.som_kingdom_state (user_id, building_id)
  values (v_uid, p_building_id)
  on conflict (user_id, building_id) do nothing;
  select * into v_state from public.som_kingdom_state
   where user_id = v_uid and building_id = p_building_id for update;

  if v_state.lv >= 3 then
    raise exception 'not allowed: building already max level';
  end if;
  v_cost := v_costs[v_state.lv + 1];
  v_remaining := v_cost - v_state.paid;

  v_pay := coalesce(p_amount, v_remaining);
  if v_pay <= 0 then raise exception 'amount must be positive'; end if;
  if v_pay > v_remaining then
    raise exception 'amount exceeds remaining kingdom cost';
  end if;
  if v_balance < v_pay then
    raise exception 'insufficient SOM balance';
  end if;

  select e.balance_after into v_balance
    from public.som_apply_internal_ex(v_uid, 'kingdom_invest', -v_pay,
      p_idempotency_key || ':invest', 'building', p_building_id,
      jsonb_build_object('via', 'invest_kingdom',
                         'lv_before', v_state.lv)) e;
  perform public.som_treasury_record('kingdom_invest', v_uid, v_pay,
    'building', p_building_id, p_idempotency_key || ':treasury:invest');

  v_state.paid := v_state.paid + v_pay;
  if v_state.paid >= v_cost then
    v_state.lv := v_state.lv + 1;
    v_state.paid := 0;
    v_leveled := true;
  end if;
  update public.som_kingdom_state
     set lv = v_state.lv, paid = v_state.paid, updated_at = now()
   where user_id = v_uid and building_id = p_building_id;

  if v_leveled then
    insert into public.som_chest_state (user_id, free_credits)
    values (v_uid, 1)
    on conflict (user_id) do update
      set free_credits = public.som_chest_state.free_credits + 1,
          updated_at = now();
  end if;
  select coalesce(free_credits, 0) into v_free_credits
    from public.som_chest_state where user_id = v_uid;

  v_result := jsonb_build_object(
    'building_id', p_building_id, 'lv', v_state.lv,
    'paid', v_state.paid,
    'cost', case when v_state.lv < 3 then v_costs[v_state.lv + 1] end,
    'remaining', case when v_state.lv < 3
                      then v_costs[v_state.lv + 1] - v_state.paid
                      else 0 end,
    'spent', v_pay, 'amount', v_pay, 'leveled_up', v_leveled,
    'free_credits', coalesce(v_free_credits, 0),
    'balance_after', v_balance);
  perform public.som_econ_receipt_put(
    v_uid, 'invest_kingdom', p_idempotency_key, v_request, v_result);
  return v_result;
end; $$;
revoke all on function public.invest_kingdom(text, bigint, text) from public, anon;
grant execute on function public.invest_kingdom(text, bigint, text) to authenticated;

-- ------------------------------------------------------------
-- 9. S3: trade_share. The server sets the unit price from
--    PATCH-192 real_asset_prices; the client sends only asset,
--    side and share count. The old client-reported unitPrice
--    with its +-3% acceptance band (a ~5.65% round-trip
--    arbitrage) is abolished. Fees: 1% buy + 1% sell (config
--    bps). Anti-churn: 10-minute per-asset cooldown and a
--    60-minute minimum hold after the last buy of that asset
--    (prices refresh hourly, so same-bucket round trips are
--    blocked). Holdings stay in som_finance_state (PATCH-193).
--    Result: {asset, side, shares, unit_price, gross, fee,
--             total, held_after, balance_after}
--    total = amount debited (buy) or credited (sell).
-- ------------------------------------------------------------
create or replace function public.trade_share(
  p_asset text, p_side text, p_shares int, p_idempotency_key text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_uid uuid := public.som_econ_begin();
  v_request jsonb := jsonb_build_object(
    'asset', p_asset, 'side', p_side, 'shares', p_shares);
  v_result jsonb;
  v_balance bigint;
  v_fin public.som_finance_state%rowtype;
  v_held int; v_last_trade timestamptz; v_last_buy timestamptz;
  v_price bigint; v_gross bigint; v_fee bigint; v_total bigint;
  v_fee_bps bigint;
  v_cooldown bigint := public.som_econ_cfg_int('share_cooldown_minutes', 10);
  v_min_hold bigint := public.som_econ_cfg_int('share_min_hold_minutes', 60);
begin
  perform public.som_econ_check_key(p_idempotency_key);
  if p_asset not in ('btc', 'gold') then
    raise exception 'not allowed: unknown share %', p_asset;
  end if;
  if p_side not in ('buy', 'sell') then
    raise exception 'not allowed: side must be buy or sell';
  end if;
  if p_shares is null or p_shares < 1 or p_shares > 100 then
    raise exception 'not allowed: shares must be 1..100';
  end if;

  select w.balance into v_balance from public.wallets w
   where w.user_id = v_uid for update;
  if not found then raise exception 'wallet not found'; end if;

  v_result := public.som_econ_receipt_get(
    v_uid, 'trade_share', p_idempotency_key, v_request);
  if v_result is not null then return v_result; end if;
  perform public.som_econ_rate_check(v_uid);

  insert into public.som_finance_state (user_id) values (v_uid)
    on conflict (user_id) do nothing;
  select * into v_fin from public.som_finance_state
   where user_id = v_uid for update;
  if p_asset = 'btc' then
    v_held := v_fin.shares_btc;
    v_last_trade := v_fin.last_trade_at_btc;
    v_last_buy := v_fin.last_buy_at_btc;
  else
    v_held := v_fin.shares_gold;
    v_last_trade := v_fin.last_trade_at_gold;
    v_last_buy := v_fin.last_buy_at_gold;
  end if;

  if not public.is_operator() then
    if v_last_trade is not null
       and v_last_trade > now() - make_interval(mins => v_cooldown::int) then
      raise exception 'not allowed: share trade cooldown, retry later';
    end if;
    if p_side = 'sell' and v_last_buy is not null
       and v_last_buy > now() - make_interval(mins => v_min_hold::int) then
      raise exception 'not allowed: minimum hold period, retry later';
    end if;
  end if;

  v_price := public.som_share_price(p_asset);
  v_gross := v_price * p_shares;
  if v_gross > 100000 then
    raise exception 'amount exceeds per-call cap';
  end if;
  v_fee_bps := public.som_econ_cfg_int(
    case when p_side = 'buy' then 'share_buy_fee_bps'
         else 'share_sell_fee_bps' end, 100);
  v_fee := ceil(v_gross * v_fee_bps / 10000.0)::bigint;

  if p_side = 'buy' then
    if v_held + p_shares > 100 then
      raise exception 'cap exceeded: 100 shares per firm';
    end if;
    v_total := v_gross + v_fee;
    if v_balance < v_total then
      raise exception 'insufficient SOM balance';
    end if;
    select e.balance_after into v_balance
      from public.som_apply_internal_ex(v_uid, 'share_buy', -v_total,
        p_idempotency_key || ':trade', 'share', p_asset,
        jsonb_build_object('via', 'trade_share', 'shares', p_shares,
          'unitPrice', v_price, 'gross', v_gross, 'fee', v_fee)) e;
    perform public.som_treasury_record('share_buy', v_uid, v_total,
      'share', p_asset, p_idempotency_key || ':treasury:trade');
    v_held := v_held + p_shares;
  else
    if p_shares > v_held then
      raise exception 'exceeds recorded share holding';
    end if;
    v_total := v_gross - v_fee;
    if v_total <= 0 then
      raise exception 'sell amount does not match recorded share price';
    end if;
    select e.balance_after into v_balance
      from public.som_apply_internal_ex(v_uid, 'share_sell', v_total,
        p_idempotency_key || ':trade', 'share', p_asset,
        jsonb_build_object('via', 'trade_share', 'shares', p_shares,
          'unitPrice', v_price, 'gross', v_gross, 'fee', v_fee)) e;
    perform public.som_treasury_record('share_sell', v_uid, -v_total,
      'share', p_asset, p_idempotency_key || ':treasury:trade');
    v_held := v_held - p_shares;
  end if;

  update public.som_finance_state set
    shares_btc  = case when p_asset = 'btc'  then v_held else shares_btc end,
    shares_gold = case when p_asset = 'gold' then v_held else shares_gold end,
    last_trade_at_btc  = case when p_asset = 'btc'  then now() else last_trade_at_btc end,
    last_trade_at_gold = case when p_asset = 'gold' then now() else last_trade_at_gold end,
    last_buy_at_btc  = case when p_asset = 'btc'  and p_side = 'buy' then now() else last_buy_at_btc end,
    last_buy_at_gold = case when p_asset = 'gold' and p_side = 'buy' then now() else last_buy_at_gold end,
    updated_at = now()
   where user_id = v_uid;

  v_result := jsonb_build_object(
    'asset', p_asset, 'side', p_side, 'shares', p_shares,
    'unit_price', v_price, 'gross', v_gross, 'fee', v_fee,
    'total', v_total, 'amount', v_total, 'held_after', v_held,
    'balance_after', v_balance);
  perform public.som_econ_receipt_put(
    v_uid, 'trade_share', p_idempotency_key, v_request, v_result);
  return v_result;
end; $$;
revoke all on function public.trade_share(text, text, int, text) from public, anon;
grant execute on function public.trade_share(text, text, int, text) to authenticated;

-- ------------------------------------------------------------
-- 10. S4: buy_item / sell_item / dismantle_item.
--     buy_item channels:
--       'shop'     catalog price, plaza discount, non-secret
--       'merchant' secret-merchant offer; the client reports
--                  the offered discount but the server caps it
--                  at the client's own offer tables (secret:
--                  legendary 15%, other 20%; normal: common
--                  40%, rare 35%, epic 25%, legendary 10%).
--                  Claiming the max discount every time is
--                  bounded and equivalent to re-rolling the
--                  merchant; it cannot go below the floor.
--     sell_item pays the client sellPrice formula from server
--     acq_price/enh_lv and deletes the ownership row. Daily
--     sell cap 400,000 and per-call cap 370,000 replicate
--     PATCH-181/193. Potion selling stays on the legacy path.
--     dismantle_item deletes the row and returns the shard
--     yield (client ECO_SHARD_YIELD + enh_lv) so a dismantled
--     item cannot also be sold.
-- ------------------------------------------------------------
create or replace function public.buy_item(
  p_item_id text, p_channel text, p_discount_bps int,
  p_idempotency_key text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_uid uuid := public.som_econ_begin();
  v_request jsonb := jsonb_build_object('item_id', p_item_id,
    'channel', p_channel, 'discount_bps', coalesce(p_discount_bps, 0));
  v_result jsonb;
  v_balance bigint;
  v_item public.som_item_catalog%rowtype;
  v_max_disc_bps int; v_disc_bps int := coalesce(p_discount_bps, 0);
  v_price bigint; v_used_today bigint;
begin
  perform public.som_econ_check_key(p_idempotency_key);
  if p_channel not in ('shop', 'merchant') then
    raise exception 'not allowed: unknown buy channel %', p_channel;
  end if;
  if v_disc_bps < 0 or v_disc_bps > 10000 then
    raise exception 'not allowed: discount out of range';
  end if;

  select w.balance into v_balance from public.wallets w
   where w.user_id = v_uid for update;
  if not found then raise exception 'wallet not found'; end if;

  v_result := public.som_econ_receipt_get(
    v_uid, 'buy_item', p_idempotency_key, v_request);
  if v_result is not null then return v_result; end if;
  perform public.som_econ_rate_check(v_uid);

  select * into v_item from public.som_item_catalog where item_id = p_item_id;
  if not found or v_item.starter then
    raise exception 'item not sellable';
  end if;
  if exists (select 1 from public.som_inventory i
              where i.user_id = v_uid and i.item_id = p_item_id) then
    raise exception 'not allowed: item already owned';
  end if;

  if p_channel = 'shop' then
    if v_item.secret then
      raise exception 'not allowed: secret item is merchant only';
    end if;
    if v_disc_bps <> 0 then
      raise exception 'not allowed: shop price has no discount';
    end if;
    v_price := public.som_shop_price(v_uid, v_item.price);
  else
    v_max_disc_bps := case
      when v_item.secret and v_item.rarity = 'legendary' then 1500
      when v_item.secret then 2000
      when v_item.rarity = 'common' then 4000
      when v_item.rarity = 'rare' then 3500
      when v_item.rarity = 'epic' then 2500
      else 1000 end;
    if v_disc_bps > v_max_disc_bps then
      raise exception 'buy amount exceeds item price';
    end if;
    v_price := public.som_shop_price(v_uid,
      ceil(v_item.price * (10000 - v_disc_bps) / 10000.0)::bigint);
  end if;

  if v_balance < v_price then
    raise exception 'insufficient SOM balance';
  end if;
  if not public.is_operator() then
    select coalesce(sum(abs(l.delta)), 0) into v_used_today
      from public.som_ledger l
     where l.user_id = v_uid and l.kind = 'shop_buy'
       and l.created_at >= public.som_econ_day_start();
    if v_used_today + v_price > 2000000 then
      raise exception 'daily cap exceeded for kind shop_buy';
    end if;
  end if;

  select e.balance_after into v_balance
    from public.som_apply_internal_ex(v_uid, 'shop_buy', -v_price,
      p_idempotency_key || ':buy', p_channel, p_item_id,
      jsonb_build_object('via', 'buy_item', 'channel', p_channel,
        'discount_bps', v_disc_bps, 'catalog_price', v_item.price)) e;
  perform public.som_treasury_record('shop_buy', v_uid, v_price,
    p_channel, p_item_id, p_idempotency_key || ':treasury:buy');

  insert into public.som_inventory (user_id, item_id, source, acq_price)
  values (v_uid, p_item_id,
          case when p_channel = 'merchant' then 'merchant' else 'shop' end,
          v_price);

  v_result := jsonb_build_object(
    'item_id', p_item_id, 'channel', p_channel, 'price', v_price,
    'balance_after', v_balance);
  perform public.som_econ_receipt_put(
    v_uid, 'buy_item', p_idempotency_key, v_request, v_result);
  return v_result;
end; $$;
revoke all on function public.buy_item(text, text, int, text) from public, anon;
grant execute on function public.buy_item(text, text, int, text) to authenticated;

create or replace function public.sell_item(
  p_item_id text, p_idempotency_key text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_uid uuid := public.som_econ_begin();
  v_request jsonb := jsonb_build_object('item_id', p_item_id);
  v_result jsonb;
  v_balance bigint;
  v_inv public.som_inventory%rowtype;
  v_gain bigint; v_used_today bigint;
begin
  perform public.som_econ_check_key(p_idempotency_key);
  select w.balance into v_balance from public.wallets w
   where w.user_id = v_uid for update;
  if not found then raise exception 'wallet not found'; end if;

  v_result := public.som_econ_receipt_get(
    v_uid, 'sell_item', p_idempotency_key, v_request);
  if v_result is not null then return v_result; end if;
  perform public.som_econ_rate_check(v_uid);

  select * into v_inv from public.som_inventory
   where user_id = v_uid and item_id = p_item_id for update;
  if not found then
    raise exception 'item not in server inventory';
  end if;

  v_gain := public.som_sell_value(p_item_id, v_inv.acq_price, v_inv.enh_lv);
  if v_gain <= 0 then
    raise exception 'item not sellable';
  end if;
  if v_gain > 370000 then
    raise exception 'sell amount exceeds recorded item value';
  end if;
  if not public.is_operator() then
    select coalesce(sum(l.delta), 0) into v_used_today
      from public.som_ledger l
     where l.user_id = v_uid and l.kind = 'shop_sell'
       and l.created_at >= public.som_econ_day_start();
    if v_used_today + v_gain > 400000 then
      raise exception 'daily cap exceeded for kind shop_sell';
    end if;
  end if;

  delete from public.som_inventory
   where user_id = v_uid and item_id = p_item_id;

  select e.balance_after into v_balance
    from public.som_apply_internal_ex(v_uid, 'shop_sell', v_gain,
      p_idempotency_key || ':sell', 'item', p_item_id,
      jsonb_build_object('via', 'sell_item',
        'acq_price', v_inv.acq_price, 'enh_lv', v_inv.enh_lv,
        'source', v_inv.source)) e;
  perform public.som_treasury_record('shop_sell', v_uid, -v_gain,
    'item', p_item_id, p_idempotency_key || ':treasury:sell');

  v_result := jsonb_build_object(
    'item_id', p_item_id, 'gain', v_gain, 'amount', v_gain,
    'balance_after', v_balance);
  perform public.som_econ_receipt_put(
    v_uid, 'sell_item', p_idempotency_key, v_request, v_result);
  return v_result;
end; $$;
revoke all on function public.sell_item(text, text) from public, anon;
grant execute on function public.sell_item(text, text) to authenticated;

create or replace function public.dismantle_item(
  p_item_id text, p_idempotency_key text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_uid uuid := public.som_econ_begin();
  v_request jsonb := jsonb_build_object('item_id', p_item_id);
  v_result jsonb;
  v_balance bigint;
  v_inv public.som_inventory%rowtype;
  v_rarity text; v_shards int;
begin
  perform public.som_econ_check_key(p_idempotency_key);
  select w.balance into v_balance from public.wallets w
   where w.user_id = v_uid for update;
  if not found then raise exception 'wallet not found'; end if;

  v_result := public.som_econ_receipt_get(
    v_uid, 'dismantle_item', p_idempotency_key, v_request);
  if v_result is not null then return v_result; end if;

  select * into v_inv from public.som_inventory
   where user_id = v_uid and item_id = p_item_id for update;
  if not found then
    raise exception 'item not in server inventory';
  end if;
  select rarity into v_rarity from public.som_item_catalog
   where item_id = p_item_id;
  v_shards := (case v_rarity
                 when 'common' then 1 when 'rare' then 3
                 when 'epic' then 8 else 25 end) + v_inv.enh_lv;

  delete from public.som_inventory
   where user_id = v_uid and item_id = p_item_id;

  v_result := jsonb_build_object(
    'item_id', p_item_id, 'shards', v_shards,
    'balance_after', v_balance);
  perform public.som_econ_receipt_put(
    v_uid, 'dismantle_item', p_idempotency_key, v_request, v_result);
  return v_result;
end; $$;
revoke all on function public.dismantle_item(text, text) from public, anon;
grant execute on function public.dismantle_item(text, text) to authenticated;

-- ------------------------------------------------------------
-- 11. S6: realty RPCs (flag OFF by default). Minimal model:
--     prepaid lease (deposit + rent x weeks, 1..4 weeks),
--     outright purchase of a listed property, sellback to the
--     treasury at realty_sellback_bps of base_price. Deposit
--     refund on lease end is operator-run in this version
--     (no cron); rent_property first expires stale leases of
--     that property so a finished lease never blocks re-rent.
-- ------------------------------------------------------------
create or replace function public.som_realty_require_enabled()
returns void language plpgsql security definer set search_path = public
as $$
begin
  if not public.som_econ_cfg_bool('realty_enabled', false) then
    raise exception 'not allowed: realty is not open yet';
  end if;
end; $$;
revoke all on function public.som_realty_require_enabled()
  from public, anon, authenticated;

create or replace function public.rent_property(
  p_property_id text, p_weeks int, p_idempotency_key text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_uid uuid := public.som_econ_begin();
  v_request jsonb := jsonb_build_object(
    'property_id', p_property_id, 'weeks', p_weeks);
  v_result jsonb;
  v_balance bigint;
  v_prop public.som_realty_properties%rowtype;
  v_rent_total bigint; v_lease_id uuid; v_ends timestamptz;
begin
  perform public.som_econ_check_key(p_idempotency_key);
  perform public.som_realty_require_enabled();
  if p_weeks is null or p_weeks < 1 or p_weeks > 4 then
    raise exception 'not allowed: lease weeks must be 1..4';
  end if;

  select w.balance into v_balance from public.wallets w
   where w.user_id = v_uid for update;
  if not found then raise exception 'wallet not found'; end if;
  v_result := public.som_econ_receipt_get(
    v_uid, 'rent_property', p_idempotency_key, v_request);
  if v_result is not null then return v_result; end if;
  perform public.som_econ_rate_check(v_uid);

  select * into v_prop from public.som_realty_properties
   where property_id = p_property_id for update;
  if not found or v_prop.status = 'disabled' then
    raise exception 'not allowed: property not available';
  end if;
  -- expire a finished lease inline (no cron in this version)
  update public.som_realty_leases set status = 'expired'
   where property_id = p_property_id and status = 'active'
     and ends_at <= now();
  if exists (select 1 from public.som_realty_leases
              where property_id = p_property_id and status = 'active') then
    raise exception 'not allowed: property already leased';
  end if;
  if v_prop.owner_id is not null and v_prop.owner_id <> v_uid then
    raise exception 'not allowed: property is owned by another player';
  end if;

  v_rent_total := v_prop.rent_per_week * p_weeks;
  if v_balance < v_rent_total + v_prop.deposit then
    raise exception 'insufficient SOM balance';
  end if;

  select e.balance_after into v_balance
    from public.som_apply_internal_ex(v_uid, 'realty_rent', -v_rent_total,
      p_idempotency_key || ':rent', 'property', p_property_id,
      jsonb_build_object('via', 'rent_property', 'weeks', p_weeks)) e;
  perform public.som_treasury_record('realty_rent', v_uid, v_rent_total,
    'property', p_property_id, p_idempotency_key || ':treasury:rent');
  if v_prop.deposit > 0 then
    select e.balance_after into v_balance
      from public.som_apply_internal_ex(v_uid, 'realty_deposit',
        -v_prop.deposit, p_idempotency_key || ':deposit',
        'property', p_property_id,
        jsonb_build_object('via', 'rent_property')) e;
    perform public.som_treasury_record('realty_deposit', v_uid,
      v_prop.deposit, 'property', p_property_id,
      p_idempotency_key || ':treasury:deposit');
  end if;

  v_ends := now() + make_interval(weeks => p_weeks);
  insert into public.som_realty_leases
    (property_id, tenant_id, rent_per_week, deposit_paid, weeks, ends_at)
  values (p_property_id, v_uid, v_prop.rent_per_week, v_prop.deposit,
          p_weeks, v_ends)
  returning lease_id into v_lease_id;
  update public.som_realty_properties
     set status = 'leased', updated_at = now()
   where property_id = p_property_id;

  v_result := jsonb_build_object(
    'property_id', p_property_id, 'lease_id', v_lease_id,
    'weeks', p_weeks, 'rent_total', v_rent_total,
    'deposit', v_prop.deposit, 'ends_at', v_ends,
    'balance_after', v_balance);
  perform public.som_econ_receipt_put(
    v_uid, 'rent_property', p_idempotency_key, v_request, v_result);
  return v_result;
end; $$;
revoke all on function public.rent_property(text, int, text) from public, anon;
grant execute on function public.rent_property(text, int, text) to authenticated;

create or replace function public.buy_property(
  p_property_id text, p_idempotency_key text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_uid uuid := public.som_econ_begin();
  v_request jsonb := jsonb_build_object('property_id', p_property_id);
  v_result jsonb;
  v_balance bigint;
  v_prop public.som_realty_properties%rowtype;
begin
  perform public.som_econ_check_key(p_idempotency_key);
  perform public.som_realty_require_enabled();

  select w.balance into v_balance from public.wallets w
   where w.user_id = v_uid for update;
  if not found then raise exception 'wallet not found'; end if;
  v_result := public.som_econ_receipt_get(
    v_uid, 'buy_property', p_idempotency_key, v_request);
  if v_result is not null then return v_result; end if;
  perform public.som_econ_rate_check(v_uid);

  select * into v_prop from public.som_realty_properties
   where property_id = p_property_id for update;
  if not found or v_prop.status <> 'listed' or v_prop.owner_id is not null then
    raise exception 'not allowed: property not for sale';
  end if;
  if v_balance < v_prop.base_price then
    raise exception 'insufficient SOM balance';
  end if;

  select e.balance_after into v_balance
    from public.som_apply_internal_ex(v_uid, 'realty_buy',
      -v_prop.base_price, p_idempotency_key || ':buy',
      'property', p_property_id,
      jsonb_build_object('via', 'buy_property')) e;
  perform public.som_treasury_record('realty_buy', v_uid,
    v_prop.base_price, 'property', p_property_id,
    p_idempotency_key || ':treasury:buy');

  update public.som_realty_properties
     set owner_id = v_uid, status = 'owned', updated_at = now()
   where property_id = p_property_id;

  v_result := jsonb_build_object(
    'property_id', p_property_id, 'price', v_prop.base_price,
    'balance_after', v_balance);
  perform public.som_econ_receipt_put(
    v_uid, 'buy_property', p_idempotency_key, v_request, v_result);
  return v_result;
end; $$;
revoke all on function public.buy_property(text, text) from public, anon;
grant execute on function public.buy_property(text, text) to authenticated;

create or replace function public.sell_property(
  p_property_id text, p_idempotency_key text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_uid uuid := public.som_econ_begin();
  v_request jsonb := jsonb_build_object('property_id', p_property_id);
  v_result jsonb;
  v_balance bigint;
  v_prop public.som_realty_properties%rowtype;
  v_payout bigint;
begin
  perform public.som_econ_check_key(p_idempotency_key);
  perform public.som_realty_require_enabled();

  select w.balance into v_balance from public.wallets w
   where w.user_id = v_uid for update;
  if not found then raise exception 'wallet not found'; end if;
  v_result := public.som_econ_receipt_get(
    v_uid, 'sell_property', p_idempotency_key, v_request);
  if v_result is not null then return v_result; end if;
  perform public.som_econ_rate_check(v_uid);

  select * into v_prop from public.som_realty_properties
   where property_id = p_property_id for update;
  if not found or v_prop.owner_id is distinct from v_uid then
    raise exception 'not allowed: property not owned by caller';
  end if;
  update public.som_realty_leases set status = 'expired'
   where property_id = p_property_id and status = 'active'
     and ends_at <= now();
  if exists (select 1 from public.som_realty_leases
              where property_id = p_property_id and status = 'active') then
    raise exception 'not allowed: property has an active lease';
  end if;

  v_payout := floor(v_prop.base_price
    * public.som_econ_cfg_int('realty_sellback_bps', 9000) / 10000.0)::bigint;
  select e.balance_after into v_balance
    from public.som_apply_internal_ex(v_uid, 'realty_sell', v_payout,
      p_idempotency_key || ':sell', 'property', p_property_id,
      jsonb_build_object('via', 'sell_property',
                         'base_price', v_prop.base_price)) e;
  perform public.som_treasury_record('realty_sell', v_uid, -v_payout,
    'property', p_property_id, p_idempotency_key || ':treasury:sell');

  update public.som_realty_properties
     set owner_id = null, status = 'listed', updated_at = now()
   where property_id = p_property_id;

  v_result := jsonb_build_object(
    'property_id', p_property_id, 'payout', v_payout,
    'balance_after', v_balance);
  perform public.som_econ_receipt_put(
    v_uid, 'sell_property', p_idempotency_key, v_request, v_result);
  return v_result;
end; $$;
revoke all on function public.sell_property(text, text) from public, anon;
grant execute on function public.sell_property(text, text) to authenticated;

-- Operator listing management (S6 stays dark until Jun flips
-- realty_enabled and seeds properties through this).
create or replace function public.realty_upsert_property(
  p_property_id text, p_name text, p_prop_kind text,
  p_base_price bigint, p_rent_per_week bigint, p_deposit bigint)
returns jsonb language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is null or not public.is_operator() then
    raise exception 'operator only';
  end if;
  insert into public.som_realty_properties
    (property_id, name, prop_kind, base_price, rent_per_week, deposit)
  values (p_property_id, p_name, p_prop_kind,
          p_base_price, p_rent_per_week, p_deposit)
  on conflict (property_id) do update
    set name = excluded.name, prop_kind = excluded.prop_kind,
        base_price = excluded.base_price,
        rent_per_week = excluded.rent_per_week,
        deposit = excluded.deposit, updated_at = now();
  return jsonb_build_object('property_id', p_property_id, 'ok', true);
end; $$;
revoke all on function public.realty_upsert_property(text, text, text, bigint, bigint, bigint)
  from public, anon;
grant execute on function public.realty_upsert_property(text, text, text, bigint, bigint, bigint)
  to authenticated;

-- ------------------------------------------------------------
-- 12. Client sync + operator tools.
-- ------------------------------------------------------------
create or replace function public.get_econ_state()
returns jsonb language plpgsql stable security definer set search_path = public
as $$
declare v_uid uuid := auth.uid(); v_balance bigint;
begin
  if v_uid is null then raise exception 'not authenticated'; end if;
  select balance into v_balance from public.wallets where user_id = v_uid;
  return jsonb_build_object(
    'balance', coalesce(v_balance, 0),
    'enforce_dedicated_rpc',
      public.som_econ_cfg_bool('enforce_dedicated_rpc', false),
    'realty_enabled', public.som_econ_cfg_bool('realty_enabled', false),
    'chest_price', public.som_econ_cfg_int('chest_price', 300),
    'chest', coalesce((
      select jsonb_build_object('pulls', pulls, 'streak', streak,
                                'free_credits', free_credits)
        from public.som_chest_state where user_id = v_uid),
      jsonb_build_object('pulls', 0, 'streak', 0, 'free_credits', 0)),
    'inventory', coalesce((
      select jsonb_agg(jsonb_build_object(
               'item_id', item_id, 'source', source,
               'acq_price', acq_price, 'enh_lv', enh_lv)
             order by item_id)
        from public.som_inventory where user_id = v_uid), '[]'::jsonb),
    'kingdom', coalesce((
      select jsonb_object_agg(building_id,
               jsonb_build_object('lv', lv, 'paid', paid))
        from public.som_kingdom_state where user_id = v_uid), '{}'::jsonb),
    'shares', coalesce((
      select jsonb_build_object(
               'btc', shares_btc, 'gold', shares_gold,
               'last_trade_at_btc', last_trade_at_btc,
               'last_trade_at_gold', last_trade_at_gold,
               'last_buy_at_btc', last_buy_at_btc,
               'last_buy_at_gold', last_buy_at_gold)
        from public.som_finance_state where user_id = v_uid),
      jsonb_build_object('btc', 0, 'gold', 0)));
end; $$;
revoke all on function public.get_econ_state() from public, anon;
grant execute on function public.get_econ_state() to authenticated;

-- S5 operator report: treasury memo balance, dedicated-RPC
-- flows by kind, and the full classification view over
-- som_ledger (legacy + dedicated) so issuance vs sink vs
-- treasury movement is visible in one place.
create or replace function public.som_treasury_report()
returns jsonb language plpgsql stable security definer set search_path = public
as $$
declare v_balance bigint;
begin
  if auth.uid() is null or not public.is_operator() then
    raise exception 'operator only';
  end if;
  select balance into v_balance from public.som_treasury where id = 1;
  return jsonb_build_object(
    'treasury_balance', coalesce(v_balance, 0),
    'treasury_flows_by_kind', coalesce((
      select jsonb_agg(jsonb_build_object(
               'kind', kind, 'rows', rows, 'net_delta', net_delta)
             order by kind)
        from (select kind, count(*) as rows, sum(delta) as net_delta
                from public.som_treasury_ledger group by kind) t),
      '[]'::jsonb),
    'ledger_flows_by_class', coalesce((
      select jsonb_agg(jsonb_build_object(
               'flow', flow, 'supply_class', supply_class,
               'rows', rows, 'net_delta', net_delta)
             order by flow, supply_class)
        from (select c.flow, c.supply_class, count(*) as rows,
                     sum(l.delta) as net_delta
                from public.som_ledger l
                join public.som_kind_classification c on c.kind = l.kind
               group by c.flow, c.supply_class) t),
      '[]'::jsonb),
    'config', coalesce((
      select jsonb_object_agg(key, value) from public.som_econ_config),
      '{}'::jsonb));
end; $$;
revoke all on function public.som_treasury_report() from public, anon;
grant execute on function public.som_treasury_report() to authenticated;

-- Operator flag flip (enforcement / realty / fee tuning)
-- without opening the SQL editor. Whitelisted keys only.
create or replace function public.som_econ_set_config(
  p_key text, p_value jsonb)
returns jsonb language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is null or not public.is_operator() then
    raise exception 'operator only';
  end if;
  if p_key not in ('enforce_dedicated_rpc', 'realty_enabled',
                   'chest_price', 'share_buy_fee_bps',
                   'share_sell_fee_bps', 'share_cooldown_minutes',
                   'share_min_hold_minutes',
                   'share_price_max_age_minutes',
                   'share_allow_base_fallback', 'realty_sellback_bps') then
    raise exception 'not allowed: unknown config key %', p_key;
  end if;
  insert into public.som_econ_config (key, value)
  values (p_key, p_value)
  on conflict (key) do update
    set value = excluded.value, updated_at = now();
  return jsonb_build_object('key', p_key, 'value', p_value);
end; $$;
revoke all on function public.som_econ_set_config(text, jsonb) from public, anon;
grant execute on function public.som_econ_set_config(text, jsonb) to authenticated;

-- ------------------------------------------------------------
-- 13. Legacy-path guard. While enforce_dedicated_rpc=false
--     (default at apply) this trigger is inert and the current
--     client keeps working. Once the operator flips it after
--     the new client is live, ledger entries for the migrated
--     kinds are accepted only from inside the dedicated RPCs
--     (transaction-local GUC set by som_econ_begin). This is
--     what actually closes: client-RNG gacha, 50-cap kingdom
--     free level-ups, client-priced share trades, and
--     save-forged item sales - without replacing som_transact.
--     Deliberately NOT blocked (no dedicated RPC yet, still
--     capped inside som_transact): shop_buy ref skill/enhance/
--     news and merchant potion/shards, shop_sell potion,
--     bank_*, game_earn, potion/reroll/levelup, poker, death.
--     Operator account is exempt (Jun ops/testing), matching
--     the PATCH-171 operator rule.
--     Error text starts with 'not allowed' so the client tx
--     queue dead-letters instead of jamming (PATCH-193 rule).
-- ------------------------------------------------------------
create or replace function public.som_ledger_guard_econ()
returns trigger language plpgsql security definer set search_path = public
as $$
declare v_rpc text;
begin
  if coalesce(current_setting('som.econ_rpc', true), '') = '1' then
    return new;
  end if;
  if not public.som_econ_cfg_bool('enforce_dedicated_rpc', false) then
    return new;
  end if;
  if public.is_operator() then
    return new;
  end if;
  v_rpc := case
    when new.kind in ('gacha', 'gacha_refund') then 'open_chest'
    when new.kind = 'kingdom_invest' then 'invest_kingdom'
    when new.kind in ('share_buy', 'share_sell') then 'trade_share'
    when new.kind = 'shop_buy' and new.ref_type = 'item' then 'buy_item'
    when new.kind = 'shop_buy' and new.ref_type = 'merchant'
         and exists (select 1 from public.som_item_catalog c
                      where c.item_id = new.ref_id and not c.starter)
      then 'buy_item'
    when new.kind = 'shop_sell'
         and coalesce(new.ref_id, '') <> 'potion' then 'sell_item'
    else null end;
  if v_rpc is not null then
    raise exception 'not allowed: % must use the % RPC', new.kind, v_rpc;
  end if;
  return new;
end; $$;
revoke all on function public.som_ledger_guard_econ()
  from public, anon, authenticated;

drop trigger if exists som_ledger_guard_econ_trg on public.som_ledger;
create trigger som_ledger_guard_econ_trg
  before insert on public.som_ledger
  for each row execute function public.som_ledger_guard_econ();

-- ------------------------------------------------------------
-- 14. One-time legacy seed (marker-guarded; re-runs and later
--     applies never resurrect sold items or reset progress).
--     Policy (see REPORT): grandfather what players visibly
--     have, but cap its cash-out value at what the ledger can
--     prove. Inventory from save bag+storage; acq_price from
--     the largest shop_buy ledger payment for that item, else
--     min(price, 300) so an unproven item sells for <= 100.
--     Kingdom lv/paid from save (buffs players already use;
--     total sink at stake <= 56,210/account, no free-chest
--     credits granted for seeded levels). Chest pulls from
--     the ledger count, allowing +1 for the unrecorded free
--     first pull. enh_lv seeds at 0 (save enhance is forgeable;
--     sell value therefore excludes legacy enhance spend).
-- ------------------------------------------------------------
do $$
begin
  if exists (select 1 from public.som_econ_config
              where key = 'legacy_seed_done') then
    raise notice 'ECON S1-S6 legacy seed already done, skipping';
    return;
  end if;

  insert into public.som_inventory (user_id, item_id, source, acq_price)
  select b.user_id, b.item_id,
         case when paid.amount is not null
              then 'legacy_ledger' else 'legacy_save' end,
         least(c.price, coalesce(paid.amount, 300))
    from (
      select distinct g.user_id, x.item_id
        from public.game_saves g,
             lateral (
               select jsonb_array_elements_text(
                 case when jsonb_typeof(g.save_data->'bag') = 'array'
                      then g.save_data->'bag' else '[]'::jsonb end) as item_id
               union
               select jsonb_array_elements_text(
                 case when jsonb_typeof(g.save_data->'storage') = 'array'
                      then g.save_data->'storage' else '[]'::jsonb end)
             ) x
    ) b
    join public.som_item_catalog c
      on c.item_id = b.item_id and not c.starter
    left join lateral (
      select max(abs(l.delta)) as amount
        from public.som_ledger l
       where l.user_id = b.user_id and l.kind = 'shop_buy'
         and l.ref_id = b.item_id
         and coalesce(l.ref_type, 'item') in ('item', 'merchant')
    ) paid on true
  on conflict (user_id, item_id) do nothing;

  insert into public.som_kingdom_state (user_id, building_id, lv, paid)
  select g.user_id, kb.building_id,
         least(3, greatest(0,
           case when coalesce(g.save_data->'kingdom'->'lv'->>kb.building_id, '')
                     ~ '^[0-9]+$'
                then (g.save_data->'kingdom'->'lv'->>kb.building_id)::int
                else 0 end)),
         case
           when least(3, greatest(0,
                  case when coalesce(g.save_data->'kingdom'->'lv'->>kb.building_id, '')
                            ~ '^[0-9]+$'
                       then (g.save_data->'kingdom'->'lv'->>kb.building_id)::int
                       else 0 end)) >= 3 then 0
           else least(
                  kb.costs[least(3, greatest(0,
                    case when coalesce(g.save_data->'kingdom'->'lv'->>kb.building_id, '')
                              ~ '^[0-9]+$'
                         then (g.save_data->'kingdom'->'lv'->>kb.building_id)::int
                         else 0 end)) + 1] - 1,
                  greatest(0,
                    case when coalesce(g.save_data->'kingdom'->'paid'->>kb.building_id, '')
                              ~ '^[0-9]+$'
                         then (g.save_data->'kingdom'->'paid'->>kb.building_id)::bigint
                         else 0 end))
         end
    from public.game_saves g
    cross join public.som_kingdom_buildings kb
  on conflict (user_id, building_id) do nothing;

  insert into public.som_chest_state (user_id, pulls)
  select p.id,
         greatest(coalesce(lc.n, 0),
                  least(case when coalesce(g.save_data->'gacha'->>'pulls', '')
                                  ~ '^[0-9]+$'
                             then (g.save_data->'gacha'->>'pulls')::bigint
                             else 0 end,
                        coalesce(lc.n, 0) + 1))
    from public.profiles p
    left join public.game_saves g on g.user_id = p.id
    left join lateral (
      select count(*) as n from public.som_ledger l
       where l.user_id = p.id and l.kind = 'gacha'
    ) lc on true
  on conflict (user_id) do nothing;

  insert into public.som_econ_config (key, value)
  values ('legacy_seed_done', 'true'::jsonb)
  on conflict (key) do nothing;
end $$;

commit;

-- After apply: run 03-VERIFY.sql. Do NOT flip
-- enforce_dedicated_rpc until the client build calling
-- open_chest/invest_kingdom/trade_share/buy_item/sell_item is
-- live for signed-in players (see REPORT rollout checklist).
