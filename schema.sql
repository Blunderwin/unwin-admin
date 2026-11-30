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
alter table ua_members add column if not exists feed_token uuid not null default gen_random_uuid();
create unique index if not exists ua_members_feed on ua_members (feed_token);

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

create table if not exists ua_extras (
  id        uuid primary key default gen_random_uuid(),
  game_id   text not null references ua_games(id) on delete cascade,
  kind      text not null check (kind in ('DC','GA','AW')),
  n         int not null check (n between 1 and 10),
  from_name text,
  added_by  uuid references ua_members(id) on delete set null,
  added_at  timestamptz not null default now()
);
alter table ua_tickets add column if not exists extra uuid references ua_extras(id) on delete cascade;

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

create table if not exists ua_diary (
  id         uuid primary key default gen_random_uuid(),
  title      text not null,
  starts_at  timestamptz not null,
  minutes    int not null check (minutes between 5 and 20160),
  people     text[] not null default '{}',
  notes      text,
  ics_token  uuid not null unique default gen_random_uuid(),
  seq        int not null default 0,
  updated_by uuid references ua_members(id) on delete set null,
  updated_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create index if not exists ua_diary_starts on ua_diary (starts_at);
alter table ua_diary add column if not exists created_by uuid references ua_members(id) on delete set null;

-- PostgREST serves a function's result with the media type named by its
-- return domain, so ua_diary_ics comes back as a calendar file. PostgREST
-- fixes the name, hence no ua_ prefix.
do $do$
begin
  if not exists (select 1 from pg_type t join pg_namespace n on n.oid = t.typnamespace
                  where n.nspname = 'public' and t.typname = 'text/calendar') then
    create domain "text/calendar" as text;
  end if;
end;
$do$;


-- ---------- Lock the tables ----------
alter table ua_members enable row level security;
alter table ua_games   enable row level security;
alter table ua_tickets enable row level security;
alter table ua_stock   enable row level security;
alter table ua_diary   enable row level security;
alter table ua_extras  enable row level security;
revoke all on ua_members, ua_games, ua_tickets, ua_stock, ua_diary, ua_extras from anon, authenticated;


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
               'extra', t.extra is not null,
               'from', x.from_name,
               'by', m.name,
               'at', t.updated_at
             ))
        from ua_tickets t
        join ua_games g on g.id = t.game_id
        left join ua_extras x on x.id = t.extra
        left join ua_members m on m.id = t.updated_by
       where g.kickoff > now() - interval '45 days'), '[]'::jsonb),
    'holders', coalesce((
      select jsonb_agg(h.holder order by h.holder)
        from (select distinct t.holder from ua_tickets t where t.holder is not null) h), '[]'::jsonb),
    'gifts', coalesce((
      select jsonb_agg(jsonb_build_object('from', s.from_name, 'kind', s.kind, 'n', s.n) order by s.last desc)
        from (select min(x.from_name) as from_name, x.kind, x.n, max(x.added_at) as last
                from ua_extras x
               where x.from_name is not null
               group by lower(x.from_name), x.kind, x.n
               order by max(x.added_at) desc
               limit 8) s), '[]'::jsonb),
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
    'diary', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', e.id,
               'title', e.title,
               'starts', e.starts_at,
               'minutes', e.minutes,
               'people', to_jsonb(e.people),
               'notes', e.notes,
               'token', e.ics_token,
               'by', m.name,
               'at', e.updated_at
             ) order by e.starts_at, e.id)
      from ua_diary e
      left join ua_members m on m.id = e.updated_by
     where e.starts_at > now() - interval '45 days'
       and ua_diary_visible(e.people, e.created_by, p_member)), '[]'::jsonb),
  'feed', (select m.feed_token from ua_members m where m.id = p_member),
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
  if not (p_seat = any(ua_seats(coalesce(v_game.venue_override, v_game.venue)))
          or exists (select 1 from ua_tickets where game_id = p_game and seat = p_seat and extra is not null)) then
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
  if exists (select 1 from ua_tickets where game_id = p_game and extra is not null) then
    raise exception 'Remove the extra seats first.' using errcode = 'P0004';
  end if;
  delete from ua_tickets where game_id = p_game;
  update ua_games set venue_override = p_venue where id = p_game;
end;
$fn$;

-- Extra seats for one game, bought or given (p_from). Numbered on from
-- the highest seat of that kind, so the usual layout never moves.
create or replace function ua_add_seats(p_member uuid, p_pin text, p_game text, p_kind text,
                                        p_count int, p_from text)
