-- =====================================================================
--  RETRÔ DA NOITE — esquema completo
--  Cole este arquivo inteiro no SQL Editor do Supabase e clique em RUN.
--  Pode rodar mais de uma vez sem quebrar nada.
--
--  Princípio de privacidade deste esquema:
--  nenhuma tabela pode ser lida ou escrita direto pela internet. A página
--  só conversa com as funções lá embaixo, e a única que devolve dados
--  (room_state) exige o código da sala e nunca conta quem votou em quem.
--  Recados anônimos são gravados com author_name = NULL.
--  As selfies ficam no bucket `retro-da-noite`, com nome sorteado: só quem
--  está na sala recebe o endereço, e ninguém consegue listar os arquivos.
--  Atenção: quem tem acesso ao painel do Supabase consegue abrir a tabela
--  `votes`. Isso vale para qualquer banco de dados.
-- =====================================================================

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
  author_name text,                                   -- NULL = anônima
  anon        boolean not null default false,
  text        text not null,
  created_at  timestamptz not null default now()
);

-- novidades desta versão (pode rodar por cima da anterior, nada se perde)
alter table rooms   add column if not exists reacts jsonb   not null default '{}';  -- gritos mandados para a TV
alter table players add column if not exists slot   int     not null default 0;     -- qual docinho a pessoa é
alter table players add column if not exists photo  text;                           -- caminho da selfie no Storage
alter table notes   add column if not exists fav    boolean not null default false; -- recado favorito

-- salas criadas antes desta versão: cada pessoa ganha um docinho diferente
update players p set slot = x.n
  from (select id, row_number() over (partition by room order by name) - 1 as n,
               max(slot) over (partition by room) as maior from players) x
 where x.id = p.id and x.maior = 0;

-- ------------------------------------------------------------------ --
--  SEGURANÇA
--  RLS ligado e nenhuma política: ninguém lê nem escreve direto.
-- ------------------------------------------------------------------ --
alter table rooms        enable row level security;
alter table room_secrets enable row level security;
alter table players      enable row level security;
alter table questions    enable row level security;
alter table votes        enable row level security;
alter table notes        enable row level security;

-- políticas de uma versão anterior deste arquivo
drop policy if exists "ler sala"      on rooms;
drop policy if exists "ler jogadoras" on players;
drop policy if exists "ler perguntas" on questions;
drop policy if exists "ler recados"   on notes;

revoke all on rooms, room_secrets, players, questions, votes, notes from anon, authenticated;

-- ------------------------------------------------------------------ --
--  FUNÇÕES
-- ------------------------------------------------------------------ --

-- calcula o placar e abre a revelação (uso interno; o cliente não chama)
create or replace function do_reveal(p_code text)
returns void
language plpgsql security definer set search_path = public as $$
declare v_q uuid; v_res jsonb;
begin
  -- trava a sala: nenhum voto entra no meio da contagem
  perform 1 from rooms where code = p_code for update;

  select q.id into v_q
    from questions q join rooms r on r.code = q.room
   where q.room = p_code and q.idx = r.current_idx and r.phase = 'question';
  if v_q is null then return; end if;

  select coalesce(jsonb_agg(to_jsonb(x) order by x.n desc, x.name), '[]'::jsonb)
    into v_res
    from (
      select p.name, count(v.id)::int as n
        from players p
        join votes v on v.target = p.id and v.question_id = v_q
       where p.room = p_code
       group by p.name
    ) x;

  update questions set result = v_res where id = v_q;
  update rooms set phase = 'reveal' where code = p_code;
end $$;

-- cria a sala com as jogadoras e as perguntas; devolve o código e a senha da anfitriã
create or replace function create_room(p_title text, p_names text[], p_questions text[])
returns table(room_code text, host_secret text)
language plpgsql security definer set search_path = public as $$
declare
  c_letras constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';  -- sem I, O, 0 e 1
  v_code text; v_secret text; v_bytes bytea; i int;
