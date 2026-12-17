-- Tötenspiel: Datenbank für Supabase.
-- Alle Tabellen sind für den öffentlichen Schlüssel gesperrt (RLS ohne Policies).
-- Die App spricht nur über die Funktionen unten, und jede prüft den geheimen Spieler-Token.
-- So sieht jeder nur seinen eigenen Zettel, auch der Spielleiter nicht die der anderen.

create table if not exists games (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  join_code text not null unique,
  status text not null default 'lobby',   -- lobby | running | over
  round int not null default 0,
  winner uuid,
  created_at timestamptz not null default now()
);
create table if not exists players (
  id uuid primary key default gen_random_uuid(),
  game_id uuid not null references games(id) on delete cascade,
  name text not null,
  token text not null unique default replace(gen_random_uuid()::text,'-','') || replace(gen_random_uuid()::text,'-',''),
  is_admin boolean not null default false,
  alive boolean not null default false,
  round int not null default 0,
  created_at timestamptz not null default now()
);
create table if not exists items (
  id uuid primary key default gen_random_uuid(),
  game_id uuid not null references games(id) on delete cascade,
  player_id uuid not null references players(id) on delete cascade,
  text text not null,
  created_at timestamptz not null default now()
);
create table if not exists missions (
  player_id uuid primary key references players(id) on delete cascade,
  game_id uuid not null references games(id) on delete cascade,
  target_id uuid not null references players(id) on delete cascade,
  item text not null,
  round int not null
);
create table if not exists kills (
  id uuid primary key default gen_random_uuid(),
  game_id uuid not null references games(id) on delete cascade,
  round int not null,
  killer_id uuid not null references players(id) on delete cascade,
  victim_id uuid not null references players(id) on delete cascade,
  item text not null,
  status text not null default 'pending',  -- pending | confirmed | rejected | void
  created_at timestamptz not null default now()
);
create index if not exists players_game on players(game_id);
create index if not exists items_game on items(game_id);
create index if not exists kills_game on kills(game_id, round);

alter table games enable row level security;
alter table players enable row level security;
alter table items enable row level security;
alter table missions enable row level security;
alter table kills enable row level security;
revoke all on games, players, items, missions, kills from anon, authenticated;

-- Hilfsfunktion: Spieler zum Token, sonst Fehler
create or replace function _me(p_token text) returns players
language plpgsql security definer set search_path = public as $$
declare r players;
begin
  select * into r from players where token = p_token;
  if not found then raise exception 'Unbekannter Link. Frag den Spielleiter nach einem neuen.'; end if;
  return r;
end $$;

create or replace function create_game(p_game text, p_name text) returns json
language plpgsql security definer set search_path = public as $$
declare g games; p players; code text;
begin
  if coalesce(trim(p_game),'') = '' or coalesce(trim(p_name),'') = '' then raise exception 'Name fehlt.'; end if;
  loop
    code := upper(substr(md5(random()::text), 1, 6));
    exit when not exists (select 1 from games where join_code = code);
  end loop;
  insert into games(name, join_code) values (left(trim(p_game),40), code) returning * into g;
  insert into players(game_id, name, is_admin) values (g.id, left(trim(p_name),30), true) returning * into p;
  return json_build_object('token', p.token, 'code', g.join_code);
end $$;

create or replace function join_game(p_code text, p_name text) returns json
language plpgsql security definer set search_path = public as $$
declare g games; p players;
begin
  select * into g from games where join_code = upper(trim(p_code));
  if not found then raise exception 'Dieses Spiel gibt es nicht.'; end if;
  if coalesce(trim(p_name),'') = '' then raise exception 'Name fehlt.'; end if;
  if (select count(*) from players where game_id = g.id) >= 60 then raise exception 'Das Spiel ist voll.'; end if;
  insert into players(game_id, name) values (g.id, left(trim(p_name),30)) returning * into p;
  return json_build_object('token', p.token);
end $$;

create or replace function game_info(p_code text) returns json
language sql security definer set search_path = public as $$
  select json_build_object('name', name) from games where join_code = upper(trim(p_code));
$$;