returns void
language plpgsql security definer set search_path = public as $fn$
declare
  v_game  ua_games;
  v_venue text;
  v_from  text := nullif(trim(coalesce(p_from, '')), '');
  v_next  int;
  v_id    uuid;
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;
  select * into v_game from ua_games where id = p_game for update;
  if not found then
    raise exception 'That game no longer exists.' using errcode = 'P0004';
  end if;
  v_venue := coalesce(v_game.venue_override, v_game.venue);
  if p_kind is null or not ((v_venue = 'H' and p_kind in ('DC','GA')) or (v_venue = 'A' and p_kind = 'AW')) then
    raise exception 'Those seats don''t go with this game.' using errcode = 'P0004';
  end if;
  if p_count is null or p_count < 1 or p_count > 10 then
    raise exception 'Between 1 and 10 seats at a time.' using errcode = 'P0004';
  end if;
  if length(v_from) > 40 then
    raise exception 'That name is too long.' using errcode = 'P0004';
  end if;
  if (select count(*) from ua_tickets where game_id = p_game and extra is not null) + p_count > 20 then
    raise exception 'That''s more than 20 extra seats for one game.' using errcode = 'P0004';
  end if;

  select coalesce(max(substr(s.seat, 3)::int), 0) + 1 into v_next
    from (select unnest(ua_seats(v_venue)) as seat
          union all
          select t.seat from ua_tickets t where t.game_id = p_game) s
   where left(s.seat, 2) = p_kind and substr(s.seat, 3) ~ '^[0-9]+$';

  insert into ua_extras (game_id, kind, n, from_name, added_by)
  values (p_game, p_kind, p_count, v_from, p_member)
  returning id into v_id;

  insert into ua_tickets (game_id, seat, status, holder, extra, updated_by, updated_at)
  select p_game, p_kind || (v_next + i), 'free', null, v_id, p_member, now()
    from generate_series(0, p_count - 1) as i;
end;
$fn$;

-- Only an extra seat, and only while it's free.
create or replace function ua_remove_seat(p_member uuid, p_pin text, p_game text, p_seat text)
returns void
language plpgsql security definer set search_path = public as $fn$
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;
  perform 1 from ua_games where id = p_game for update;
  delete from ua_tickets
   where game_id = p_game and seat = p_seat and extra is not null and status = 'free';
  if not found then
    raise exception 'Only a free extra seat can be removed. Clear it first.' using errcode = 'P0004';
  end if;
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


-- ---------- Diary ----------
-- An event is seen, edited and deleted only by the people on it and
-- whoever added it. people holds member names, matched in any case.
create or replace function ua_diary_visible(p_people text[], p_created_by uuid, p_member uuid)
returns boolean
language sql stable as $fn$
  select coalesce(p_created_by = p_member, false)
      or exists (select 1 from ua_members m, unnest(p_people) x
                  where m.id = p_member and lower(x) = lower(m.name));
$fn$;

revoke all on function ua_diary_visible(text[], uuid, uuid) from public, anon, authenticated;

-- New event when p_id is null. Edits send the updated_at the form opened
-- with; if someone saved since, nothing is written and ok:false comes back.
create or replace function ua_diary_save(p_member uuid, p_pin text, p_id uuid, p_title text,
                                         p_starts timestamptz, p_minutes int, p_people text[],
                                         p_notes text, p_expect timestamptz)
returns jsonb
language plpgsql security definer set search_path = public as $fn$
declare
  v_title  text := trim(coalesce(p_title, ''));
  v_notes  text := nullif(trim(coalesce(p_notes, '')), '');
  v_people text[];
  v_row    ua_diary;
  v_id     uuid;
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;
  if v_title = '' or length(v_title) > 80 then
    raise exception 'Say what it is (80 characters at most).' using errcode = 'P0004';
  end if;
  if p_starts is null then
    raise exception 'Pick a date and a start time.' using errcode = 'P0004';
  end if;
  if p_minutes is null or p_minutes < 5 or p_minutes > 20160 then
    raise exception 'Pick how long it lasts.' using errcode = 'P0004';
  end if;
  if length(v_notes) > 2000 then
    raise exception 'Notes are too long (2,000 characters at most).' using errcode = 'P0004';
  end if;
  select coalesce(array_agg(m.name order by lower(m.name)), '{}'::text[]) into v_people
    from ua_members m
   where lower(m.name) in (select lower(trim(x)) from unnest(coalesce(p_people, '{}'::text[])) x);
  if cardinality(v_people) = 0 then
    raise exception 'Pick who''s coming.' using errcode = 'P0004';
  end if;
  if cardinality(v_people) < (select count(distinct lower(trim(x)))
                                from unnest(coalesce(p_people, '{}'::text[])) x where trim(x) <> '') then
    raise exception 'Only family members can be added: an admin adds them from the name button.' using errcode = 'P0004';
  end if;

  if p_id is null then
  insert into ua_diary (title, starts_at, minutes, people, notes, created_by, updated_by)
  values (v_title, p_starts, p_minutes, v_people, v_notes, p_member, p_member)
    returning id into v_id;
    return jsonb_build_object('ok', true, 'id', v_id);
  end if;

  select * into v_row from ua_diary where id = p_id for update;
  if not found or not ua_diary_visible(v_row.people, v_row.created_by, p_member) then
    raise exception 'That event has been deleted.' using errcode = 'P0004';
  end if;
  if p_expect is null or v_row.updated_at <> p_expect then
    return jsonb_build_object('ok', false, 'why', 'changed');
  end if;
  update ua_diary
     set title = v_title, starts_at = p_starts, minutes = p_minutes, people = v_people,
         notes = v_notes, seq = seq + 1, updated_by = p_member, updated_at = now()
   where id = p_id;
  return jsonb_build_object('ok', true, 'id', p_id);