begin
  if coalesce(array_length(p_names, 1), 0) < 2 then
    raise exception 'POUCAS_JOGADORAS';
  end if;
  if coalesce(array_length(p_questions, 1), 0) < 1 then
    raise exception 'SEM_PERGUNTAS';
  end if;
  if array_length(p_names, 1) > 40 or array_length(p_questions, 1) > 60 then
    raise exception 'LISTA_GRANDE_DEMAIS';
  end if;

  loop
    v_bytes := uuid_send(gen_random_uuid());
    v_code := '';
    for i in 0 .. 4 loop
      v_code := v_code || substr(c_letras, (get_byte(v_bytes, i) % 32) + 1, 1);
    end loop;
    exit when not exists (select 1 from rooms r where r.code = v_code);
  end loop;

  v_secret := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');

  insert into rooms (code, title)
       values (v_code, left(coalesce(nullif(btrim(p_title), ''), 'Retrô da Noite'), 80));
  insert into room_secrets (code, secret) values (v_code, v_secret);

  for i in 1 .. array_length(p_names, 1) loop
    insert into players (room, name, slot) values (v_code, left(btrim(p_names[i]), 40), i - 1);
  end loop;

  for i in 1 .. array_length(p_questions, 1) loop
    insert into questions (room, idx, text) values (v_code, i - 1, left(btrim(p_questions[i]), 200));
  end loop;

  return query select v_code, v_secret;
end $$;

-- tudo o que as telas precisam saber, numa chamada só.
-- placar e recados só aparecem depois da revelação, e os recados vão só
-- para a TV: os celulares das participantes (p_player) nem recebem.
create or replace function room_state(p_code text, p_player uuid default null, p_device text default null)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r rooms; v_q questions; v_me boolean; v_open boolean;
begin
  select * into r from rooms where code = p_code;
  if not found then return null; end if;
  select * into v_q from questions where room = p_code and idx = r.current_idx;
  v_me := exists (select 1 from players
                   where id = p_player and room = p_code and device = p_device);
  v_open := r.phase in ('reveal', 'final');

  return jsonb_build_object(
    'code',  r.code,
    'title', r.title,
    'phase', r.phase,
    'idx',   r.current_idx,
    'total', (select count(*) from questions where room = p_code),
    'players', (select coalesce(jsonb_agg(jsonb_build_object(
                  'id', p.id, 'name', p.name, 'joined', p.joined,
                  'slot', p.slot, 'photo', p.photo) order by p.name), '[]'::jsonb)
                  from players p where p.room = p_code),
    'question', jsonb_build_object('id', v_q.id, 'text', v_q.text, 'voted', v_q.voted_count),
    'result', case when v_open then v_q.result end,
    'reacts', r.reacts,
    'notes', case when v_open and p_player is null then (
        select coalesce(jsonb_agg(jsonb_build_object(
                 'id', n.id, 'author', n.author_name, 'anon', n.anon, 'text', n.text,
                 'fav', n.fav, 'q', q.text) order by n.id), '[]'::jsonb)
          from notes n join questions q on q.id = n.question_id
         where n.room = p_code and q.result is not null
           and (r.phase = 'final' or n.question_id = v_q.id)) end,
    'retro', case when r.phase = 'final' then (
        select coalesce(jsonb_agg(jsonb_build_object(
                 'text', q.text, 'result', q.result) order by q.idx), '[]'::jsonb)
          from questions q where q.room = p_code and q.result is not null) end,
    'me', v_me,
    'my_vote', v_me and exists (select 1 from votes
                                 where question_id = v_q.id and voter = p_player)
  );
end $$;

-- participante escolhe o próprio nome; o aparelho fica "dono" daquele nome
create or replace function join_room(p_code text, p_player uuid, p_device text)
returns uuid
language plpgsql security definer set search_path = public as $$
declare v_dev text; v_phase text;
begin
  if coalesce(length(p_device), 0) < 16 then raise exception 'DISPOSITIVO_INVALIDO'; end if;
  select phase into v_phase from rooms where code = p_code for update;

  select device into v_dev from players where id = p_player and room = p_code;
  if not found then raise exception 'JOGADORA_INEXISTENTE'; end if;
  if v_dev is not null and v_dev <> p_device then raise exception 'NOME_OCUPADO'; end if;

  -- um aparelho, um nome. No lobby dá para trocar; depois, não.
  if exists (select 1 from players where room = p_code and device = p_device and id <> p_player) then
    if v_phase <> 'lobby' then raise exception 'JA_ENTROU'; end if;
    update players set device = null, joined = false, photo = null
     where room = p_code and device = p_device and id <> p_player;
  end if;

  update players
     set device = p_device, joined = true, joined_at = coalesce(joined_at, now())
   where id = p_player;

  return p_player;
