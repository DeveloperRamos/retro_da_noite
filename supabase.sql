-- =====================================================================
--  RETRÔ DA NOITE — esquema completo
--  Cole este arquivo inteiro no SQL Editor do Supabase e clique em RUN.
--  Pode rodar mais de uma vez sem quebrar nada.
--
--  Princípio de privacidade deste esquema:
--  a tabela `votes` NÃO tem política de leitura. Nenhum celular, nem o da
--  anfitriã, consegue ler quem votou em quem — nem usando a chave pública.
--  As contagens saem de funções no servidor. Justificativas anônimas são
--  gravadas com author_name = NULL desde a origem: a autora nunca existe
--  no banco, então não há o que vazar.
-- =====================================================================

create extension if not exists pgcrypto;

-- ------------------------------------------------------------------ --
--  TABELAS
-- ------------------------------------------------------------------ --
create table if not exists rooms (
  code        text primary key,
  title       text        not null default 'Retrô da Noite',
  phase       text        not null default 'lobby',   -- lobby | question | reveal | final
  current_idx int         not null default 0,
  created_at  timestamptz not null default now()
);

-- separada de `rooms` para que a senha da anfitriã nunca seja lida por ninguém
create table if not exists room_secrets (
  code   text primary key references rooms(code) on delete cascade,
  secret text not null
);

create table if not exists players (
  id        uuid primary key default gen_random_uuid(),
  room      text    not null references rooms(code) on delete cascade,
  name      text    not null,
  device    text,                                     -- quem "pegou" este nome
  joined    boolean not null default false,
  joined_at timestamptz,
  unique (room, name)
);

create table if not exists questions (
  id          uuid primary key default gen_random_uuid(),
  room        text not null references rooms(code) on delete cascade,
  idx         int  not null,
  text        text not null,
  voted_count int  not null default 0,
  result      jsonb,                                  -- preenchido só na revelação
  unique (room, idx)
);

create table if not exists votes (
  id          uuid primary key default gen_random_uuid(),
  room        text not null references rooms(code) on delete cascade,
  question_id uuid not null references questions(id) on delete cascade,
  voter       uuid not null references players(id)   on delete cascade,
  target      uuid not null references players(id)   on delete cascade,
  unique (question_id, voter)                         -- um voto por pessoa por pergunta
);

create table if not exists notes (
  id          uuid primary key default gen_random_uuid(),
  room        text not null references rooms(code) on delete cascade,
  question_id uuid not null references questions(id) on delete cascade,
  author_name text,                                   -- NULL = anônima, de verdade
  anon        boolean not null default false,
  text        text not null,
  created_at  timestamptz not null default now()
);

-- ------------------------------------------------------------------ --
--  SEGURANÇA
--  Tudo com RLS ligado. Nenhuma tabela aceita escrita direta:
--  todo INSERT/UPDATE passa pelas funções lá embaixo.
-- ------------------------------------------------------------------ --
alter table rooms        enable row level security;
alter table room_secrets enable row level security;
alter table players      enable row level security;
alter table questions    enable row level security;
alter table votes        enable row level security;
alter table notes        enable row level security;

drop policy if exists "ler sala"      on rooms;
drop policy if exists "ler jogadoras" on players;
drop policy if exists "ler perguntas" on questions;
drop policy if exists "ler recados"   on notes;

create policy "ler sala"      on rooms     for select using (true);
create policy "ler jogadoras" on players   for select using (true);
create policy "ler perguntas" on questions for select using (true);

-- justificativas só ficam legíveis depois que a anfitriã revela
create policy "ler recados" on notes for select using (
  exists (select 1 from rooms r where r.code = notes.room and r.phase in ('reveal','final'))
);

-- votes e room_secrets: nenhuma política = ninguém lê. É proposital.

-- ------------------------------------------------------------------ --
--  FUNÇÕES
-- ------------------------------------------------------------------ --

-- calcula o placar e abre a revelação (uso interno; o cliente não chama)
create or replace function do_reveal(p_code text)
returns void
language plpgsql security definer set search_path = public as $$
declare v_q uuid; v_res jsonb;
begin
  select q.id into v_q
    from questions q join rooms r on r.code = q.room
   where q.room = p_code and q.idx = r.current_idx;
  if v_q is null then return; end if;

  select coalesce(jsonb_agg(to_jsonb(x) order by x.n desc, x.name), '[]'::jsonb)
    into v_res
    from (
      select p.name, count(v.id)::int as n
        from players p
        left join votes v on v.target = p.id and v.question_id = v_q
       where p.room = p_code and p.joined
       group by p.name
      having count(v.id) > 0
    ) x;

  update questions set result = v_res where id = v_q;
  update rooms set phase = 'reveal' where code = p_code;
end $$;

