-- 4001 Movie Night: Supabase database schema
--
-- Consolidated current state of the live Supabase project `movie-queue`
-- (ref ogsgawiesiwcnhyywpmh), pulled read-only from the database on 2026-12-14.
-- It is the net result of these migrations, applied via the Supabase MCP:
--   20261202045439 movie_queue_schema
--   20261202051046 unlink_me
--   20261202051544 multi_device_names
--   20261203013253 turn_line_skip_and_offturn_watch
--
-- Security model:
--   * Every table has RLS on, no policies, and no grants to anon/authenticated,
--     so the browser can't read or write tables directly.
--   * The page calls only the SECURITY DEFINER functions below, over PostgREST RPC
--     (POST /rest/v1/rpc/<name>) with the publishable key.
--   * A device proves who it is with a random secret kept in localStorage
--     (`mq_secret`). Only its sha256 is stored, in `devices`.
--   * Helpers starting with `_` are not callable by clients.
--
-- Turn logic lives in two places: `_current_turn()` here and `derive()` in
-- index.html. Keep them in sync.
--
-- To recreate on a fresh Supabase project, run this file once in the SQL editor.
-- Supabase already installs pgcrypto in the `extensions` schema; the line below
-- is a no-op there.

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

-- People in the house. `ord` = place in the turn line (lowest goes first).
create table public.people (
  name text not null,
  ord integer not null default 0,
  is_admin boolean not null default false,
  constraint people_pkey primary key (name),
  constraint people_name_check check (char_length(name) >= 1 and char_length(name) <= 40)
);

-- Devices linked to a name. Several devices may link to the same name.
create table public.devices (
  name text not null,
  hash text not null,                       -- sha256(hex) of the device secret
  claimed_at timestamptz not null default now(),
  constraint devices_pkey primary key (hash),
  constraint devices_hash_key unique (hash), -- redundant with the primary key; harmless
  constraint devices_name_fkey foreign key (name) references public.people(name)
    on update cascade on delete cascade
);
create index devices_name_idx on public.devices using btree (name);

-- Movies on each person's ranked list. watched_at is null = still queued.
create table public.movies (
  id uuid not null default gen_random_uuid(),
  owner text not null,
  tmdb_id integer,
  title text not null,
  year text,
  poster text,                              -- TMDB poster path
  rank double precision not null default 0, -- lower = higher on the owner's list
  added_at timestamptz not null default now(),
  watched_at timestamptz,
  watched_by text,
  owner_prev_ord integer,                   -- owner's line spot before the watch, for undo
  constraint movies_pkey primary key (id),
  constraint movies_owner_fkey foreign key (owner) references public.people(name)
    on update cascade on delete cascade,
  constraint movies_title_check check (char_length(title) >= 1 and char_length(title) <= 200)
);
create index movies_owner_rank_idx on public.movies using btree (owner, rank) where (watched_at is null);
create index movies_watched_at_idx on public.movies using btree (watched_at desc) where (watched_at is not null);

-- One emoji reaction per person per movie.
create table public.reactions (
  movie_id uuid not null,
  person text not null,
  emoji text not null,
  constraint reactions_pkey primary key (movie_id, person),
  constraint reactions_movie_id_fkey foreign key (movie_id) references public.movies(id) on delete cascade,
  constraint reactions_person_fkey foreign key (person) references public.people(name)
    on update cascade on delete cascade,
  constraint reactions_emoji_check check (char_length(emoji) <= 16)
);

-- Vetoes. One per person per rolling 7 days. A veto stays active until the next watch.
create table public.vetoes (
  id bigserial not null,
  movie_id uuid not null,
  owner text not null,
  by_person text not null,
  created_at timestamptz not null default now(),
  constraint vetoes_pkey primary key (id),
  constraint vetoes_by_person_fkey foreign key (by_person) references public.people(name)
    on update cascade on delete cascade,
  constraint vetoes_movie_id_fkey foreign key (movie_id) references public.movies(id) on delete cascade
);
create index vetoes_created_at_idx on public.vetoes using btree (created_at desc);