end $$;

-- guarda (ou apaga, com null) a selfie de quem já entrou
create or replace function set_photo(p_code text, p_player uuid, p_device text, p_photo text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_photo is not null and p_photo !~ '^[A-Z0-9]{5}/[0-9a-f]{32}\.jpg$' then
    raise exception 'FOTO_INVALIDA';
  end if;
  update players set photo = p_photo
   where id = p_player and room = p_code and device = p_device;
  if not found then raise exception 'DISPOSITIVO_INVALIDO'; end if;
end $$;

-- gritos dos celulares na TV: guarda só a contagem, nunca quem mandou
create or replace function react(p_code text, p_player uuid, p_device text, p_kind text, p_n int)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_kind is null or p_kind not in ('kkk', 'eita', 'amei', 'mentira', 'vota', 'comeca') then return; end if;
  if not exists (select 1 from players where id = p_player and room = p_code and device = p_device) then
    raise exception 'DISPOSITIVO_INVALIDO';
  end if;
  update rooms
     set reacts = jsonb_set(reacts, array[p_kind], to_jsonb(
                    coalesce((reacts->>p_kind)::int, 0) + least(greatest(coalesce(p_n, 1), 1), 10)))
   where code = p_code;
end $$;

-- o voto. Valida o aparelho, grava, conta, e revela sozinho quando todas votaram.
create or replace function cast_vote(
  p_code text, p_player uuid, p_device text,
  p_question uuid, p_target uuid, p_note text, p_anon boolean)
returns void
language plpgsql security definer set search_path = public as $$
declare v_name text; v_total int; v_count int; v_phase text; v_idx int; v_qidx int;
begin
  select phase, current_idx into v_phase, v_idx from rooms where code = p_code for update;

  select name into v_name
    from players where id = p_player and room = p_code and device = p_device;
  if v_name is null then raise exception 'DISPOSITIVO_INVALIDO'; end if;

  select idx into v_qidx from questions where id = p_question and room = p_code;
  if v_phase is distinct from 'question' or v_qidx is distinct from v_idx then
    raise exception 'FORA_DE_HORA';
  end if;
  if not exists (select 1 from players where id = p_target and room = p_code) then
    raise exception 'JOGADORA_INEXISTENTE';
  end if;

  insert into votes (room, question_id, voter, target)
       values (p_code, p_question, p_player, p_target)
  on conflict (question_id, voter) do nothing;
  if not found then return; end if;                   -- reenvio do mesmo voto: ignora

  if p_note is not null and length(btrim(p_note)) > 0 then
    insert into notes (room, question_id, author_name, anon, text)
         values (p_code, p_question,
                 case when coalesce(p_anon, false) then null else v_name end,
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
  perform 1 from rooms where code = p_code for update;

  if p_action = 'start' then
    update rooms set phase = 'question', current_idx = 0 where code = p_code and phase = 'lobby';

  elsif p_action = 'reveal' then
    perform do_reveal(p_code);

  elsif p_action in ('next', 'skip') then
    -- 'next' só vale na revelação e 'skip' só na votação: toque duplo ou
    -- último voto chegando junto não faz perder um resultado
    select current_idx into v_idx from rooms
     where code = p_code and phase = case p_action when 'next' then 'reveal' else 'question' end;
    if not found then return; end if;
    select max(idx)    into v_max from questions where room = p_code;
    if v_idx >= v_max then
      update rooms set phase = 'final' where code = p_code;
    else
      update rooms set phase = 'question', current_idx = v_idx + 1 where code = p_code;
    end if;

  elsif p_action = 'add' then
    if coalesce(btrim(p_text), '') = '' then return; end if;
    -- no lobby vai para o fim da fila; com o jogo rolando, é a próxima
    select coalesce(max(idx), -1) into v_max from questions where room = p_code;
    select case when phase = 'lobby' then v_max else current_idx end into v_idx from rooms where code = p_code;
    -- abre espaço em dois passos, para duas perguntas nunca ocuparem o mesmo lugar
    update questions set idx = -(idx + 1) where room = p_code and idx > v_idx;
    update questions set idx = -idx       where room = p_code and idx < 0;
    insert into questions (room, idx, text) values (p_code, v_idx + 1, left(btrim(p_text), 200));

  elsif p_action = 'player' then                      -- chegou alguém que não estava na lista
    if coalesce(btrim(p_text), '') = '' then return; end if;
    if exists (select 1 from players where room = p_code and lower(name) = lower(left(btrim(p_text), 40))) then
      raise exception 'NOME_REPETIDO';
    end if;
    if (select count(*) from players where room = p_code) >= 40 then
      raise exception 'LISTA_GRANDE_DEMAIS';
    end if;
    insert into players (room, name, slot)
    select p_code, left(btrim(p_text), 40), max(slot) + 1 from players where room = p_code;

  elsif p_action = 'fav' then                         -- marca ou desmarca um recado favorito
    update notes set fav = not fav where room = p_code and id = p_text::uuid;

  elsif p_action = 'free' then                        -- libera um nome preso em outro aparelho
    update players set device = null, joined = false, photo = null
     where room = p_code and lower(name) = lower(btrim(p_text));
    if not found then raise exception 'JOGADORA_INEXISTENTE'; end if;

  elsif p_action = 'final' then
    update rooms set phase = 'final' where code = p_code;
  end if;
end $$;

-- ------------------------------------------------------------------ --
--  SELFIES (Supabase Storage)
--  Prepara o bucket `retro-da-noite`: abre por link, só JPG, até 256 KB.
--  O bucket inteiro nunca passa de 50 MB, somando todas as festas (uma
--  festa normal usa menos de 2 MB). Se um dia encher, o jogo continua sem
--  selfies novas até você apagar as antigas em Storage > retro-da-noite.
-- ------------------------------------------------------------------ --
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
     values ('retro-da-noite', 'retro-da-noite', true, 262144, array['image/jpeg'])
on conflict (id) do update
     set public = excluded.public, file_size_limit = excluded.file_size_limit,
         allowed_mime_types = excluded.allowed_mime_types;

-- só aceita foto de uma sala que existe e não acabou, até 5 por pessoa da
-- lista, e enquanto couber no limite de 50 MB
create or replace function can_upload(p_path text)
returns boolean
language plpgsql stable security definer set search_path = public as $$
declare v_code text := split_part(p_path, '/', 1);
begin
  return p_path ~ '^[A-Z0-9]{5}/[0-9a-f]{32}\.jpg$'
     and exists (select 1 from rooms where code = v_code and phase <> 'final')
     and (select count(*) from storage.objects
           where bucket_id = 'retro-da-noite' and name like v_code || '/%')
         < 5 * (select count(*) from players where room = v_code)
     and (select coalesce(sum(coalesce((metadata->>'size')::bigint, 262144)), 0) from storage.objects
           where bucket_id = 'retro-da-noite')
         <= 52428800 - 262144;
end $$;

drop policy if exists "enviar selfie da retro" on storage.objects;
create policy "enviar selfie da retro" on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'retro-da-noite' and public.can_upload(name));

-- ------------------------------------------------------------------ --
--  PERMISSÕES
-- ------------------------------------------------------------------ --
revoke execute on function do_reveal(text) from public, anon, authenticated;

grant execute on function create_room(text, text[], text[])                        to anon, authenticated;
grant execute on function room_state(text, uuid, text)                             to anon, authenticated;
grant execute on function join_room(text, uuid, text)                              to anon, authenticated;
grant execute on function cast_vote(text, uuid, text, uuid, uuid, text, boolean)   to anon, authenticated;
grant execute on function host_action(text, text, text, text)                      to anon, authenticated;

grant execute on function set_photo(text, uuid, text, text)                        to anon, authenticated;
grant execute on function react(text, uuid, text, text, int)                       to anon, authenticated;
grant execute on function can_upload(text)                                         to anon, authenticated;

-- avisa a API do Supabase que há funções novas
notify pgrst, 'reload schema';
