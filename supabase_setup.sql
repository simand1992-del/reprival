-- RepRival database. Safe to run in a project shared with another app:
-- every table sits in its own private "reprival" schema, which the public API
-- cannot reach. The app can only call the rr_* functions at the bottom, and each
-- one checks the player's secret key first.

create schema if not exists reprival;
revoke all on schema reprival from public, anon, authenticated;

create table reprival.players (
  id text primary key check (char_length(id) between 8 and 64),
  secret_hash text not null,
  name text not null default 'Player',
  color text not null default 'orange',
  friend_code text not null unique default ('F' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12))),
  created_at timestamptz not null default now()
);
create table reprival.groups (
  code text primary key default upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8)),
  name text not null,
  created_at timestamptz not null default now()
);
create table reprival.members (
  group_code text not null references reprival.groups on delete cascade,
  player_id text not null references reprival.players on delete cascade,
  joined_at timestamptz not null default now(),
  primary key (group_code, player_id)
);
create index on reprival.members (player_id);
create table reprival.friends (
  player_id text not null references reprival.players on delete cascade,
  friend_id text not null references reprival.players on delete cascade,
  primary key (player_id, friend_id)
);
create index on reprival.friends (friend_id);
create table reprival.sets (
  id text primary key check (char_length(id) between 4 and 64),
  player_id text not null references reprival.players on delete cascade,
  exercise text not null,
  variation text not null default '',
  reps int not null check (reps between 1 and 3600),
  verified boolean not null default false,
  flagged boolean not null default false,
  avg_pace numeric,
  mode text not null default 'touch',
  note text not null default '',
  done_at timestamptz not null default now()
);
create index on reprival.sets (player_id, done_at desc);
create table reprival.likes (
  set_id text not null references reprival.sets on delete cascade,
  player_id text not null references reprival.players on delete cascade,
  created_at timestamptz not null default now(),
  primary key (set_id, player_id)
);
create index on reprival.likes (player_id);
create table reprival.comments (
  id bigint generated always as identity primary key,
  set_id text not null references reprival.sets on delete cascade,
  player_id text not null references reprival.players on delete cascade,
  body text not null check (char_length(body) between 1 and 140),
  created_at timestamptz not null default now()
);
create index on reprival.comments (set_id);
create index on reprival.comments (player_id);

alter table reprival.players enable row level security;
alter table reprival.groups enable row level security;
alter table reprival.members enable row level security;
alter table reprival.friends enable row level security;
alter table reprival.sets enable row level security;
alter table reprival.likes enable row level security;
alter table reprival.comments enable row level security;

-- ---------- internal helpers (not callable by the app) ----------
create function reprival.auth(p_id text, p_secret text) returns void
language plpgsql set search_path = '' as $$
begin
  if not exists (select 1 from reprival.players p where p.id = p_id
      and p.secret_hash = encode(sha256(convert_to(p_secret, 'UTF8')), 'hex')) then
    raise exception 'Not signed in';
  end if;
end $$;

-- Everyone this player may see: people sharing a group, plus 1-on-1 friends.
create function reprival.visible(p_id text) returns setof text
language sql stable set search_path = '' as $$
  select p_id
  union select b.player_id from reprival.members a join reprival.members b using (group_code) where a.player_id = p_id
  union select f.friend_id from reprival.friends f where f.player_id = p_id
$$;