-- Lock every table: RLS on, no policies, no client privileges.
alter table public.people    enable row level security;
alter table public.devices   enable row level security;
alter table public.movies    enable row level security;
alter table public.reactions enable row level security;
alter table public.vetoes    enable row level security;
revoke all on public.people, public.devices, public.movies, public.reactions, public.vetoes
  from anon, authenticated;
revoke all on sequence public.vetoes_id_seq from anon, authenticated;

-- ---------------------------------------------------------------------------
-- Internal helpers (not callable by clients)
-- ---------------------------------------------------------------------------

-- Name linked to this device secret, or raise.
CREATE OR REPLACE FUNCTION public._me(p_secret text)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare v text;
begin
  if p_secret is null or char_length(p_secret) < 32 then raise exception 'bad_secret'; end if;
  select name into v from devices where hash = encode(digest(p_secret, 'sha256'), 'hex');
  if v is null then raise exception 'not_linked'; end if;
  return v;
end $function$;

-- Same as _me, but the person must be an admin.
CREATE OR REPLACE FUNCTION public._admin(p_secret text)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _me(p_secret);
begin
  if not exists (select 1 from people where name = v and is_admin) then raise exception 'not_admin'; end if;
  return v;
end $function$;

-- Whose turn it is: first person in line who has an unwatched movie.
-- Mirrors derive() in index.html.
CREATE OR REPLACE FUNCTION public._current_turn()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select p.name from people p
  where exists (select 1 from movies m where m.owner = p.name and m.watched_at is null)
  order by p.ord, p.name limit 1
$function$;

-- ---------------------------------------------------------------------------
-- Client RPCs
-- ---------------------------------------------------------------------------

-- Whole app state in one call. Polled by the page every 10 s.
-- Works without a secret (me = null).
CREATE OR REPLACE FUNCTION public.get_state(p_secret text DEFAULT NULL::text)
 RETURNS json
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare v_me text;
begin
  if p_secret is not null and char_length(p_secret) >= 32 then
    select name into v_me from devices where hash = encode(digest(p_secret, 'sha256'), 'hex');
  end if;
  return json_build_object(
    'me', v_me,
    'people', coalesce((select json_agg(json_build_object('name', p.name, 'admin', p.is_admin, 'claimed', exists (select 1 from devices d where d.name = p.name)) order by p.ord, p.name)
                        from people p), '[]'),
    'movies', coalesce((select json_agg(json_build_object('id', id, 'owner', owner, 'tmdb', tmdb_id, 'title', title, 'year', year, 'poster', poster, 'added', added_at) order by owner, rank)
                        from movies where watched_at is null), '[]'),
    'watched', coalesce((select json_agg(json_build_object('id', id, 'owner', owner, 'tmdb', tmdb_id, 'title', title, 'year', year, 'poster', poster, 'at', watched_at, 'by', watched_by) order by watched_at desc)
                        from (select * from movies where watched_at is not null order by watched_at desc limit 100) w), '[]'),
    'reactions', coalesce((select json_agg(json_build_object('movie', movie_id, 'person', person, 'emoji', emoji)) from reactions), '[]'),
    'vetoes', coalesce((select json_agg(json_build_object('id', id, 'movie', movie_id, 'owner', owner, 'by', by_person, 'at', created_at) order by created_at desc)
                        from vetoes where created_at > now() - interval '30 days'), '[]')
  );
end $function$;

