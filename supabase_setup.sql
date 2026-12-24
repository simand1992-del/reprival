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
      and x.exercise in ('pushups','plank','pullups','squats','situps')
      and x.reps between 1 and case when x.exercise = 'plank' then 3600 else 500 end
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
