-- ============================================================
-- UNWIN ADMIN — SCHEMA, ACCESS AND FUNCTIONS
--
-- Everything here is ua_ prefixed: this Supabase project also holds
-- pl-predictions (pl_) and Whist. Nothing here touches their objects.
--
-- The repo and the anon key are public and the data is family names
-- and what's in the house, so anon gets NO table access at all: RLS on,
-- no policies, grants revoked. Every read and write goes through a
-- security-definer function that checks the caller's four-digit code
-- first (ua_pin_ok). The GitHub Action uses the service key, which
-- bypasses RLS, to write ua_games.
--
-- Not real authentication: 10,000 codes and a public endpoint. ua_pin_ok
-- queues guesses per member and makes a miss cost a second, so trying
-- every code takes hours. Right-sized for a family app.
--
-- Safe to re-run.
-- ============================================================
begin;

-- ---------- Tables ----------
create table if not exists ua_members (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  pin        text not null,
  is_admin   boolean not null default false,
  created_at timestamptz not null default now()
);
create unique index if not exists ua_members_name on ua_members (lower(name));

create table if not exists ua_games (
  id             text primary key,
  source         text not null default 'ics' check (source in ('ics','manual')),
  kickoff        timestamptz not null,
  opponent       text not null,
  venue          char(1) not null check (venue in ('H','A')),
  venue_override char(1) check (venue_override in ('H','A')),
  competition    text,
  title          text,
  location       text,
  gone           boolean not null default false,
  seen_at        timestamptz,
  added_by       uuid references ua_members(id) on delete set null,
  created_at     timestamptz not null default now()
);
create index if not exists ua_games_kickoff on ua_games (kickoff);

create table if not exists ua_tickets (
  game_id    text not null references ua_games(id) on delete cascade,
  seat       text not null,
  status     text not null check (status in ('free','assigned','void')),
  holder     text,
  updated_by uuid references ua_members(id) on delete set null,
  updated_at timestamptz not null default now(),
  primary key (game_id, seat),
  check (status <> 'assigned' or holder is not null)
);

