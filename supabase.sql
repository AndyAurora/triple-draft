-- ============================================================================
--  The Draft — multiplayer schema
--  Run this whole file once in the Supabase SQL Editor (Dashboard → SQL Editor
--  → New query → paste → Run). It is idempotent: safe to re-run.
--
--  Then copy your Project URL + anon/publishable key from
--  Settings → API into the CONFIG block at the top of index.html.
--
--  NEVER put the service_role key in index.html. It bypasses every rule below.
-- ============================================================================

-- ------------------------------------------------------------ migrations ----
-- An earlier version handed the open to a tapped-out player and made someone
-- tap "hand the open on" to move it along, recording that in a `passes` table.
-- The open now steps over them on its own, so both are gone. Dropping them
-- here is what keeps a re-run of this file convergent on an older database.

drop function if exists hand_open(uuid, text, uuid);
drop table if exists passes cascade;

-- `create table if not exists` will not alter a table that is already there, so
-- new columns have to be added by hand for an existing database to catch up.
alter table if exists games add column if not exists max_lots int not null default 0;

-- set_rules grew a fifth argument. A different argument list is a different
-- function to Postgres, so without this the old four-arg version would survive
-- alongside the new one and PostgREST could pick either.
drop function if exists set_rules(uuid, text, int, int);

-- ---------------------------------------------------------------- tables ----

create table if not exists games (
  id              uuid primary key default gen_random_uuid(),
  code            text not null unique,
  host_device     text not null,
  phase           text not null default 'lobby'
                    check (phase in ('lobby','draft','scoring','synergy','results')),
  starting_budget int  not null default 100 check (starting_budget > 0),
  min_bid         int  not null default 1   check (min_bid > 0),
  max_lots        int  not null default 0   check (max_lots >= 0),  -- 0 = no limit
  item_index      int  not null default 0,
  turn_index      int  not null default 0,
  high_bid_amount int,          -- null = current lot not yet opened
  high_bid_player uuid,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);

create table if not exists players (
  id        uuid primary key default gen_random_uuid(),
  game_id   uuid not null references games(id) on delete cascade,
  device_id text not null,
  name      text not null,
  budget    int  not null default 0,
  seat      int  not null,      -- join order, for display
  turn_pos  int,                -- shuffled turn order, null until the draft starts
  unique (game_id, device_id),  -- one seat per device: makes rejoin automatic
  unique (game_id, seat)
);

create table if not exists items (
  id         uuid primary key default gen_random_uuid(),
  game_id    uuid not null references games(id) on delete cascade,
  name       text not null,
  added_by   uuid references players(id) on delete set null,
  reveal_pos int,               -- shuffled lot order, null until the draft starts
  status     text not null default 'pool' check (status in ('pool','sold','unsold')),
  won_by     uuid references players(id) on delete set null,
  cost       int,
  points     numeric,           -- null renders as an empty field
  created_at timestamptz not null default now()
);

create table if not exists bids (
  id         bigserial primary key,
  game_id    uuid not null references games(id) on delete cascade,
  item_id    uuid not null references items(id) on delete cascade,
  player_id  uuid not null references players(id) on delete cascade,
  amount     int  not null,
  created_at timestamptz not null default now()
);

create table if not exists synergies (
  id        uuid primary key default gen_random_uuid(),
  game_id   uuid not null references games(id) on delete cascade,
  player_id uuid not null references players(id) on delete cascade,
  item_ids  uuid[] not null,
  bonus     numeric not null default 0,
  label     text default '',
  created_at timestamptz not null default now()
);

-- Building the pool is a direct insert under RLS rather than an RPC, so it would
-- otherwise leave games.updated_at untouched — and a group that spends an evening
-- assembling a pool and comes back to it tomorrow would find the sweep in
-- create_game had thrown their lobby away. Any touch of a lot counts as activity.
create or replace function touch_game() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update games set updated_at = now() where id = coalesce(new.game_id, old.game_id);
  return null;   -- after-trigger; the return value is discarded
end $$;

drop trigger if exists t_items_touch on items;
create trigger t_items_touch after insert or update or delete on items
for each row execute function touch_game();