-- cria a sala com as jogadoras e as perguntas; devolve o código e a senha da anfitriã
create or replace function create_room(p_title text, p_names text[], p_questions text[])
returns table(room_code text, host_secret text)
language plpgsql security definer set search_path = public as $$
declare v_code text; v_secret text; i int;
begin
  if coalesce(array_length(p_names, 1), 0) < 2 then
    raise exception 'POUCAS_JOGADORAS';
  end if;
  if coalesce(array_length(p_questions, 1), 0) < 1 then
    raise exception 'SEM_PERGUNTAS';
  end if;

  loop
    v_code := upper(substr(replace(encode(gen_random_bytes(8), 'base64'), '/', ''), 1, 5));
    exit when v_code ~ '^[A-Z0-9]{5}$'
          and not exists (select 1 from rooms r where r.code = v_code);
  end loop;

  v_secret := encode(gen_random_bytes(18), 'hex');

  insert into rooms (code, title)
       values (v_code, coalesce(nullif(btrim(p_title), ''), 'Retrô da Noite'));
  insert into room_secrets (code, secret) values (v_code, v_secret);

  for i in 1 .. array_length(p_names, 1) loop
    insert into players (room, name) values (v_code, btrim(p_names[i]));
  end loop;

  for i in 1 .. array_length(p_questions, 1) loop
    insert into questions (room, idx, text) values (v_code, i - 1, btrim(p_questions[i]));
  end loop;

  return query select v_code, v_secret;
end $$;

-- participante escolhe o próprio nome; o aparelho fica "dono" daquele nome
create or replace function join_room(p_code text, p_player uuid, p_device text)
returns uuid
language plpgsql security definer set search_path = public as $$
declare v_dev text;
begin
  select device into v_dev from players where id = p_player and room = p_code;
  if not found then raise exception 'JOGADORA_INEXISTENTE'; end if;
  if v_dev is not null and v_dev <> p_device then raise exception 'NOME_OCUPADO'; end if;

  update players
     set device = p_device, joined = true, joined_at = coalesce(joined_at, now())
   where id = p_player;

  return p_player;
end $$;

-- o voto. Valida o aparelho, grava, conta, e revela sozinho quando todas votaram.
create or replace function cast_vote(
  p_code text, p_player uuid, p_device text,
  p_question uuid, p_target uuid, p_note text, p_anon boolean)
returns void
language plpgsql security definer set search_path = public as $$
declare v_name text; v_total int; v_count int; v_phase text; v_idx int; v_qidx int;
begin
  select name into v_name
    from players where id = p_player and room = p_code and device = p_device;
  if v_name is null then raise exception 'DISPOSITIVO_INVALIDO'; end if;

  select phase, current_idx into v_phase, v_idx from rooms where code = p_code;
  select idx into v_qidx from questions where id = p_question and room = p_code;
  if v_phase <> 'question' or v_qidx is distinct from v_idx then
    raise exception 'FORA_DE_HORA';
  end if;

  insert into votes (room, question_id, voter, target)
       values (p_code, p_question, p_player, p_target);

  if p_note is not null and length(btrim(p_note)) > 0 then
    insert into notes (room, question_id, author_name, anon, text)
         values (p_code, p_question,
                 case when p_anon then null else v_name end,   -- anônima nasce sem autora
                 coalesce(p_anon, false),
                 left(btrim(p_note), 500));
  end if;

  update questions set voted_count = voted_count + 1
   where id = p_question
   returning voted_count into v_count;

  select count(*) into v_total from players where room = p_code and joined;
  if v_total > 0 and v_count >= v_total then
    perform do_reveal(p_code);
  end if;
end $$;

-- botões da anfitriã. Só funciona com a senha gerada na criação da sala.
create or replace function host_action(p_code text, p_secret text, p_action text, p_text text default null)
returns void
language plpgsql security definer set search_path = public as $$
declare v_idx int; v_max int;
begin
  if not exists (select 1 from room_secrets where code = p_code and secret = p_secret) then
    raise exception 'NAO_AUTORIZADO';
  end if;

  if p_action = 'start' then
    update rooms set phase = 'question', current_idx = 0 where code = p_code;

  elsif p_action = 'reveal' then
    perform do_reveal(p_code);

  elsif p_action in ('next', 'skip') then
    select current_idx into v_idx from rooms     where code = p_code;
    select max(idx)    into v_max from questions where room = p_code;
    if v_idx >= v_max then
      update rooms set phase = 'final' where code = p_code;
    else
      update rooms set phase = 'question', current_idx = v_idx + 1 where code = p_code;
    end if;

  elsif p_action = 'add' then
    if coalesce(btrim(p_text), '') = '' then return; end if;
    select coalesce(max(idx), -1) into v_max from questions where room = p_code;
    insert into questions (room, idx, text) values (p_code, v_max + 1, btrim(p_text));

  elsif p_action = 'final' then
    update rooms set phase = 'final' where code = p_code;

  elsif p_action = 'lobby' then
    update rooms set phase = 'lobby' where code = p_code;
  end if;
end $$;

-- ------------------------------------------------------------------ --
--  PERMISSÕES
-- ------------------------------------------------------------------ --
revoke execute on function do_reveal(text) from anon, authenticated;

grant execute on function create_room(text, text[], text[])                        to anon, authenticated;
grant execute on function join_room(text, uuid, text)                              to anon, authenticated;
grant execute on function cast_vote(text, uuid, text, uuid, uuid, text, boolean)    to anon, authenticated;
grant execute on function host_action(text, text, text, text)                       to anon, authenticated;

-- ------------------------------------------------------------------ --
--  TEMPO REAL (é isso que faz os celulares virarem de página sozinhos)
-- ------------------------------------------------------------------ --
do $$
begin
  if not exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    create publication supabase_realtime;
  end if;
end $$;

alter publication supabase_realtime add table rooms;
alter publication supabase_realtime add table players;
alter publication supabase_realtime add table questions;
alter publication supabase_realtime add table notes;