-- ---------- functions the app calls ----------
create function public.rr_sync(p_id text, p_secret text, p_name text, p_color text, p_sets jsonb, p_deletes text[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_name text := coalesce(nullif(left(trim(p_name), 20), ''), 'Player');
  v_color text := case when p_color in ('orange','sky','emerald','amber','rose','violet') then p_color else 'orange' end;
begin
  if char_length(coalesce(p_secret, '')) < 32 then raise exception 'Not signed in'; end if;
  if not exists (select 1 from reprival.players where id = p_id) then
    -- Safety cap so a stranger can't fill the database. Raise it if you outgrow it.
    if (select count(*) from reprival.players) >= 500 then raise exception 'RepRival is full'; end if;
    insert into reprival.players (id, secret_hash, name, color)
    values (p_id, encode(sha256(convert_to(p_secret, 'UTF8')), 'hex'), v_name, v_color)
    on conflict do nothing;
  end if;
  perform reprival.auth(p_id, p_secret);
  if p_name is not null then  -- null means "restoring a backup, keep what is saved"
    update reprival.players set name = v_name, color = v_color
      where id = p_id and (name, color) is distinct from (v_name, v_color);
  end if;

  delete from reprival.sets where player_id = p_id and id = any (coalesce(p_deletes, '{}'));

  if (select count(*) from reprival.sets where player_id = p_id) < 10000 then
    insert into reprival.sets (id, player_id, exercise, variation, reps, verified, flagged, avg_pace, mode, note, done_at)
    select x.id, p_id, x.exercise, left(coalesce(x.variation, ''), 30), x.reps,
           coalesce(x.verified, false) and coalesce(x.mode, '') not in ('manual', 'pacer'), coalesce(x.flagged, false), x."avgPace",
           left(coalesce(x.mode, 'touch'), 10), left(coalesce(x.note, ''), 90),
           least(now(), greatest(now() - interval '2 years', to_timestamp(coalesce(x.ts, extract(epoch from now()) * 1000) / 1000)))
    from (select * from jsonb_to_recordset(coalesce(p_sets, '[]')) as r(id text, exercise text, variation text,
            reps int, verified boolean, flagged boolean, "avgPace" numeric, mode text, note text, ts double precision) limit 100) x
    where char_length(x.id) between 4 and 64
      and x.exercise in ('pushups','plank','pullups','squats','situps','wallsit')
      and x.reps between 1 and case when x.exercise in ('plank','wallsit') then 3600 else 500 end
    on conflict do nothing;
  end if;

  return jsonb_build_object(
    'friendCode', (select friend_code from reprival.players where id = p_id),
    'groups', coalesce((select jsonb_agg(jsonb_build_object('code', g.code, 'name', g.name) order by m.joined_at)
        from reprival.members m join reprival.groups g on g.code = m.group_code where m.player_id = p_id), '[]'),
    'friends', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'color', p.color) order by p.name)
        from reprival.friends f join reprival.players p on p.id = f.friend_id where f.player_id = p_id), '[]'),
    'players', coalesce((select jsonb_agg(jsonb_build_object(
          'id', p.id, 'name', p.name, 'color', p.color,
          'isDirectFriend', exists (select 1 from reprival.friends f where f.player_id = p_id and f.friend_id = p.id),
          'groups', coalesce((select jsonb_agg(b.group_code) from reprival.members a join reprival.members b using (group_code)
                              where a.player_id = p_id and b.player_id = p.id), '[]'),
          -- last 31 days, plus every all-time best
          'sets', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'exercise', s.exercise, 'variation', s.variation,
                'reps', s.reps, 'verified', s.verified, 'flagged', s.flagged, 'avgPace', s.avg_pace, 'mode', s.mode,
                'note', s.note, 'ts', floor(extract(epoch from s.done_at) * 1000)) order by s.done_at desc)
              from (select t.*, row_number() over (partition by t.exercise, t.variation, (t.verified and not t.flagged)
                                                   order by t.reps desc, t.done_at) as rn
                    from reprival.sets t where t.player_id = p.id) s
              where s.rn = 1 or s.done_at > now() - interval '31 days' or p.id = p_id), '[]')))
        from reprival.players p where p.id in (select reprival.visible(p_id))), '[]'),
    'likes', coalesce((select jsonb_agg(jsonb_build_object('setId', l.set_id, 'playerId', l.player_id, 'name', p.name) order by l.created_at)
        from reprival.likes l join reprival.sets s on s.id = l.set_id join reprival.players p on p.id = l.player_id
        where s.player_id in (select reprival.visible(p_id)) and s.done_at > now() - interval '1 year'), '[]'),
    'comments', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'setId', c.set_id, 'playerId', c.player_id,
          'name', p.name, 'body', c.body, 'ts', floor(extract(epoch from c.created_at) * 1000)) order by c.id)
        from reprival.comments c join reprival.sets s on s.id = c.set_id join reprival.players p on p.id = c.player_id
        where s.player_id in (select reprival.visible(p_id)) and s.done_at > now() - interval '1 year'), '[]')
  );