create index if not exists items_game_idx     on items(game_id);
create index if not exists items_reveal_idx   on items(game_id, reveal_pos);
create index if not exists players_game_idx   on players(game_id);
create index if not exists bids_item_idx      on bids(item_id);
create index if not exists synergies_game_idx on synergies(game_id);

-- ------------------------------------------------------------- privileges ---
-- Supabase grants anon/authenticated broad access to new public tables by
-- default. Revoke that and grant back exactly what the client needs, so the
-- security-definer RPCs stay the only write path for money and bids.

revoke all on games, players, items, bids, synergies from anon, authenticated;

grant select on games, players, items, bids, synergies to anon, authenticated;

-- pool building happens in the lobby, straight from each player's phone
grant insert (game_id, name, added_by), delete on items to anon, authenticated;
-- appraisal: only the points column is client-writable
grant update (points) on items to anon, authenticated;
-- synergies are collaborative and fully editable during their phase
grant insert (game_id, player_id, item_ids, bonus, label),
      update (item_ids, bonus, label),
      delete on synergies to anon, authenticated;

-- -------------------------------------------------------------------- RLS ---

alter table games     enable row level security;
alter table players   enable row level security;
alter table items     enable row level security;
alter table bids      enable row level security;
alter table synergies enable row level security;

-- Everything about a game is public information by design (it is all read
-- aloud in the room anyway), so reads are open. Realtime also uses these
-- SELECT policies to decide what to broadcast.
drop policy if exists p_read on games;      create policy p_read on games      for select to anon, authenticated using (true);
drop policy if exists p_read on players;    create policy p_read on players    for select to anon, authenticated using (true);
drop policy if exists p_read on items;      create policy p_read on items      for select to anon, authenticated using (true);
drop policy if exists p_read on bids;       create policy p_read on bids       for select to anon, authenticated using (true);
drop policy if exists p_read on synergies;  create policy p_read on synergies  for select to anon, authenticated using (true);

-- games / players / bids: no client write policies at all.
-- The security-definer RPCs below bypass RLS and are the only way in.

drop policy if exists p_items_add on items;
create policy p_items_add on items for insert to anon, authenticated
  with check (exists (select 1 from games g where g.id = items.game_id and g.phase = 'lobby'));

drop policy if exists p_items_drop on items;
create policy p_items_drop on items for delete to anon, authenticated
  using (exists (select 1 from games g where g.id = items.game_id and g.phase = 'lobby'));

-- column privileges already restrict this to points; the policy restricts when
drop policy if exists p_items_score on items;
create policy p_items_score on items for update to anon, authenticated
  using (exists (select 1 from games g where g.id = items.game_id and g.phase in ('scoring','synergy')))
  with check (exists (select 1 from games g where g.id = items.game_id and g.phase in ('scoring','synergy')));

drop policy if exists p_syn_write on synergies;
create policy p_syn_write on synergies for insert to anon, authenticated
  with check (exists (select 1 from games g where g.id = synergies.game_id and g.phase = 'synergy'));

drop policy if exists p_syn_edit on synergies;
create policy p_syn_edit on synergies for update to anon, authenticated
  using (exists (select 1 from games g where g.id = synergies.game_id and g.phase = 'synergy'))
  with check (exists (select 1 from games g where g.id = synergies.game_id and g.phase = 'synergy'));

drop policy if exists p_syn_drop on synergies;
create policy p_syn_drop on synergies for delete to anon, authenticated
  using (exists (select 1 from games g where g.id = synergies.game_id and g.phase = 'synergy'));

-- --------------------------------------------------------------- realtime ---

do $$
declare t text;
begin
  foreach t in array array['games','players','items','bids','synergies'] loop
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t
    ) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- ============================================================================
--  RPCs. Every one of these is `security definer` so it runs with the table
--  owner's rights, bypassing RLS — which is exactly why the host checks and
--  the row lock inside them are real enforcement and not UI decoration.
-- ============================================================================

create or replace function gen_room_code() returns text
language sql volatile as $$
  select string_agg(
    substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', floor(random()*31)::int + 1, 1), ''
  ) from generate_series(1, 6);
$$;

-- ---------------------------------------------------------- create / join ---