end;
$fn$;

create or replace function ua_diary_delete(p_member uuid, p_pin text, p_id uuid)
returns void
language plpgsql security definer set search_path = public as $fn$
begin
  if not ua_pin_ok(p_member, p_pin) then
    raise exception 'wrong code' using errcode = 'P0003';
  end if;
  delete from ua_diary e where e.id = p_id and ua_diary_visible(e.people, e.created_by, p_member);
  if not found then
    raise exception 'That event was already deleted.' using errcode = 'P0004';
  end if;
end;
$fn$;

-- iCalendar text escaping: backslash, semicolon, comma, newline.
create or replace function ua_ics_text(p text)
returns text
language sql immutable as $fn$
  select replace(replace(replace(replace(replace(coalesce(p, ''),
           E'\\', E'\\\\'), ';', E'\\;'), ',', E'\\,'), E'\r', ''), E'\n', E'\\n');
$fn$;

revoke all on function ua_ics_text(text) from public, anon, authenticated;

-- Content lines joined with CRLF, nulls dropped, long lines folded.
create or replace function ua_ics_lines(p_lines text[])
returns text
language sql immutable as $fn$
  select coalesce(string_agg(regexp_replace(x.l, '(.{70})(?=.)', E'\\1\r\n ', 'g'), E'\r\n' order by x.n), '')
    from unnest(p_lines) with ordinality as x(l, n)
   where x.l is not null;
$fn$;

create or replace function ua_ics_vevent(e ua_diary)
returns text
language plpgsql stable as $fn$
declare
  v_utc  constant text := 'YYYYMMDD"T"HH24MISS"Z"';
  v_desc text := concat_ws(E'\n\n',
                   case when cardinality(e.people) > 0 then 'With: ' || array_to_string(e.people, ', ') end,
                   e.notes);
begin
  return ua_ics_lines(array[
    'BEGIN:VEVENT',
    'UID:' || e.id::text || '@unwin-admin',
    'SEQUENCE:' || e.seq::text,
    'DTSTAMP:' || to_char(e.updated_at at time zone 'UTC', v_utc),
    'DTSTART:' || to_char(e.starts_at at time zone 'UTC', v_utc),
    'DTEND:' || to_char((e.starts_at + make_interval(mins => e.minutes)) at time zone 'UTC', v_utc),
    'SUMMARY:' || ua_ics_text(e.title),
    case when v_desc <> '' then 'DESCRIPTION:' || ua_ics_text(v_desc) end,
    'END:VEVENT']);
end;
$fn$;

-- p_name set = a subscribed calendar (named, refreshed hourly).
create or replace function ua_ics_calendar(p_name text, p_body text)
returns text
language sql immutable as $fn$
  select ua_ics_lines(array[
           'BEGIN:VCALENDAR',
           'VERSION:2.0',
           'PRODID:-//Unwin Admin//Diary//EN',
           'CALSCALE:GREGORIAN',
           'METHOD:PUBLISH',
           case when p_name is not null then 'X-WR-CALNAME:' || ua_ics_text(p_name) end,
           case when p_name is not null then 'REFRESH-INTERVAL;VALUE=DURATION:PT1H' end,
           case when p_name is not null then 'X-PUBLISHED-TTL:PT1H' end])
         || E'\r\n' || coalesce(nullif(p_body, '') || E'\r\n', '') || 'END:VCALENDAR' || E'\r\n';
$fn$;

revoke all on function ua_ics_lines(text[])        from public, anon, authenticated;
revoke all on function ua_ics_vevent(ua_diary)     from public, anon, authenticated;
revoke all on function ua_ics_calendar(text, text) from public, anon, authenticated;