create table if not exists ua_stock (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  category   text not null,
  status     text not null default 'have' check (status in ('have','low','out')),
  retired    boolean not null default false,
  updated_by uuid references ua_members(id) on delete set null,
  updated_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create unique index if not exists ua_stock_name on ua_stock (lower(name));


-- ---------- Lock the tables ----------
alter table ua_members enable row level security;
alter table ua_games   enable row level security;
alter table ua_tickets enable row level security;
alter table ua_stock   enable row level security;
revoke all on ua_members, ua_games, ua_tickets, ua_stock from anon, authenticated;


-- ---------- Seat layout ----------
-- Home: 2 DC + 4 GA. Away: 4 away. Mirrored by SEATS in index.html.
create or replace function ua_seats(p_venue text)
returns text[]
language sql immutable as $fn$
  select case p_venue
    when 'H' then array['DC1','DC2','GA1','GA2','GA3','GA4']
    when 'A' then array['AW1','AW2','AW3','AW4']
    else array[]::text[]
  end;
$fn$;

revoke all on function ua_seats(text) from public, anon, authenticated;


-- ---------- Checking a code ----------
-- The advisory lock queues guesses at one member's code behind each
-- other; a miss holds the queue for a second.
create or replace function ua_pin_ok(p_member uuid, p_pin text, p_admin boolean default false)
returns boolean
language plpgsql security definer set search_path = public as $fn$
begin
  perform pg_advisory_xact_lock(hashtext('ua_pin'), hashtext(coalesce(p_member::text, '')));
  if exists (select 1 from ua_members m
              where m.id = p_member and m.pin = trim(p_pin)
                and (m.is_admin or not p_admin)) then
    return true;
  end if;
  perform pg_sleep(1);
  return false;
end;
$fn$;

revoke all on function ua_pin_ok(uuid, text, boolean) from public, anon, authenticated;


-- ---------- Bootstrap: the first admin ----------
-- SQL editor only. Works once, while there are no members, and
-- generates the code so no code is ever written in this public file.
create or replace function ua_first_admin(p_name text)
returns table (name text, pin text)
language plpgsql security definer set search_path = public as $fn$
declare
  v_pin text := lpad((floor(random() * 10000))::int::text, 4, '0');
begin
  if exists (select 1 from ua_members) then
    raise exception 'members already exist: add people from the app' using errcode = 'P0004';
  end if;
  return query
    insert into ua_members (name, pin, is_admin)
    values (trim(p_name), v_pin, true)
    returning ua_members.name, ua_members.pin;
end;
$fn$;

revoke all on function ua_first_admin(text) from public, anon, authenticated;


-- ---------- Log in ----------
create or replace function ua_login(p_name text, p_pin text)
returns table (id uuid, name text, is_admin boolean)
language plpgsql security definer set search_path = public as $fn$
declare v_id uuid;
begin
  select m.id into v_id from ua_members m
   where lower(m.name) = lower(trim(p_name));
  if v_id is null then
    perform pg_sleep(1);
    return;
  end if;
  if not ua_pin_ok(v_id, p_pin) then
    return;
  end if;
  return query
    select m.id, m.name, m.is_admin from ua_members m where m.id = v_id;
end;
$fn$;


-- ---------- Everything the app shows, in one call ----------
create or replace function ua_load(p_member uuid, p_pin text)
returns jsonb
language plpgsql security definer set search_path = public as $fn$
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;

  return jsonb_build_object(
    'me', (select jsonb_build_object('id', m.id, 'name', m.name, 'is_admin', m.is_admin)
             from ua_members m where m.id = p_member),
    'members', coalesce((select jsonb_agg(m.name order by m.name) from ua_members m), '[]'::jsonb),
    'games', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', g.id,
               'source', g.source,
               'kickoff', g.kickoff,
               'opponent', g.opponent,
               'venue', coalesce(g.venue_override, g.venue),
               'override', g.venue_override is not null,
               'competition', g.competition,
               'gone', g.gone
             ) order by g.kickoff, g.id)
        from ua_games g
       where g.kickoff > now() - interval '45 days'), '[]'::jsonb),
    'tickets', coalesce((
      select jsonb_agg(jsonb_build_object(
               'game_id', t.game_id,
               'seat', t.seat,
               'status', t.status,
               'holder', t.holder,
               'by', m.name,
               'at', t.updated_at
             ))
        from ua_tickets t
        join ua_games g on g.id = t.game_id
        left join ua_members m on m.id = t.updated_by
       where g.kickoff > now() - interval '45 days'), '[]'::jsonb),
    'holders', coalesce((
      select jsonb_agg(h.holder order by h.holder)
        from (select distinct t.holder from ua_tickets t where t.holder is not null) h), '[]'::jsonb),
    'stock', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id,
               'name', s.name,
               'category', s.category,
               'status', s.status,
               'retired', s.retired,
               'by', m.name,
               'at', s.updated_at
             ) order by s.category, s.name)
        from ua_stock s
        left join ua_members m on m.id = s.updated_by), '[]'::jsonb),
    'synced_at', (select max(g.seen_at) from ua_games g where g.source = 'ics')
  );
end;
$fn$;


-- ---------- Tickets: set one seat ----------
-- p_expect is the updated_at the caller last saw (null = no row yet).
-- If the seat has changed since, nothing is written and the caller
-- gets ok:false, so two people can't silently overwrite each other.
-- Locking the game row queues writes to that game's seats.
create or replace function ua_set_seat(p_member uuid, p_pin text, p_game text, p_seat text,
                                       p_status text, p_holder text, p_expect timestamptz)
returns jsonb
language plpgsql security definer set search_path = public as $fn$
declare
  v_game   ua_games;
  v_row    ua_tickets;
  v_found  boolean;
  v_holder text := nullif(trim(coalesce(p_holder, '')), '');
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;

  select * into v_game from ua_games where id = p_game for update;
  if not found then
    raise exception 'That game no longer exists.' using errcode = 'P0004';
  end if;
  if not (p_seat = any(ua_seats(coalesce(v_game.venue_override, v_game.venue)))) then
    raise exception 'That seat isn''t part of this game.' using errcode = 'P0004';
  end if;
  if p_status is null or p_status not in ('free','assigned','void') then
    raise exception 'Unknown seat status.' using errcode = 'P0004';
  end if;
  if p_status = 'assigned' and v_holder is null then
    raise exception 'A name is needed.' using errcode = 'P0004';
  end if;
  if length(v_holder) > 60 then
    raise exception 'That name is too long.' using errcode = 'P0004';
  end if;

  select * into v_row from ua_tickets where game_id = p_game and seat = p_seat;
  v_found := found;
  if (v_found and (p_expect is null or v_row.updated_at <> p_expect))
     or (not v_found and p_expect is not null) then
    return jsonb_build_object('ok', false, 'why', 'changed');
  end if;

  if p_status = 'free' then
    v_holder := null;
  end if;

  insert into ua_tickets (game_id, seat, status, holder, updated_by, updated_at)
  values (p_game, p_seat, p_status, v_holder, p_member, now())
  on conflict (game_id, seat) do update
    set status = excluded.status, holder = excluded.holder,
        updated_by = excluded.updated_by, updated_at = excluded.updated_at;

  return jsonb_build_object('ok', true);