create or replace function get_state(p_token text) returns json
language plpgsql security definer set search_path = public as $$
declare me players; g games; m missions;
begin
  me := _me(p_token);
  select * into g from games where id = me.game_id;
  select * into m from missions where player_id = me.id and round = g.round;
  return json_build_object(
    'game', json_build_object('name', g.name, 'code', g.join_code, 'status', g.status, 'round', g.round,
                              'winner', (select name from players where id = g.winner)),
    'me', json_build_object('id', me.id, 'name', me.name, 'admin', me.is_admin, 'alive', me.alive, 'round', me.round),
    'players', coalesce((select json_agg(json_build_object(
        'id', p.id, 'name', p.name, 'alive', p.alive, 'round', p.round, 'admin', p.is_admin,
        'items', (select count(*) from items i where i.player_id = p.id),
        'kills', (select count(*) from kills k where k.killer_id = p.id and k.round = g.round and k.status = 'confirmed'))
        order by p.created_at) from players p where p.game_id = g.id), '[]'),
    'my_items', coalesce((select json_agg(json_build_object('id', id, 'text', text) order by created_at)
        from items where player_id = me.id), '[]'),
    'pot', (select count(*) from items where game_id = g.id),
    'mission', case when m.player_id is null or not me.alive or g.status <> 'running' then null else
        json_build_object('target', (select name from players where id = m.target_id), 'item', m.item,
          'pending', exists(select 1 from kills where killer_id = me.id and victim_id = m.target_id and round = g.round and status = 'pending')) end,
    'claim', (select json_build_object('id', k.id, 'killer', p.name, 'item', k.item) from kills k join players p on p.id = k.killer_id
        where k.victim_id = me.id and k.round = g.round and k.status = 'pending' and g.status = 'running' limit 1),
    'death', (select json_build_object('killer', p.name, 'item', k.item) from kills k join players p on p.id = k.killer_id
        where k.victim_id = me.id and k.round = g.round and k.status = 'confirmed' limit 1),
    'feed', coalesce((select json_agg(json_build_object('killer', a.name, 'victim', b.name, 'item', k.item, 'at', k.created_at) order by k.created_at desc)
        from kills k join players a on a.id = k.killer_id join players b on b.id = k.victim_id
        where k.game_id = g.id and k.round = g.round and k.status = 'confirmed'), '[]')
  );
end $$;

create or replace function add_item(p_token text, p_text text) returns void
language plpgsql security definer set search_path = public as $$
declare me players;
begin
  me := _me(p_token);
  if coalesce(trim(p_text),'') = '' then return; end if;
  if (select count(*) from items where player_id = me.id) >= 20 then raise exception 'Maximal 20 Gegenstände pro Person.'; end if;
  insert into items(game_id, player_id, text) values (me.game_id, me.id, left(trim(p_text),60));
end $$;