-- One event as an .ics file, opened by link with no code: the secret
-- token is the key. apikey is ignored; it is there so the link's
-- ?apikey= matches this function if the gateway passes it through.
create or replace function ua_diary_ics(p_token uuid, apikey text default null)
returns "text/calendar"
language plpgsql stable security definer set search_path = public as $fn$
declare
  e ua_diary;
begin
  select * into e from ua_diary where ics_token = p_token;
  if not found then
    raise exception 'This event has been deleted.' using errcode = 'P0004';
  end if;
  return ua_ics_calendar(null, ua_ics_vevent(e));
end;
$fn$;

-- One member's subscribed calendar: every event they're on. The member's
-- feed_token is the key; apikey as above.
create or replace function ua_diary_feed(p_token uuid, apikey text default null)
returns "text/calendar"
language plpgsql stable security definer set search_path = public as $fn$
declare
  v_name text;
begin
  select m.name into v_name from ua_members m where m.feed_token = p_token;
  if v_name is null then
    raise exception 'This calendar link no longer works.' using errcode = 'P0004';
  end if;
  return ua_ics_calendar('Unwin diary',
           (select string_agg(ua_ics_vevent(e), E'\r\n' order by e.starts_at, e.id)
              from ua_diary e
             where e.starts_at > now() - interval '90 days'
               and exists (select 1 from unnest(e.people) x where lower(x) = lower(v_name))));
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

drop function if exists ua_roster(uuid, text);
create or replace function ua_roster(p_member uuid, p_pin text)
returns table (name text, pin text, is_admin boolean, feed uuid)
language plpgsql security definer set search_path = public as $fn$
begin
  if not ua_pin_ok(p_member, p_pin, true) then
    raise exception 'not an admin' using errcode = 'P0003';
  end if;
  return query select m.name, m.pin, m.is_admin, m.feed_token from ua_members m order by m.name;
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
revoke all on function ua_add_seats(uuid, text, text, text, int, text)        from public, anon, authenticated;
revoke all on function ua_remove_seat(uuid, text, text, text)                 from public, anon, authenticated;
revoke all on function ua_stock_add(uuid, text, text, text, text)             from public, anon, authenticated;
revoke all on function ua_stock_set(uuid, text, uuid, text)                   from public, anon, authenticated;
revoke all on function ua_stock_edit(uuid, text, uuid, text, text, boolean)   from public, anon, authenticated;
revoke all on function ua_create_member(uuid, text, text)                     from public, anon, authenticated;
revoke all on function ua_roster(uuid, text)                                  from public, anon, authenticated;
revoke all on function ua_diary_save(uuid, text, uuid, text, timestamptz, int, text[], text, timestamptz) from public, anon, authenticated;
revoke all on function ua_diary_delete(uuid, text, uuid)                      from public, anon, authenticated;
revoke all on function ua_diary_ics(uuid, text)                               from public, anon, authenticated;
revoke all on function ua_diary_feed(uuid, text)                              from public, anon, authenticated;

grant execute on function ua_login(text, text)                                   to anon, authenticated;
grant execute on function ua_load(uuid, text)                                    to anon, authenticated;
grant execute on function ua_set_seat(uuid, text, text, text, text, text, timestamptz) to anon, authenticated;
grant execute on function ua_add_game(uuid, text, timestamptz, text, text, text) to anon, authenticated;
grant execute on function ua_delete_game(uuid, text, text)                       to anon, authenticated;
grant execute on function ua_set_venue(uuid, text, text, text)                   to anon, authenticated;
grant execute on function ua_add_seats(uuid, text, text, text, int, text)        to anon, authenticated;
grant execute on function ua_remove_seat(uuid, text, text, text)                 to anon, authenticated;
grant execute on function ua_stock_add(uuid, text, text, text, text)             to anon, authenticated;
grant execute on function ua_stock_set(uuid, text, uuid, text)                   to anon, authenticated;
grant execute on function ua_stock_edit(uuid, text, uuid, text, text, boolean)   to anon, authenticated;
grant execute on function ua_create_member(uuid, text, text)                     to anon, authenticated;
grant execute on function ua_roster(uuid, text)                                  to anon, authenticated;
grant execute on function ua_diary_save(uuid, text, uuid, text, timestamptz, int, text[], text, timestamptz) to anon, authenticated;
grant execute on function ua_diary_delete(uuid, text, uuid)                      to anon, authenticated;
grant execute on function ua_diary_ics(uuid, text)                               to anon, authenticated;
grant execute on function ua_diary_feed(uuid, text)                              to anon, authenticated;

notify pgrst, 'reload schema';

commit;