end;
$fn$;


-- ---------- Tickets: games added by hand ----------
create or replace function ua_add_game(p_member uuid, p_pin text, p_kickoff timestamptz,
                                       p_opponent text, p_venue text, p_competition text)
returns text
language plpgsql security definer set search_path = public as $fn$
declare
  v_id  text := 'manual-' || gen_random_uuid()::text;
  v_opp text := trim(coalesce(p_opponent, ''));
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;
  if v_opp = '' or length(v_opp) > 60 then
    raise exception 'Opponent needed (60 characters at most).' using errcode = 'P0004';
  end if;
  if p_venue is null or p_venue not in ('H','A') then
    raise exception 'Home or away?' using errcode = 'P0004';
  end if;
  if p_kickoff is null then
    raise exception 'Kick-off needed.' using errcode = 'P0004';
  end if;

  insert into ua_games (id, source, kickoff, opponent, venue, competition, added_by)
  values (v_id, 'manual', p_kickoff, v_opp, p_venue,
          nullif(left(trim(coalesce(p_competition, '')), 40), ''), p_member);
  return v_id;
end;
$fn$;

-- Hand-added games, and calendar games that have vanished from the feed.
create or replace function ua_delete_game(p_member uuid, p_pin text, p_game text)
returns void
language plpgsql security definer set search_path = public as $fn$
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;
  delete from ua_games where id = p_game and (source = 'manual' or gone);
  if not found then
    raise exception 'Only hand-added games, or ones gone from Arsenal''s calendar, can be deleted.'
      using errcode = 'P0004';
  end if;
end;
$fn$;

-- Fix the seat layout when the calendar gets home/away wrong (or for a
-- neutral ground). p_venue null goes back to the calendar's. Refused
-- while any seat is assigned or void, so nobody's ticket disappears.
create or replace function ua_set_venue(p_member uuid, p_pin text, p_game text, p_venue text)
returns void
language plpgsql security definer set search_path = public as $fn$
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;
  if p_venue is not null and p_venue not in ('H','A') then
    raise exception 'Home or away?' using errcode = 'P0004';
  end if;
  perform 1 from ua_games where id = p_game for update;
  if not found then
    raise exception 'That game no longer exists.' using errcode = 'P0004';
  end if;
  if exists (select 1 from ua_tickets where game_id = p_game and status <> 'free') then
    raise exception 'Clear this game''s seats first.' using errcode = 'P0004';
  end if;
  delete from ua_tickets where game_id = p_game;
  update ua_games set venue_override = p_venue where id = p_game;
end;
$fn$;


-- ---------- Stock ----------
-- Adding a name that already exists (any case) updates that item and
-- brings it back if it was removed, so there's never a duplicate.
create or replace function ua_stock_add(p_member uuid, p_pin text, p_name text,
                                        p_category text, p_status text)
returns uuid
language plpgsql security definer set search_path = public as $fn$
declare
  v_name text := trim(coalesce(p_name, ''));
  v_cat  text := trim(coalesce(p_category, ''));
  v_id   uuid;
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;
  if v_name = '' or length(v_name) > 60 then
    raise exception 'Item name needed (60 characters at most).' using errcode = 'P0004';
  end if;
  if v_cat = '' or length(v_cat) > 40 then
    raise exception 'Category needed (40 characters at most).' using errcode = 'P0004';
  end if;
  if p_status is null or p_status not in ('have','low','out') then
    raise exception 'Unknown status.' using errcode = 'P0004';
  end if;

  insert into ua_stock (name, category, status, updated_by)
  values (v_name, v_cat, p_status, p_member)
  on conflict ((lower(name))) do update
    set category = excluded.category, status = excluded.status, retired = false,
        updated_by = excluded.updated_by, updated_at = now()
  returning id into v_id;
  return v_id;
end;
$fn$;

-- Same status again is a no-op, so a double tap doesn't rewrite "by".
create or replace function ua_stock_set(p_member uuid, p_pin text, p_id uuid, p_status text)
returns void
language plpgsql security definer set search_path = public as $fn$
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;
  if p_status is null or p_status not in ('have','low','out') then
    raise exception 'Unknown status.' using errcode = 'P0004';
  end if;
  update ua_stock
     set status = p_status, updated_by = p_member, updated_at = now()
   where id = p_id and status is distinct from p_status;
end;
$fn$;