end $$;

create function public.rr_group(p_id text, p_secret text, p_action text, p_value text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_code text; v_name text;
begin
  perform reprival.auth(p_id, p_secret);
  if p_action = 'leave' then
    delete from reprival.members where group_code = upper(p_value) and player_id = p_id;
    delete from reprival.groups g where g.code = upper(p_value)
      and not exists (select 1 from reprival.members m where m.group_code = g.code);
    return '{}';
  end if;
  if (select count(*) from reprival.members where player_id = p_id) >= 20 then raise exception 'You are already in 20 groups'; end if;
  if p_action = 'create' then
    v_name := left(trim(p_value), 20);
    if coalesce(v_name, '') = '' then raise exception 'Enter a group name'; end if;
    insert into reprival.groups (name) values (v_name) returning code into v_code;
  elsif p_action = 'join' then
    select code, name into v_code, v_name from reprival.groups where code = upper(trim(p_value));
    if v_code is null then raise exception 'No group with that code'; end if;
    if (select count(*) from reprival.members where group_code = v_code) >= 60 then raise exception 'That group is full'; end if;
  else raise exception 'Unknown action';
  end if;
  insert into reprival.members (group_code, player_id) values (v_code, p_id) on conflict do nothing;
  return jsonb_build_object('code', v_code, 'name', v_name);
end $$;

create function public.rr_friend(p_id text, p_secret text, p_action text, p_value text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_id text; v_name text;
begin
  perform reprival.auth(p_id, p_secret);
  if p_action = 'unlink' then
    delete from reprival.friends where (player_id = p_id and friend_id = p_value) or (player_id = p_value and friend_id = p_id);
    return '{}';
  elsif p_action = 'link' then
    select id, name into v_id, v_name from reprival.players where friend_code = upper(trim(p_value));
    if v_id is null then raise exception 'That friend link is not valid'; end if;
    if v_id = p_id then raise exception 'That is your own link'; end if;
    insert into reprival.friends values (p_id, v_id), (v_id, p_id) on conflict do nothing;
    return jsonb_build_object('id', v_id, 'name', v_name);
  end if;
  raise exception 'Unknown action';
end $$;

create function public.rr_react(p_id text, p_secret text, p_action text, p_set text, p_body text default null)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform reprival.auth(p_id, p_secret);
  if not exists (select 1 from reprival.sets s where s.id = p_set and s.player_id in (select reprival.visible(p_id))) then
    raise exception 'That score is not available';
  end if;
  if p_action = 'like' then insert into reprival.likes (set_id, player_id) values (p_set, p_id) on conflict do nothing;
  elsif p_action = 'unlike' then delete from reprival.likes where set_id = p_set and player_id = p_id;
  elsif p_action = 'comment' then
    if (select count(*) from reprival.comments where player_id = p_id and created_at > now() - interval '1 hour') >= 60 then
      raise exception 'Too many comments, try again later'; end if;
    insert into reprival.comments (set_id, player_id, body) values (p_set, p_id, left(trim(p_body), 140));
  else raise exception 'Unknown action';
  end if;
end $$;

create function public.rr_delete_me(p_id text, p_secret text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform reprival.auth(p_id, p_secret);
  delete from reprival.players where id = p_id;
  delete from reprival.groups g where not exists (select 1 from reprival.members m where m.group_code = g.code);
end $$;

revoke all on all functions in schema reprival from public, anon, authenticated;
revoke all on function public.rr_sync(text,text,text,text,jsonb,text[]), public.rr_group(text,text,text,text),
  public.rr_friend(text,text,text,text), public.rr_react(text,text,text,text,text), public.rr_delete_me(text,text) from public, authenticated;
grant execute on function public.rr_sync(text,text,text,text,jsonb,text[]), public.rr_group(text,text,text,text),
  public.rr_friend(text,text,text,text), public.rr_react(text,text,text,text,text), public.rr_delete_me(text,text) to anon;
-- ---------- notifications ----------
create extension if not exists pg_net;

create table reprival.push_subs (
  endpoint text primary key,
  player_id text not null references reprival.players on delete cascade,
  p256dh text not null,
  auth text not null,
  created_at timestamptz not null default now()
);
create index on reprival.push_subs (player_id);
create table reprival.push_key (id int primary key default 1 check (id = 1), public_key text not null, private_jwk jsonb not null);
create table reprival.notices (
  id bigint generated always as identity primary key,
  player_id text not null references reprival.players on delete cascade,
  actor_id text references reprival.players on delete cascade,
  title text not null,
  body text not null,
  endpoint text,                       -- null = every phone this player turned on
  kind text not null default 'pass',   -- pass | like | comment
  ref text,                            -- the exercise (pass) or set id (like, comment) a tap opens
  created_at timestamptz not null default now(),
  sent_at timestamptz
);
create index on reprival.notices (player_id, created_at desc);
create index on reprival.notices (actor_id);
create index on reprival.notices (created_at) where sent_at is null;
alter table reprival.push_subs enable row level security;
alter table reprival.push_key enable row level security;
alter table reprival.notices enable row level security;

-- Wakes the sender. It takes no input, so calling it can only deliver what is already waiting.
create function reprival.wake_sender() returns void
language plpgsql set search_path = '' as $$
begin
  perform net.http_post(url := 'https://ugdqpnyvqdwurzvfmsjc.supabase.co/functions/v1/reprival-push', body := '{}'::jsonb);
exception when others then null;  -- a notification problem must never stop a set from saving
end $$;

create or replace function reprival.score_text(p_exercise text, p_n bigint) returns text
language sql immutable set search_path = '' as $$
  select case when p_exercise not in ('plank', 'wallsit') then p_n::text when p_n < 60 then p_n || 's'
              else (p_n / 60) || 'm ' || lpad((p_n % 60)::text, 2, '0') || 's' end
$$;

create or replace function reprival.exercise_name(p_exercise text) returns text
language sql immutable set search_path = '' as $$
  select case p_exercise when 'pushups' then 'push-ups' when 'pullups' then 'pull-ups' when 'situps' then 'sit-ups'
              when 'wallsit' then 'wall sit' else p_exercise end
$$;

-- After sets are saved: tell anyone who was just passed. Each exercise is its own race.
create or replace function reprival.after_sets() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_actor text; v_name text; r record; b record; v_any boolean := false;
begin
  select n.player_id into v_actor from new_sets n limit 1;
  -- Old sets arriving late (a phone that was offline for days) are not news
  if v_actor is null or not exists (select 1 from new_sets n where n.done_at > now() - interval '1 day') then return null; end if;
  select split_part(trim(name), ' ', 1) into v_name from reprival.players where id = v_actor;

  for r in select v.id from reprival.visible(v_actor) as v(id) where v.id <> v_actor
      and exists (select 1 from reprival.push_subs p where p.player_id = v.id)
      and not exists (select 1 from reprival.notices x where x.player_id = v.id and x.actor_id = v_actor and x.kind = 'pass' and x.created_at > now() - interval '30 minutes')
      and (select count(*) from reprival.notices x where x.player_id = v.id and x.actor_id is not null and x.kind = 'pass' and x.created_at > now() - interval '1 day') < 6
  loop
    -- Passed for the week in one of the exercises just done?
    select w.exercise, w.total, w.theirs into b from (
      select e.exercise,
        (select sum(n.reps) from new_sets n where n.exercise = e.exercise and n.done_at > now() - interval '7 days') as added,
        (select sum(s.reps) from reprival.sets s where s.player_id = v_actor and s.exercise = e.exercise and s.done_at > now() - interval '7 days') as total,
        (select sum(s.reps) from reprival.sets s where s.player_id = r.id and s.exercise = e.exercise and s.done_at > now() - interval '7 days') as theirs
      from (select distinct n.exercise from new_sets n where n.done_at > now() - interval '1 day') e) w
      where w.theirs > 0 and w.total > w.theirs and w.total - w.added <= w.theirs
      limit 1;
    if found then
      insert into reprival.notices (player_id, actor_id, ref, title, body)
      values (r.id, v_actor, b.exercise, v_name || ' just passed you in ' || reprival.exercise_name(b.exercise),
              reprival.score_text(b.exercise, b.total) || ' to your ' || reprival.score_text(b.exercise, b.theirs) || ' this week. Time for a set?');
      v_any := true;
      continue;
    end if;
    -- Not passed for the week, but maybe your best set was beaten
    select n.exercise, max(n.reps) as reps, t.best into b
      from new_sets n
      join lateral (select max(s.reps) as best from reprival.sets s where s.player_id = r.id and s.exercise = n.exercise) t on t.best is not null
      where not n.flagged and n.done_at > now() - interval '1 day'
      group by n.exercise, t.best
      having max(n.reps) > t.best
        and coalesce((select max(s.reps) from reprival.sets s where s.player_id = v_actor and s.exercise = n.exercise
                      and s.id not in (select id from new_sets)), 0) <= t.best
      limit 1;
    if found then
      insert into reprival.notices (player_id, actor_id, ref, title, body)
      values (r.id, v_actor, b.exercise, v_name || ' beat your best ' || reprival.exercise_name(b.exercise),
              reprival.score_text(b.exercise, b.reps) || ' to your ' || reprival.score_text(b.exercise, b.best) || '. Want it back?');
      v_any := true;
    end if;
  end loop;
  if v_any then perform reprival.wake_sender(); end if;
  return null;
exception when others then
  raise warning 'reprival notice failed: %', sqlerrm;
  return null;
end $$;
create trigger after_sets after insert on reprival.sets referencing new table as new_sets
  for each statement execute function reprival.after_sets();

-- The app calls this to turn notifications on or off for one phone.
create function public.rr_push(p_id text, p_secret text, p_action text, p_endpoint text, p_p256dh text default null, p_auth text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare v_known boolean;
begin
  perform reprival.auth(p_id, p_secret);
  if p_action = 'off' then
    delete from reprival.push_subs where endpoint = p_endpoint and player_id = p_id;
    return;
  end if;
  -- Only the real browser push services, so the sender can't be pointed anywhere else
  if p_endpoint !~ '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|([a-z0-9-]+\.)*push\.apple\.com|([a-z0-9-]+\.)*notify\.windows\.com)/' or char_length(p_endpoint) > 1000
     or coalesce(p_p256dh, '') !~ '^[A-Za-z0-9_-]{80,100}$' or coalesce(p_auth, '') !~ '^[A-Za-z0-9_-]{16,40}$' then
    raise exception 'This browser is not supported for notifications';
  end if;
  v_known := exists (select 1 from reprival.push_subs where endpoint = p_endpoint and player_id = p_id);
  insert into reprival.push_subs (endpoint, player_id, p256dh, auth) values (p_endpoint, p_id, p_p256dh, p_auth)
    on conflict (endpoint) do update set player_id = excluded.player_id, p256dh = excluded.p256dh, auth = excluded.auth;
  delete from reprival.push_subs where player_id = p_id and endpoint not in
    (select endpoint from reprival.push_subs where player_id = p_id order by created_at desc limit 5);
  if not v_known and (select count(*) from reprival.notices where player_id = p_id and actor_id is null and created_at > now() - interval '1 hour') < 3 then
    insert into reprival.notices (player_id, title, body, endpoint) values (p_id, 'Notifications are on', 'You''ll hear from us when someone passes you.', p_endpoint);
    perform reprival.wake_sender();
  end if;
end $$;

-- ---------- only the sender can call these ----------
create function public.rr_push_key(p_public text default null, p_private jsonb default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if p_public is not null then
    insert into reprival.push_key (public_key, private_jwk) values (p_public, p_private) on conflict do nothing;
  end if;
  return (select jsonb_build_object('public', public_key, 'private', private_jwk) from reprival.push_key);
end $$;

create function public.rr_push_claim() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  delete from reprival.notices where created_at < now() - interval '7 days';
  with due as (
    update reprival.notices set sent_at = now() where id in
      (select id from reprival.notices where sent_at is null and created_at > now() - interval '1 hour' order by id limit 50 for update skip locked)
    returning *)
  select jsonb_agg(jsonb_build_object('title', d.title, 'body', d.body,
      'open', case when d.ref is null then '' when d.kind = 'pass' then 'race=' || d.ref else 'set=' || d.ref end, 'endpoint', s.endpoint, 'p256dh', s.p256dh, 'auth', s.auth))
    into v from due d join reprival.push_subs s on s.player_id = d.player_id and (d.endpoint is null or d.endpoint = s.endpoint);
  return coalesce(v, '[]');
end $$;

create function public.rr_push_drop(p_endpoint text) returns void
language sql security definer set search_path = '' as $$ delete from reprival.push_subs where endpoint = p_endpoint $$;

revoke all on all functions in schema reprival from public, anon, authenticated;
revoke all on function public.rr_push(text,text,text,text,text,text), public.rr_push_key(text,jsonb), public.rr_push_claim(), public.rr_push_drop(text) from public, anon, authenticated;
grant execute on function public.rr_push(text,text,text,text,text,text) to anon;
grant execute on function public.rr_push_key(text,jsonb), public.rr_push_claim(), public.rr_push_drop(text) to service_role;

-- ---------- likes and comments ----------
create function reprival.set_label(p_exercise text, p_reps bigint) returns text
language sql immutable set search_path = '' as $$
  select reprival.score_text(p_exercise, p_reps) || ' ' ||
    case when p_reps = 1 and p_exercise not in ('plank', 'wallsit') then rtrim(reprival.exercise_name(p_exercise), 's') else reprival.exercise_name(p_exercise) end
$$;

create function reprival.after_social() returns trigger
language plpgsql security definer set search_path = '' as $$
declare s record; v_name text; v_kind text := case tg_table_name when 'likes' then 'like' else 'comment' end; v_ref text; v_count int;
begin
  select * into s from reprival.sets where id = new.set_id;
  select split_part(trim(name), ' ', 1) into v_name from reprival.players where id = new.player_id;
  v_ref := new.set_id;

  if v_kind = 'like' and s.player_id = new.player_id then return null; end if;
  -- A comment on someone's set tells the owner. A comment on your own set tells the people already
  -- talking there. Nobody is ever told about something they did themselves.
  insert into reprival.notices (player_id, actor_id, kind, ref, title, body)
  select t.id, new.player_id, v_kind, v_ref,
    v_name || case when v_kind = 'like' then ' liked your ' when t.id = s.player_id then ' commented on your ' else ' replied on their ' end
      || reprival.set_label(s.exercise, s.reps),
    case when v_kind = 'like' then 'You got a heart. Open RepRival to see it.' else to_jsonb(new) ->> 'body' end
  from (
    select s.player_id as id where s.player_id <> new.player_id
    union
    select c.player_id from reprival.comments c where v_kind = 'comment' and s.player_id = new.player_id
      and c.set_id = new.set_id and c.player_id <> new.player_id and c.player_id in (select reprival.visible(s.player_id))
  ) t
  where exists (select 1 from reprival.push_subs p where p.player_id = t.id)
    -- tapping the heart on and off only counts once
    and not (v_kind = 'like' and exists (select 1 from reprival.notices x where x.kind = 'like' and x.ref = v_ref and x.player_id = t.id and x.actor_id = new.player_id))
    and (select count(*) from reprival.notices x where x.kind <> 'pass' and x.player_id = t.id and x.actor_id = new.player_id and x.created_at > now() - interval '10 minutes') < 4
    and (select count(*) from reprival.notices x where x.kind <> 'pass' and x.player_id = t.id and x.created_at > now() - interval '1 day') < 25;
  get diagnostics v_count = row_count;
  if v_count > 0 then perform reprival.wake_sender(); end if;
  return null;
exception when others then
  raise warning 'reprival social notice failed: %', sqlerrm;
  return null;
end $$;
create trigger after_like after insert on reprival.likes for each row execute function reprival.after_social();
create trigger after_comment after insert on reprival.comments for each row execute function reprival.after_social();
revoke all on function reprival.set_label(text, bigint), reprival.after_social() from public, anon, authenticated;