create or replace function create_game(p_device text, p_name text)
returns json language plpgsql security definer set search_path = public as $$
declare v_code text; v_game uuid; v_player uuid; v_name text;
begin
  v_name := nullif(btrim(p_name), '');
  if p_device is null or btrim(p_device) = '' or v_name is null then
    return json_build_object('ok', false, 'reason', 'bad_input');
  end if;

  -- Once a game is over it is just a pile of people's names sitting in a table,
  -- so opening a new room is the moment to take out the bin. Everything hangs
  -- off games with `on delete cascade`, so this one line clears the players,
  -- items, bids and synergies too, and frees the room code for reuse.
  --
  -- `updated_at` tracks last activity. It sits at creation time until the draft
  -- starts, so a lobby someone opened and wandered away from ages out as well.
  -- Twelve hours is well clear of any real session, including one that runs long
  -- or picks up the next morning.
  delete from games where updated_at < now() - interval '12 hours';

  loop
    v_code := gen_room_code();
    exit when not exists (select 1 from games where code = v_code);
  end loop;

  insert into games (code, host_device) values (v_code, p_device) returning id into v_game;
  insert into players (game_id, device_id, name, seat)
  values (v_game, p_device, left(v_name, 24), 1) returning id into v_player;

  return json_build_object('ok', true, 'game_id', v_game, 'code', v_code, 'player_id', v_player);
end $$;

create or replace function join_game(p_code text, p_device text, p_name text)
returns json language plpgsql security definer set search_path = public as $$
declare g games; v_player uuid; v_seat int; v_name text;
begin
  v_name := nullif(btrim(p_name), '');
  if p_device is null or btrim(p_device) = '' or v_name is null then
    return json_build_object('ok', false, 'reason', 'bad_input');
  end if;

  -- lock the game row so two simultaneous joins can't claim the same seat
  select * into g from games where code = upper(btrim(p_code)) for update;
  if g.id is null then
    return json_build_object('ok', false, 'reason', 'no_game');
  end if;

  select id into v_player from players where game_id = g.id and device_id = p_device;

  if v_player is not null then                      -- rejoin: reclaim the seat
    update players set name = left(v_name, 24) where id = v_player;
  else
    if g.phase <> 'lobby' then
      return json_build_object('ok', false, 'reason', 'in_progress');
    end if;
    select coalesce(max(seat), 0) + 1 into v_seat from players where game_id = g.id;
    insert into players (game_id, device_id, name, seat)
    values (g.id, p_device, left(v_name, 24), v_seat) returning id into v_player;
  end if;

  return json_build_object('ok', true, 'game_id', g.id, 'code', g.code, 'player_id', v_player);
end $$;

create or replace function remove_player(p_game uuid, p_device text, p_target uuid)
returns json language plpgsql security definer set search_path = public as $$
declare g games; me players;
begin
  select * into g from games where id = p_game for update;
  if g.id is null or g.phase <> 'lobby' then
    return json_build_object('ok', false, 'reason', 'wrong_phase');
  end if;
  select * into me from players where game_id = p_game and device_id = p_device;
  if me.id is null then
    return json_build_object('ok', false, 'reason', 'no_seat');
  end if;
  -- you may unseat yourself; the host may unseat anyone
  if me.id <> p_target and g.host_device <> p_device then
    return json_build_object('ok', false, 'reason', 'not_host');
  end if;
  delete from players where id = p_target and game_id = p_game;
  return json_build_object('ok', true);
end $$;

-- --------------------------------------------------------------- the lobby ---

create or replace function set_rules(p_game uuid, p_device text, p_budget int, p_min_bid int,
                                     p_max_lots int default null)
returns json language plpgsql security definer set search_path = public as $$
declare g games;
begin
  select * into g from games where id = p_game for update;
  if g.id is null then return json_build_object('ok', false, 'reason', 'no_game'); end if;
  if g.host_device <> p_device then return json_build_object('ok', false, 'reason', 'not_host'); end if;
  if g.phase <> 'lobby' then return json_build_object('ok', false, 'reason', 'wrong_phase'); end if;

  update games set
    starting_budget = greatest(1, coalesce(p_budget, g.starting_budget)),
    min_bid         = greatest(1, coalesce(p_min_bid, g.min_bid)),
    max_lots        = greatest(0, coalesce(p_max_lots, g.max_lots)),   -- 0 = no limit
    updated_at      = now()
  where id = p_game;
  return json_build_object('ok', true);
end $$;