-- Link this device to a name ("Which one are you?").
CREATE OR REPLACE FUNCTION public.claim(p_secret text, p_name text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare h text;
begin
  if p_secret is null or char_length(p_secret) < 32 then raise exception 'bad_secret'; end if;
  h := encode(digest(p_secret, 'sha256'), 'hex');
  if not exists (select 1 from people where name = p_name) then raise exception 'no_such_person'; end if;
  insert into devices(name, hash) values (p_name, h)
  on conflict (hash) do update set name = excluded.name, claimed_at = now();
  return p_name;
end $function$;

-- Unlink this device only.
CREATE OR REPLACE FUNCTION public.unlink_me(p_secret text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
begin
  perform _me(p_secret);
  delete from devices where hash = encode(digest(p_secret, 'sha256'), 'hex');
end $function$;

-- Add a movie to the bottom of my list.
CREATE OR REPLACE FUNCTION public.add_movie(p_secret text, p_tmdb integer, p_title text, p_year text, p_poster text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _me(p_secret); r double precision; nid uuid;
begin
  if p_tmdb is not null and exists (select 1 from movies where owner = v and tmdb_id = p_tmdb and watched_at is null) then
    raise exception 'duplicate';
  end if;
  if (select count(*) from movies where owner = v and watched_at is null) >= 200 then raise exception 'list_full'; end if;
  select coalesce(max(rank), 0) + 1 into r from movies where owner = v and watched_at is null;
  insert into movies(owner, tmdb_id, title, year, poster, rank)
  values (v, p_tmdb, left(p_title, 200), left(p_year, 4), left(p_poster, 100), r) returning id into nid;
  return nid;
end $function$;

-- Remove a queued movie from my list.
CREATE OR REPLACE FUNCTION public.remove_movie(p_secret text, p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _me(p_secret);
begin
  delete from movies where id = p_id and owner = v and watched_at is null;
end $function$;

-- Reorder my list (ids in new order).
CREATE OR REPLACE FUNCTION public.reorder(p_secret text, p_ids uuid[])
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _me(p_secret);
begin
  update movies m set rank = x.i
  from unnest(p_ids) with ordinality as x(id, i)
  where m.id = x.id and m.owner = v and m.watched_at is null;
end $function$;

-- Mark any queued movie watched. Its owner goes to the back of the line.
CREATE OR REPLACE FUNCTION public.mark_watched(p_secret text, p_movie uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _me(p_secret); o text; prev int;
begin
  select owner into o from movies where id = p_movie and watched_at is null;
  if o is null then return; end if;
  select ord into prev from people where name = o;
  update movies set watched_at = now(), watched_by = v, owner_prev_ord = prev where id = p_movie;
  update people set ord = (select coalesce(max(ord), 0) + 1 from people) where name = o;
end $function$;

-- Undo a watch: back to the list, owner gets their old line spot back.
CREATE OR REPLACE FUNCTION public.unwatch(p_secret text, p_movie uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _me(p_secret); o text; prev int;
begin
  select owner, owner_prev_ord into o, prev from movies where id = p_movie and watched_at is not null;
  if o is null then return; end if;
  update movies set watched_at = null, watched_by = null, owner_prev_ord = null where id = p_movie;
  if prev is not null then update people set ord = prev where name = o; end if;
end $function$;

-- Skip my turn (only the current-turn person). Returns old ord for undo.
CREATE OR REPLACE FUNCTION public.skip_turn(p_secret text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _me(p_secret); prev int;
begin
  if _current_turn() is distinct from v then raise exception 'not_your_turn'; end if;
  select ord into prev from people where name = v;
  update people set ord = (select coalesce(max(ord), 0) + 1 from people) where name = v;
  return prev;
end $function$;

-- Undo a skip: put me back at the given ord.
CREATE OR REPLACE FUNCTION public.unskip_turn(p_secret text, p_ord integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _me(p_secret);
begin
  update people set ord = p_ord where name = v;
end $function$;

-- Set or clear (empty emoji) my reaction on a movie.
CREATE OR REPLACE FUNCTION public.react(p_secret text, p_movie uuid, p_emoji text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _me(p_secret);
begin
  if p_emoji is null or p_emoji = '' then
    delete from reactions where movie_id = p_movie and person = v;
  else
    insert into reactions(movie_id, person, emoji) values (p_movie, v, p_emoji)
    on conflict (movie_id, person) do update set emoji = excluded.emoji;
  end if;
end $function$;

-- Veto someone else's movie. One per person per rolling 7 days.
CREATE OR REPLACE FUNCTION public.veto(p_secret text, p_movie uuid)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _me(p_secret); o text; nid bigint;
begin
  select owner into o from movies where id = p_movie and watched_at is null;
  if o is null then raise exception 'no_such_movie'; end if;
  if o = v then raise exception 'own_movie'; end if;
  if exists (select 1 from vetoes where by_person = v and created_at > now() - interval '7 days') then
    raise exception 'veto_used';
  end if;
  insert into vetoes(movie_id, owner, by_person) values (p_movie, o, v) returning id into nid;
  return nid;
end $function$;

-- Undo my veto within 15 minutes.
CREATE OR REPLACE FUNCTION public.undo_veto(p_secret text, p_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _me(p_secret);
begin
  delete from vetoes where id = p_id and by_person = v and created_at > now() - interval '15 minutes';
end $function$;

-- Admin: set the turn line order (names in new order).
CREATE OR REPLACE FUNCTION public.admin_set_order(p_secret text, p_names text[])
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform _admin(p_secret);
  update people p set ord = x.i from unnest(p_names) with ordinality as x(name, i) where p.name = x.name;
end $function$;

-- Admin: add a person at the back of the line.
CREATE OR REPLACE FUNCTION public.admin_add_person(p_secret text, p_name text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform _admin(p_secret);
  insert into people(name, ord) values (trim(p_name), (select coalesce(max(ord), 0) + 1 from people));
end $function$;

-- Admin: remove a person (cascades to their devices, movies, reactions, vetoes).
CREATE OR REPLACE FUNCTION public.admin_remove_person(p_secret text, p_name text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v text := _admin(p_secret);
begin
  if p_name = v then raise exception 'cannot_remove_self'; end if;
  delete from people where name = p_name;
end $function$;

-- Admin: sign a name out of every device.
CREATE OR REPLACE FUNCTION public.admin_unlink(p_secret text, p_name text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform _admin(p_secret);
  delete from devices where name = p_name;
end $function$;

-- ---------------------------------------------------------------------------
-- Function privileges
-- ---------------------------------------------------------------------------

-- Helpers: nobody but the owner.
revoke all on function public._me(text), public._admin(text), public._current_turn()
  from public, anon, authenticated;

-- Client RPCs: anon and authenticated may execute (the page uses anon).
revoke all on function
  public.get_state(text), public.claim(text, text), public.unlink_me(text),
  public.add_movie(text, integer, text, text, text), public.remove_movie(text, uuid),
  public.reorder(text, uuid[]), public.mark_watched(text, uuid), public.unwatch(text, uuid),
  public.skip_turn(text), public.unskip_turn(text, integer), public.react(text, uuid, text),
  public.veto(text, uuid), public.undo_veto(text, bigint),
  public.admin_set_order(text, text[]), public.admin_add_person(text, text),
  public.admin_remove_person(text, text), public.admin_unlink(text, text)
  from public;
grant execute on function
  public.get_state(text), public.claim(text, text), public.unlink_me(text),
  public.add_movie(text, integer, text, text, text), public.remove_movie(text, uuid),
  public.reorder(text, uuid[]), public.mark_watched(text, uuid), public.unwatch(text, uuid),
  public.skip_turn(text), public.unskip_turn(text, integer), public.react(text, uuid, text),
  public.veto(text, uuid), public.undo_veto(text, bigint),
  public.admin_set_order(text, text[]), public.admin_add_person(text, text),
  public.admin_remove_person(text, text), public.admin_unlink(text, text)
  to anon, authenticated;