create or replace function delete_item(p_token text, p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me players;
begin
  me := _me(p_token);
  delete from items where id = p_id and player_id = me.id;
end $$;

create or replace function rename_me(p_token text, p_name text) returns void
language plpgsql security definer set search_path = public as $$
declare me players;
begin
  me := _me(p_token);
  if coalesce(trim(p_name),'') = '' then return; end if;
  update players set name = left(trim(p_name),30) where id = me.id;
end $$;

-- Auslosen: ein großer Kreis, jeder bekommt einen Gegenstand, möglichst nicht den eigenen
create or replace function draw(p_token text) returns void
language plpgsql security definer set search_path = public as $$
declare me players; g games; ids uuid[]; pool record; n int; i int; tries int := 0;
        its text[]; bys uuid[]; ok boolean; give text[];
begin
  me := _me(p_token);
  if not me.is_admin then raise exception 'Nur der Spielleiter kann auslosen.'; end if;
  select * into g from games where id = me.game_id for update;
  if g.status = 'running' then raise exception 'Die Runde läuft schon.'; end if;
  select array_agg(id order by random()) into ids from players where game_id = g.id;
  n := coalesce(array_length(ids,1),0);
  if n < 3 then raise exception 'Ihr braucht mindestens 3 Spieler.'; end if;
  if not exists (select 1 from items where game_id = g.id) then raise exception 'Der Topf ist leer.'; end if;
  -- Gegenstände verteilen: bis zu 300 Versuche, dass niemand seinen eigenen bekommt
  loop
    tries := tries + 1;
    select array_agg(text), array_agg(player_id) into its, bys
      from (select text, player_id from items where game_id = g.id order by random()) s;
    -- zu wenige Gegenstände: Topf auffüllen, indem er wiederholt wird
    while array_length(its,1) < n loop
      its := its || its; bys := bys || bys;
    end loop;
    ok := true;
    for i in 1..n loop
      if bys[i] = ids[i] then ok := false; exit; end if;
    end loop;
    exit when ok or tries >= 300;
  end loop;
  delete from missions where game_id = g.id;
  update players set alive = false, round = 0 where game_id = g.id;
  for i in 1..n loop
    insert into missions(player_id, game_id, target_id, item, round)
      values (ids[i], g.id, ids[(i % n) + 1], its[i], g.round + 1);
    update players set alive = true, round = g.round + 1 where id = ids[i];
  end loop;
  update games set status = 'running', round = round + 1, winner = null where id = g.id;
end $$;

create or replace function to_lobby(p_token text) returns void
language plpgsql security definer set search_path = public as $$
declare me players;
begin
  me := _me(p_token);
  if not me.is_admin then raise exception 'Nur der Spielleiter darf das.'; end if;
  delete from missions where game_id = me.game_id;
  update kills set status = 'void' where game_id = me.game_id and status = 'pending';
  update games set status = 'lobby' where id = me.game_id;
end $$;

create or replace function remove_player(p_token text, p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare me players;
begin
  me := _me(p_token);
  if not me.is_admin then raise exception 'Nur der Spielleiter darf das.'; end if;
  if (select status from games where id = me.game_id) = 'running' then raise exception 'Erst nach der Runde möglich.'; end if;
  delete from players where id = p_id and game_id = me.game_id and id <> me.id;
end $$;

create or replace function claim_kill(p_token text) returns void
language plpgsql security definer set search_path = public as $$
declare me players; g games; m missions;
begin
  me := _me(p_token);
  select * into g from games where id = me.game_id;
  if g.status <> 'running' or not me.alive then raise exception 'Gerade nicht möglich.'; end if;
  select * into m from missions where player_id = me.id and round = g.round;
  if not found then raise exception 'Du hast keinen Auftrag.'; end if;
  if exists (select 1 from kills where killer_id = me.id and victim_id = m.target_id and round = g.round and status = 'pending') then return; end if;
  insert into kills(game_id, round, killer_id, victim_id, item) values (g.id, g.round, me.id, m.target_id, m.item);
end $$;

-- Opfer bestätigt oder widerspricht. Bei Ja übernimmt der Mörder den Auftrag des Opfers.
create or replace function answer_claim(p_token text, p_yes boolean) returns void
language plpgsql security definer set search_path = public as $$
declare me players; g games; k kills; mine missions; killer players;
begin
  me := _me(p_token);
  select * into g from games where id = me.game_id for update;
  select * into k from kills where victim_id = me.id and round = g.round and status = 'pending' and game_id = g.id limit 1;
  if not found then return; end if;
  if not p_yes then update kills set status = 'rejected' where id = k.id; return; end if;
  select * into killer from players where id = k.killer_id;
  select * into mine from missions where player_id = me.id and round = g.round;
  if not killer.alive or mine.player_id is null then update kills set status = 'void' where id = k.id; return; end if;
  if mine.target_id = killer.id then
    delete from missions where player_id = killer.id;
    update games set status = 'over', winner = killer.id where id = g.id;
  else
    update missions set target_id = mine.target_id, item = mine.item where player_id = killer.id;
  end if;
  delete from missions where player_id = me.id;
  update players set alive = false where id = me.id;
  update kills set status = 'confirmed', created_at = now() where id = k.id;
  update kills set status = 'void' where killer_id = me.id and round = g.round and status = 'pending';
end $$;

-- Nur die Funktionen sind öffentlich aufrufbar, nicht die Hilfsfunktion
revoke execute on function _me(text) from public, anon, authenticated;
grant execute on function create_game(text,text), join_game(text,text), game_info(text), get_state(text),
  add_item(text,text), delete_item(text,uuid), rename_me(text,text), draw(text), to_lobby(text),
  remove_player(text,uuid), claim_kill(text), answer_claim(text,boolean) to anon, authenticated;