create or replace function start_draft(p_game uuid, p_device text)
returns json language plpgsql security definer set search_path = public as $$
declare g games; n_players int; n_items int;
begin
  select * into g from games where id = p_game for update;
  if g.id is null then return json_build_object('ok', false, 'reason', 'no_game'); end if;
  if g.host_device <> p_device then return json_build_object('ok', false, 'reason', 'not_host'); end if;
  if g.phase <> 'lobby' then return json_build_object('ok', false, 'reason', 'wrong_phase'); end if;

  select count(*) into n_players from players where game_id = p_game;
  select count(*) into n_items   from items   where game_id = p_game;
  if n_players < 2 then return json_build_object('ok', false, 'reason', 'need_players'); end if;
  if n_items   < 1 then return json_build_object('ok', false, 'reason', 'need_items');   end if;
  if g.starting_budget < g.min_bid then
    return json_build_object('ok', false, 'reason', 'budget_below_min');
  end if;

  delete from bids      where game_id = p_game;
  delete from synergies where game_id = p_game;

  -- two independent shuffles, server-side, so every device agrees
  update items i set reveal_pos = t.rn, status = 'pool', won_by = null, cost = null, points = null
    from (select id, row_number() over (order by random()) - 1 as rn
          from items where game_id = p_game) t
   where i.id = t.id;

  update players p set turn_pos = t.rn, budget = g.starting_budget
    from (select id, row_number() over (order by random()) - 1 as rn
          from players where game_id = p_game) t
   where p.id = t.id;

  update games set phase = 'draft', item_index = 0, turn_index = 0,
                   high_bid_amount = null, high_bid_player = null, updated_at = now()
   where id = p_game;

  return json_build_object('ok', true);
end $$;

-- ------------------------------------------------------------- the auction ---