-- Rename, recategorise, or remove (retired items stay so the search
-- still finds them, and adding one again brings it back).
create or replace function ua_stock_edit(p_member uuid, p_pin text, p_id uuid,
                                         p_name text, p_category text, p_retired boolean)
returns void
language plpgsql security definer set search_path = public as $fn$
declare
  v_name text := trim(coalesce(p_name, ''));
  v_cat  text := trim(coalesce(p_category, ''));
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;
  if v_name = '' or length(v_name) > 60 then
    raise exception 'Item name needed (60 characters at most).' using errcode = 'P0004';
  end if;
  if v_cat = '' or length(v_cat) > 40 then
    raise exception 'Category needed (40 characters at most).' using errcode = 'P0004';
  end if;
  begin
    update ua_stock
       set name = v_name, category = v_cat, retired = coalesce(p_retired, false),
           updated_by = p_member, updated_at = now()
     where id = p_id;
  exception when unique_violation then
    raise exception 'There''s already an item called that.' using errcode = 'P0004';
  end;
end;
$fn$;


-- ---------- Admin: add someone, read the codes ----------
create or replace function ua_create_member(p_member uuid, p_pin text, p_name text)
returns table (name text, pin text)
language plpgsql security definer set search_path = public as $fn$
declare
  v_name text := trim(coalesce(p_name, ''));
  v_pin  text := lpad((floor(random() * 10000))::int::text, 4, '0');
begin
  if not ua_pin_ok(p_member, p_pin, true) then
    raise exception 'not an admin' using errcode = 'P0003';
  end if;
  if v_name = '' or length(v_name) > 40 then
    raise exception 'Name needed (40 characters at most).' using errcode = 'P0004';
  end if;
  if exists (select 1 from ua_members m where lower(m.name) = lower(v_name)) then
    raise exception 'That name is taken.' using errcode = 'P0004';
  end if;
  return query
    insert into ua_members (name, pin, is_admin)
    values (v_name, v_pin, false)
    returning ua_members.name, ua_members.pin;
end;
$fn$;

create or replace function ua_roster(p_member uuid, p_pin text)
returns table (name text, pin text, is_admin boolean)
language plpgsql security definer set search_path = public as $fn$
begin
  if not ua_pin_ok(p_member, p_pin, true) then
    raise exception 'not an admin' using errcode = 'P0003';
  end if;
  return query select m.name, m.pin, m.is_admin from ua_members m order by m.name;
end;
$fn$;


-- ---------- Who can call what ----------
-- Supabase grants execute on new functions to anon directly, so revoke
-- from anon as well as public before granting back the callable ones.
revoke all on function ua_login(text, text)                                   from public, anon, authenticated;
revoke all on function ua_load(uuid, text)                                    from public, anon, authenticated;
revoke all on function ua_set_seat(uuid, text, text, text, text, text, timestamptz) from public, anon, authenticated;
revoke all on function ua_add_game(uuid, text, timestamptz, text, text, text) from public, anon, authenticated;
revoke all on function ua_delete_game(uuid, text, text)                       from public, anon, authenticated;
revoke all on function ua_set_venue(uuid, text, text, text)                   from public, anon, authenticated;
revoke all on function ua_stock_add(uuid, text, text, text, text)             from public, anon, authenticated;
revoke all on function ua_stock_set(uuid, text, uuid, text)                   from public, anon, authenticated;
revoke all on function ua_stock_edit(uuid, text, uuid, text, text, boolean)   from public, anon, authenticated;
revoke all on function ua_create_member(uuid, text, text)                     from public, anon, authenticated;
revoke all on function ua_roster(uuid, text)                                  from public, anon, authenticated;

grant execute on function ua_login(text, text)                                   to anon, authenticated;
grant execute on function ua_load(uuid, text)                                    to anon, authenticated;
grant execute on function ua_set_seat(uuid, text, text, text, text, text, timestamptz) to anon, authenticated;
grant execute on function ua_add_game(uuid, text, timestamptz, text, text, text) to anon, authenticated;
grant execute on function ua_delete_game(uuid, text, text)                       to anon, authenticated;
grant execute on function ua_set_venue(uuid, text, text, text)                   to anon, authenticated;
grant execute on function ua_stock_add(uuid, text, text, text, text)             to anon, authenticated;
grant execute on function ua_stock_set(uuid, text, uuid, text)                   to anon, authenticated;
grant execute on function ua_stock_edit(uuid, text, uuid, text, text, boolean)   to anon, authenticated;
grant execute on function ua_create_member(uuid, text, text)                     to anon, authenticated;
grant execute on function ua_roster(uuid, text)                                  to anon, authenticated;

commit;