-- A player is full once they hold their allowance of lots, after which they can
-- neither bid nor be given anything. max_lots = 0 means no allowance was set, so
-- nobody is ever full and the game behaves exactly as it did before the setting
-- existed — which is what every room gets by default.
create or replace function roster_full(p_game uuid, p_player uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select case when g.max_lots = 0 then false else
    (select count(*) from items where game_id = p_game and won_by = p_player) >= g.max_lots
  end from games g where g.id = p_game;
$$;

-- This is the whole ballgame. Two phones both see "high bid $11" and both
-- submit $12; `for update` on the games row serializes them, so the second
-- one re-reads $12 and is correctly rejected as outbid.

create or replace function place_bid(p_game uuid, p_device text, p_amount int)
returns json language plpgsql security definer set search_path = public as $$
declare g games; me players; lot items; floor_amt int; amt int;
begin
  select * into g from games where id = p_game for update;   -- serialization point
  if g.id is null or g.phase <> 'draft' then
    return json_build_object('ok', false, 'reason', 'wrong_phase');
  end if;

  select * into me  from players where game_id = p_game and device_id = p_device;
  select * into lot from items
   where game_id = p_game and reveal_pos = g.item_index and status = 'pool';
  if me.id is null or lot.id is null then
    return json_build_object('ok', false, 'reason', 'no_seat_or_lot');
  end if;
  if roster_full(p_game, me.id) then
    return json_build_object('ok', false, 'reason', 'roster_full');
  end if;

  amt       := p_amount;
  floor_amt := coalesce(g.high_bid_amount + 1, g.min_bid);

  if g.high_bid_amount is null and me.turn_pos <> g.turn_index then
    return json_build_object('ok', false, 'reason', 'not_your_open');
  end if;
  if amt < floor_amt then
    return json_build_object('ok', false, 'reason', 'outbid',
                             'high', g.high_bid_amount, 'floor', floor_amt);
  end if;
  if amt > me.budget then
    return json_build_object('ok', false, 'reason', 'insufficient', 'budget', me.budget);
  end if;

  insert into bids (game_id, item_id, player_id, amount)
  values (p_game, lot.id, me.id, amt);

  update games set high_bid_amount = amt, high_bid_player = me.id, updated_at = now()
   where id = p_game;

  return json_build_object('ok', true, 'amount', amt);
end $$;

-- Budgets only ever go down and rosters only ever fill up, so once a player is
-- under the minimum or holding their allowance they are done bidding for the
-- rest of the game. Rather than handing them an open they can't legally answer,
-- the open steps over them.
--
-- When nobody at all can open, the lot is not necessarily dead: the host can
-- still hand it to someone for free. So this only settles the remaining lots
-- when nobody can bid AND nobody has room to be given anything, which is the
-- one case where no lot could ever be resolved by any route.
--
-- Callers already hold the `for update` lock on the games row.
create or replace function advance_open(p_game uuid)
returns void language plpgsql security definer set search_path = public as $$
declare g games; n_players int; n_open int; n_room int; hops int := 0; t int;
begin
  select * into g from games where id = p_game;
  if g.id is null or g.phase <> 'draft' then return; end if;

  select count(*) into n_players from players where game_id = p_game;
  if n_players = 0 then return; end if;

  select count(*) into n_open from players
   where game_id = p_game and budget >= g.min_bid and not roster_full(p_game, id);
  select count(*) into n_room from players
   where game_id = p_game and not roster_full(p_game, id);

  if n_open = 0 then
    if n_room = 0 then
      update items set status = 'unsold' where game_id = p_game and status = 'pool';
      update games set phase = 'scoring', high_bid_amount = null, high_bid_player = null,
                       updated_at = now()
       where id = p_game;
    end if;
    -- otherwise stay in the draft with no opener: the lot is the host's to give
    -- away or discard, and the board says so rather than pretending it's a turn.
    return;
  end if;

  -- someone can open, so this lands inside a single lap. The hop counter is
  -- belt-and-braces: it also unsticks a turn_index left pointing at a seat that
  -- no longer exists.
  t := g.turn_index;
  while hops < n_players loop
    exit when exists (select 1 from players
                       where game_id = p_game and turn_pos = t and budget >= g.min_bid
                         and not roster_full(p_game, id));
    t    := (t + 1) % n_players;
    hops := hops + 1;
  end loop;

  if t <> g.turn_index then
    update games set turn_index = t, updated_at = now() where id = p_game;
  end if;
end $$;

create or replace function sell_lot(p_game uuid, p_device text, p_expected_item uuid)
returns json language plpgsql security definer set search_path = public as $$
declare g games; lot items; n_players int; n_items int; next_i int;
begin
  select * into g from games where id = p_game for update;
  if g.id is null or g.phase <> 'draft' then
    return json_build_object('ok', false, 'reason', 'wrong_phase');
  end if;
  if g.host_device <> p_device then return json_build_object('ok', false, 'reason', 'not_host'); end if;

  select * into lot from items
   where game_id = p_game and reveal_pos = g.item_index and status = 'pool';
  if lot.id is null then return json_build_object('ok', false, 'reason', 'no_lot'); end if;

  -- double-tap guard: a stale SOLD refers to a lot that has already moved on
  if p_expected_item is not null and p_expected_item <> lot.id then
    return json_build_object('ok', false, 'reason', 'stale');
  end if;
  if g.high_bid_amount is null then
    return json_build_object('ok', false, 'reason', 'no_bid');
  end if;

  update players set budget = budget - g.high_bid_amount where id = g.high_bid_player;
  update items set status = 'sold', won_by = g.high_bid_player, cost = g.high_bid_amount
   where id = lot.id;

  select count(*) into n_players from players where game_id = p_game;
  select count(*) into n_items   from items   where game_id = p_game;
  next_i := g.item_index + 1;

  update games set
    item_index      = next_i,
    turn_index      = case when n_players > 0 then (g.turn_index + 1) % n_players else 0 end,
    high_bid_amount = null,
    high_bid_player = null,
    phase           = case when next_i >= n_items then 'scoring' else 'draft' end,
    updated_at      = now()
  where id = p_game;

  -- the winner may have just spent themselves out of the game
  perform advance_open(p_game);

  return json_build_object('ok', true, 'sold_item', lot.id, 'amount', g.high_bid_amount);
end $$;

-- The host's override on the current lot: hand it to someone for nothing, or
-- bin it because the room doesn't want it (p_target null).
--
-- Free means free. No budget moves at all, including the standing high bidder's
-- — a bid never costs anything until the gavel, so a bid this overrides simply
-- evaporates rather than being charged. The roster cap still applies, because a
-- gift is the one way a full player could otherwise end up over their allowance.
create or replace function give_lot(p_game uuid, p_device text, p_expected_item uuid, p_target uuid)
returns json language plpgsql security definer set search_path = public as $$
declare g games; lot items; tgt players; n_players int; n_items int; next_i int;
begin
  select * into g from games where id = p_game for update;
  if g.id is null or g.phase <> 'draft' then
    return json_build_object('ok', false, 'reason', 'wrong_phase');
  end if;
  if g.host_device <> p_device then return json_build_object('ok', false, 'reason', 'not_host'); end if;

  select * into lot from items
   where game_id = p_game and reveal_pos = g.item_index and status = 'pool';
  if lot.id is null then return json_build_object('ok', false, 'reason', 'no_lot'); end if;

  -- same double-tap guard as sell_lot
  if p_expected_item is not null and p_expected_item <> lot.id then
    return json_build_object('ok', false, 'reason', 'stale');
  end if;

  if p_target is null then
    update items set status = 'unsold' where id = lot.id;
  else
    select * into tgt from players where id = p_target and game_id = p_game;
    if tgt.id is null then return json_build_object('ok', false, 'reason', 'no_target'); end if;
    if roster_full(p_game, tgt.id) then
      return json_build_object('ok', false, 'reason', 'roster_full');
    end if;
    update items set status = 'sold', won_by = tgt.id, cost = 0 where id = lot.id;
  end if;

  select count(*) into n_players from players where game_id = p_game;
  select count(*) into n_items   from items   where game_id = p_game;
  next_i := g.item_index + 1;

  update games set
    item_index      = next_i,
    turn_index      = case when n_players > 0 then (g.turn_index + 1) % n_players else 0 end,
    high_bid_amount = null,
    high_bid_player = null,
    phase           = case when next_i >= n_items then 'scoring' else 'draft' end,
    updated_at      = now()
  where id = p_game;

  -- the gift may have just filled that player's roster
  perform advance_open(p_game);

  return json_build_object('ok', true, 'given_item', lot.id, 'to', p_target);
end $$;

-- Calling the draft early. This used to happen by itself the moment nobody could
-- cover the minimum, but that now fights the whole point of give_lot — the room
-- being out of money is exactly when you want to hand the leftovers out. So the
-- ending is the host's call instead, and it is one tap rather than binning every
-- remaining lot one at a time.
create or replace function end_draft(p_game uuid, p_device text)
returns json language plpgsql security definer set search_path = public as $$
declare g games; n int;
begin
  select * into g from games where id = p_game for update;
  if g.id is null or g.phase <> 'draft' then
    return json_build_object('ok', false, 'reason', 'wrong_phase');
  end if;
  if g.host_device <> p_device then return json_build_object('ok', false, 'reason', 'not_host'); end if;

  update items set status = 'unsold' where game_id = p_game and status = 'pool';
  get diagnostics n = row_count;

  update games set phase = 'scoring', high_bid_amount = null, high_bid_player = null,
                   item_index = (select count(*) from items where game_id = p_game),
                   updated_at = now()
   where id = p_game;

  return json_build_object('ok', true, 'unsold', n);
end $$;

-- ----------------------------------------------------- phases / new games ---

create or replace function set_phase(p_game uuid, p_device text, p_phase text)
returns json language plpgsql security definer set search_path = public as $$
declare g games;
begin
  select * into g from games where id = p_game for update;
  if g.id is null then return json_build_object('ok', false, 'reason', 'no_game'); end if;
  if g.host_device <> p_device then return json_build_object('ok', false, 'reason', 'not_host'); end if;

  if not ((g.phase = 'scoring' and p_phase = 'synergy')
       or (g.phase = 'synergy' and p_phase = 'results')
       or (g.phase = 'synergy' and p_phase = 'scoring')) then
    return json_build_object('ok', false, 'reason', 'bad_transition');
  end if;

  update games set phase = p_phase, updated_at = now() where id = p_game;
  return json_build_object('ok', true);
end $$;

-- Mirrors the old NEW_GAME: keeps the players and the house rules, clears
-- everything else, back to the lobby.
create or replace function reset_game(p_game uuid, p_device text)
returns json language plpgsql security definer set search_path = public as $$
declare g games;
begin
  select * into g from games where id = p_game for update;
  if g.id is null then return json_build_object('ok', false, 'reason', 'no_game'); end if;
  if g.host_device <> p_device then return json_build_object('ok', false, 'reason', 'not_host'); end if;

  delete from synergies where game_id = p_game;
  delete from bids      where game_id = p_game;
  delete from items     where game_id = p_game;
  update players set budget = 0, turn_pos = null where game_id = p_game;
  update games set phase = 'lobby', item_index = 0, turn_index = 0,
                   high_bid_amount = null, high_bid_player = null, updated_at = now()
   where id = p_game;

  return json_build_object('ok', true);
end $$;

-- Deliberately unguarded: if the host's phone dies, the game must not be
-- permanently stuck. The client gates this behind a confirmation.
create or replace function claim_host(p_game uuid, p_device text)
returns json language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from players where game_id = p_game and device_id = p_device) then
    return json_build_object('ok', false, 'reason', 'no_seat');
  end if;
  update games set host_device = p_device, updated_at = now() where id = p_game;
  return json_build_object('ok', true);
end $$;

-- ------------------------------------------------------------ the snapshot ---
-- One round trip, one consistent view. Used for the initial load and for every
-- refetch triggered by realtime.

create or replace function get_game(p_game uuid)
returns json language sql stable security definer set search_path = public as $$
  select case when g.id is null then null else json_build_object(
    'game', json_build_object(
      'id', g.id, 'code', g.code, 'host_device', g.host_device, 'phase', g.phase,
      'starting_budget', g.starting_budget, 'min_bid', g.min_bid, 'max_lots', g.max_lots,
      'item_index', g.item_index, 'turn_index', g.turn_index,
      'high_bid_amount', g.high_bid_amount, 'high_bid_player', g.high_bid_player
    ),
    'players', coalesce((
      select json_agg(json_build_object(
               'id', p.id, 'device_id', p.device_id, 'name', p.name,
               'budget', p.budget, 'seat', p.seat, 'turn_pos', p.turn_pos)
             order by p.seat)
      from players p where p.game_id = g.id), '[]'::json),
    'items', coalesce((
      select json_agg(json_build_object(
               'id', i.id, 'name', i.name, 'added_by', i.added_by,
               'reveal_pos', i.reveal_pos, 'status', i.status,
               'won_by', i.won_by, 'cost', i.cost, 'points', i.points)
             order by i.reveal_pos nulls last, i.created_at)
      from items i where i.game_id = g.id), '[]'::json),
    'bids', coalesce((
      select json_agg(json_build_object(
               'player_id', b.player_id, 'amount', b.amount) order by b.id)
      from bids b
      join items i on i.id = b.item_id
      where b.game_id = g.id and i.reveal_pos = g.item_index), '[]'::json),
    'synergies', coalesce((
      select json_agg(json_build_object(
               'id', s.id, 'player_id', s.player_id, 'item_ids', s.item_ids,
               'bonus', s.bonus, 'label', s.label) order by s.created_at)
      from synergies s where s.game_id = g.id), '[]'::json)
  ) end
  from games g where g.id = p_game;
$$;

-- Resolve a room code without joining, so the client can rejoin by code alone.
create or replace function find_game(p_code text)
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('id', id, 'code', code, 'phase', phase)
  from games where code = upper(btrim(p_code));
$$;

-- ------------------------------------------------------- function grants ----

grant execute on function
  create_game(text, text),
  join_game(text, text, text),
  remove_player(uuid, text, uuid),
  set_rules(uuid, text, int, int, int),
  start_draft(uuid, text),
  place_bid(uuid, text, int),
  sell_lot(uuid, text, uuid),
  give_lot(uuid, text, uuid, uuid),
  end_draft(uuid, text),
  set_phase(uuid, text, text),
  reset_game(uuid, text),
  claim_host(uuid, text),
  get_game(uuid),
  find_game(text)
to anon, authenticated;

-- Postgres grants execute to PUBLIC by default, so revoking from anon alone
-- leaves the function callable. Revoke from public, then hand it back to the
-- owner only; the security-definer RPCs above call these internally regardless.
revoke execute on function gen_room_code()   from public, anon, authenticated;
revoke execute on function advance_open(uuid) from public, anon, authenticated;
revoke execute on function roster_full(uuid, uuid) from public, anon, authenticated;

-- done.
