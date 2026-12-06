-- Racha Criativo: banco de dados no Supabase.
-- Cole TUDO no Supabase > SQL Editor > New query > Run. Pode rodar de novo sem problema.

create extension if not exists pgcrypto;

-- ---------- tabelas ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users on delete cascade,
  name text not null check (char_length(name) between 1 and 40),
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  is_admin boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.lists (
  id uuid primary key default gen_random_uuid(),
  title text not null default 'Racha Criativo' check (char_length(title) between 1 and 60),
  game_date date not null,
  start_time text not null default '16:00',
  end_time text not null default '19:00',
  spots int not null default 18 check (spots between 1 and 100),
  price numeric(8, 2) not null default 0,
  pix_key text not null default '',
  pix_name text not null default '',
  opens_at timestamptz,
  created_by uuid references auth.users on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);

create table if not exists public.entries (
  id uuid primary key default gen_random_uuid(),
  list_id uuid not null references public.lists on delete cascade,
  user_id uuid not null references auth.users on delete cascade,
  name text not null check (char_length(name) between 1 and 40),
  kind text not null default 'membro' check (kind in ('membro', 'convidado')),
  invited_by text,
  paid text not null default 'no' check (paid in ('no', 'informed', 'confirmed')),
  -- hora do servidor, com microssegundos: é isso que define a ordem da lista
  created_at timestamptz not null default clock_timestamp()
);
create unique index if not exists entries_one_member on public.entries (list_id, user_id) where kind = 'membro';
create unique index if not exists entries_unique_name on public.entries (list_id, lower(name));
create index if not exists entries_order on public.entries (list_id, created_at);

-- ---------- quem é quem ----------
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from profiles where id = auth.uid()), false)
$$;

create or replace function public.is_approved() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select status = 'approved' or is_admin from profiles where id = auth.uid()), false)
$$;

-- conta nova -> perfil "aguardando aprovação"
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles (id, name)
  values (new.id, left(coalesce(nullif(trim(new.raw_user_meta_data ->> 'name'), ''), split_part(new.email, '@', 1)), 40))
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- regras de acesso (RLS) ----------
alter table public.profiles enable row level security;
alter table public.lists enable row level security;
alter table public.entries enable row level security;

drop policy if exists "perfil: ver" on public.profiles;
drop policy if exists "perfil: admin altera" on public.profiles;
drop policy if exists "perfil: admin apaga" on public.profiles;
create policy "perfil: ver" on public.profiles for select to authenticated using (id = auth.uid() or public.is_admin());
create policy "perfil: admin altera" on public.profiles for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "perfil: admin apaga" on public.profiles for delete to authenticated using (public.is_admin());

drop policy if exists "lista: ver" on public.lists;
drop policy if exists "lista: admin cria" on public.lists;
drop policy if exists "lista: admin altera" on public.lists;
drop policy if exists "lista: admin apaga" on public.lists;
create policy "lista: ver" on public.lists for select to authenticated using (public.is_approved());
create policy "lista: admin cria" on public.lists for insert to authenticated with check (public.is_admin());
create policy "lista: admin altera" on public.lists for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "lista: admin apaga" on public.lists for delete to authenticated using (public.is_admin());

-- inscrições: entrar só pelas funções abaixo (que conferem aprovação e horário)
drop policy if exists "inscricao: ver" on public.entries;
drop policy if exists "inscricao: admin altera" on public.entries;
drop policy if exists "inscricao: sair" on public.entries;
create policy "inscricao: ver" on public.entries for select to authenticated using (public.is_approved());
create policy "inscricao: admin altera" on public.entries for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "inscricao: sair" on public.entries for delete to authenticated using (user_id = auth.uid() or public.is_admin());

-- ---------- ações ----------
create or replace function public._check_can_join(p_list uuid) returns public.profiles
language plpgsql security definer set search_path = public as $$
declare p profiles; l lists;
begin
  select * into p from profiles where id = auth.uid();
  if p.id is null or (p.status <> 'approved' and not p.is_admin) then
    raise exception 'Seu acesso ainda não foi aprovado.';
  end if;
  select * into l from lists where id = p_list;
  if l.id is null then raise exception 'Lista não encontrada.'; end if;
  if l.game_date < (now() at time zone 'America/Sao_Paulo')::date then raise exception 'Esse jogo já passou.'; end if;
  if l.opens_at is not null and now() < l.opens_at then raise exception 'A lista ainda não abriu.'; end if;
  return p;
end $$;

create or replace function public.join_list(p_list uuid) returns public.entries
language plpgsql security definer set search_path = public as $$
declare p profiles; e entries;
begin
  p := _check_can_join(p_list);
  begin
    insert into entries (list_id, user_id, name, kind) values (p_list, auth.uid(), p.name, 'membro') returning * into e;
  exception when unique_violation then
    raise exception 'Você já está na lista, ou já tem alguém com o nome "%" nela.', p.name;
  end;
  return e;
end $$;

create or replace function public.add_guest(p_list uuid, p_name text) returns public.entries
language plpgsql security definer set search_path = public as $$
declare p profiles; e entries; n text := left(trim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g')), 40);
begin
  p := _check_can_join(p_list);
  if n = '' then raise exception 'Escreva o nome do convidado.'; end if;
  if not exists (select 1 from entries where list_id = p_list and user_id = auth.uid() and kind = 'membro') then
    raise exception 'Entre na lista antes de levar convidado.';
  end if;
  begin
    insert into entries (list_id, user_id, name, kind, invited_by) values (p_list, auth.uid(), n, 'convidado', p.name) returning * into e;
  exception when unique_violation then
    raise exception 'Já tem alguém chamado "%" nessa lista.', n;
  end;
  return e;
end $$;

create or replace function public.mark_paid(p_entry uuid) returns void
language sql security definer set search_path = public as $$
  update entries set paid = 'informed' where id = p_entry and user_id = auth.uid() and paid = 'no';
$$;

revoke all on function public._check_can_join(uuid) from public, anon, authenticated;
revoke all on function public.join_list(uuid) from public, anon;
revoke all on function public.add_guest(uuid, text) from public, anon;
revoke all on function public.mark_paid(uuid) from public, anon;
grant execute on function public.join_list(uuid) to authenticated;
grant execute on function public.add_guest(uuid, text) to authenticated;
grant execute on function public.mark_paid(uuid) to authenticated;

-- ---------- tempo real ----------
do $$
begin
  begin alter publication supabase_realtime add table public.lists; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.entries; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.profiles; exception when duplicate_object then null; end;
end $$;

-- ---------- primeiro admin ----------
-- Depois de criar seu usuário em Authentication > Users, rode a linha abaixo
-- trocando SEU-EMAIL e SEU NOME:
-- update public.profiles set is_admin = true, status = 'approved', name = 'SEU NOME'
--   where id = (select id from auth.users where email = 'SEU-EMAIL');

-- =====================================================================
-- Parte 2 (novembro/2026): admin reseta senha e adiciona gente na mão.
-- =====================================================================

-- "avulso" = alguém que o organizador colocou na lista sem conta. Conta como membro.
alter table public.entries drop constraint if exists entries_kind_check;
alter table public.entries add constraint entries_kind_check check (kind in ('membro', 'convidado', 'avulso'));

create or replace function public.admin_add_entry(p_list uuid, p_name text) returns public.entries
language plpgsql security definer set search_path = public as $$
declare e entries; l lists; n text := left(trim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g')), 40);
begin
  if not is_admin() then raise exception 'Só organizadores podem fazer isso.'; end if;
  if n = '' then raise exception 'Escreva o nome da pessoa.'; end if;
  select * into l from lists where id = p_list;
  if l.id is null then raise exception 'Lista não encontrada.'; end if;
  begin
    insert into entries (list_id, user_id, name, kind, invited_by)
    values (p_list, auth.uid(), n, 'avulso', (select name from profiles where id = auth.uid()))
    returning * into e;
  exception when unique_violation then
    raise exception 'Já tem alguém chamado "%" nessa lista.', n;
  end;
  return e;
end $$;

-- Gera uma senha temporária (ex.: volei4821) para quem esqueceu a senha.
create or replace function public.admin_reset_password(p_user uuid) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare pw text := 'volei' || lpad((floor(random() * 10000))::int::text, 4, '0');
begin
  if not is_admin() then raise exception 'Só organizadores podem fazer isso.'; end if;
  if p_user = auth.uid() then raise exception 'Para trocar a sua senha, use Minha conta.'; end if;
  update auth.users set encrypted_password = extensions.crypt(pw, extensions.gen_salt('bf')), updated_at = now()
    where id = p_user;
  if not found then raise exception 'Pessoa não encontrada.'; end if;
  return pw;
end $$;

revoke all on function public.admin_add_entry(uuid, text) from public, anon;
revoke all on function public.admin_reset_password(uuid) from public, anon;
grant execute on function public.admin_add_entry(uuid, text) to authenticated;
grant execute on function public.admin_reset_password(uuid) to authenticated;

-- =====================================================================
-- Parte 3: levantadores e times do dia.
-- =====================================================================
alter table public.profiles add column if not exists is_setter boolean not null default false;
alter table public.entries add column if not exists is_setter boolean not null default false;
alter table public.lists add column if not exists teams jsonb;
alter table public.lists add column if not exists teams_at timestamptz;

-- quem já foi marcado como levantador entra na lista já marcado
create or replace function public.join_list(p_list uuid) returns public.entries
language plpgsql security definer set search_path = public as $$
declare p profiles; e entries;
begin
  p := _check_can_join(p_list);
  begin
    insert into entries (list_id, user_id, name, kind, is_setter)
    values (p_list, auth.uid(), p.name, 'membro', p.is_setter) returning * into e;
  exception when unique_violation then
    raise exception 'Você já está na lista, ou já tem alguém com o nome "%" nela.', p.name;
  end;
  return e;
end $$;

-- =====================================================================
-- Parte 4: tier dos jogadores (1 iniciante, 2 meia bomba, 3 os melhores).
-- Só organizadores leem e escrevem. key = 'u:<id da pessoa>' ou 'e:<id da inscrição>' (convidado/avulso).
-- =====================================================================
create table if not exists public.tiers (
  key text primary key,
  tier int not null check (tier between 1 and 3),
  updated_at timestamptz not null default now()
);
alter table public.tiers enable row level security;
drop policy if exists "tier: so admin" on public.tiers;
create policy "tier: so admin" on public.tiers for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- =====================================================================
-- Parte 5: votação dos melhores do dia e conquistas.
-- Categorias: mvp (melhor do dia), ataque, defesa, bloqueio.
-- Abre na hora do jogo, fecha no dia seguinte às 23:59 (horário de Brasília).
-- O placar só aparece depois que fecha (organizadores veem antes).
-- =====================================================================
create table if not exists public.votes (
  list_id uuid not null references public.lists on delete cascade,
  voter uuid not null references auth.users on delete cascade,
  category text not null default 'mvp' check (category in ('mvp', 'ataque', 'defesa', 'bloqueio')),
  entry_id uuid not null references public.entries on delete cascade,
  created_at timestamptz not null default now(),
  primary key (list_id, voter, category)
);
alter table public.votes enable row level security;
drop policy if exists "voto: ver o meu" on public.votes;
create policy "voto: ver o meu" on public.votes for select to authenticated using (voter = auth.uid() or public.is_admin());

create or replace function public._vote_closes(l public.lists) returns timestamptz
language sql stable as $$ select ((l.game_date + 1) + time '23:59:59') at time zone 'America/Sao_Paulo' $$;

create or replace function public.cast_vote(p_list uuid, p_entry uuid, p_category text) returns void
language plpgsql security definer set search_path = public as $$
declare l lists; e entries;
begin
  if p_category not in ('mvp', 'ataque', 'defesa', 'bloqueio') then raise exception 'Categoria inválida.'; end if;
  select * into l from lists where id = p_list;
  if l.id is null then raise exception 'Lista não encontrada.'; end if;
  if now() < ((l.game_date + l.start_time::time) at time zone 'America/Sao_Paulo') then raise exception 'A votação abre na hora do jogo.'; end if;
  if now() > _vote_closes(l) then raise exception 'A votação já fechou.'; end if;
  if not exists (select 1 from entries where list_id = p_list and user_id = auth.uid() and kind = 'membro') then
    raise exception 'Só quem estava na lista pode votar.';
  end if;
  select * into e from entries where id = p_entry and list_id = p_list;
  if e.id is null then raise exception 'Jogador não encontrado nessa lista.'; end if;
  if e.kind = 'membro' and e.user_id = auth.uid() then raise exception 'Não vale votar em você mesmo.'; end if;
  insert into votes (list_id, voter, category, entry_id) values (p_list, auth.uid(), p_category, p_entry)
  on conflict (list_id, voter, category) do update set entry_id = excluded.entry_id, created_at = now();
end $$;

-- placar por categoria; com a votação aberta, só o total de quem votou (organizadores veem tudo)
create or replace function public.vote_results(p_list uuid)
returns table (category text, entry_id uuid, votes bigint, total_voters bigint, closed boolean)
language plpgsql stable security definer set search_path = public as $$
declare l lists; is_closed boolean; total bigint;
begin
  if not is_approved() then raise exception 'Sem acesso.'; end if;
  select * into l from lists where id = p_list;
  if l.id is null then return; end if;
  is_closed := now() > _vote_closes(l);
  select count(distinct v.voter) into total from votes v where v.list_id = p_list;
  if is_closed or is_admin() then
    return query select v.category, v.entry_id, count(*)::bigint, total, is_closed
      from votes v where v.list_id = p_list group by v.category, v.entry_id order by 1, 3 desc;
    if found then return; end if;
  end if;
  return query select null::text, null::uuid, 0::bigint, total, is_closed;
end $$;

-- conquistas de quem está logado: categorias vencidas (empate conta) e jogos jogados
create or replace function public.my_achievements() returns jsonb
language sql stable security definer set search_path = public as $$
  with closed_lists as (select * from lists l where now() > _vote_closes(l)),
  counts as (select v.list_id, v.category, v.entry_id, count(*) c from votes v join closed_lists cl on cl.id = v.list_id group by 1, 2, 3),
  tops as (select list_id, category, max(c) m from counts group by 1, 2),
  winners as (select c.list_id, c.category, c.entry_id from counts c join tops t using (list_id, category) where c.c = t.m)
  select jsonb_build_object(
    'wins', coalesce((select jsonb_agg(jsonb_build_object('category', w.category, 'date', l.game_date, 'title', l.title) order by l.game_date desc)
      from winners w join entries e on e.id = w.entry_id join lists l on l.id = w.list_id
      where e.user_id = auth.uid() and e.kind = 'membro'), '[]'::jsonb),
    'games', (select count(*) from entries e join lists l on l.id = e.list_id
      where e.user_id = auth.uid() and e.kind = 'membro' and l.game_date < (now() at time zone 'America/Sao_Paulo')::date)
  )
$$;

revoke all on function public.cast_vote(uuid, uuid, text) from public, anon;
revoke all on function public.vote_results(uuid) from public, anon;
revoke all on function public.my_achievements() from public, anon;
grant execute on function public.cast_vote(uuid, uuid, text) to authenticated;
grant execute on function public.vote_results(uuid) to authenticated;
grant execute on function public.my_achievements() to authenticated;

-- =====================================================================
-- Parte 6: organizador coloca na lista alguém que já tem conta.
-- =====================================================================
create or replace function public.admin_add_member(p_list uuid, p_user uuid) returns public.entries
language plpgsql security definer set search_path = public as $$
declare p profiles; l lists; e entries;
begin
  if not is_admin() then raise exception 'Só organizadores podem fazer isso.'; end if;
  select * into l from lists where id = p_list;
  if l.id is null then raise exception 'Lista não encontrada.'; end if;
  select * into p from profiles where id = p_user;
  if p.id is null or p.status <> 'approved' then raise exception 'Essa pessoa não está aprovada.'; end if;
  begin
    insert into entries (list_id, user_id, name, kind, is_setter)
    values (p_list, p_user, p.name, 'membro', p.is_setter) returning * into e;
  exception when unique_violation then
    raise exception '% já está na lista (ou tem alguém com esse nome).', p.name;
  end;
  return e;
end $$;
revoke all on function public.admin_add_member(uuid, uuid) from public, anon;
grant execute on function public.admin_add_member(uuid, uuid) to authenticated;

-- =====================================================================
-- Parte 7: ranking (conquistas de todo mundo aprovado).
-- =====================================================================
create or replace function public.ranking()
returns table (user_id uuid, name text, games bigint, mvp bigint, ataque bigint, defesa bigint, bloqueio bigint)
language sql stable security definer set search_path = public as $$
  with closed_lists as (select * from lists l where now() > _vote_closes(l)),
  counts as (select v.list_id, v.category, v.entry_id, count(*) c from votes v join closed_lists cl on cl.id = v.list_id group by 1, 2, 3),
  tops as (select list_id, category, max(c) m from counts group by 1, 2),
  winners as (select c.list_id, c.category, c.entry_id from counts c join tops t using (list_id, category) where c.c = t.m),
  w as (select e.user_id, wn.category from winners wn join entries e on e.id = wn.entry_id where e.kind = 'membro'),
  g as (select e.user_id, count(*) games from entries e join lists l on l.id = e.list_id
        where e.kind = 'membro' and l.game_date < (now() at time zone 'America/Sao_Paulo')::date group by 1)
  select p.id, p.name, coalesce(g.games, 0),
    (select count(*) from w where w.user_id = p.id and w.category = 'mvp'),
    (select count(*) from w where w.user_id = p.id and w.category = 'ataque'),
    (select count(*) from w where w.user_id = p.id and w.category = 'defesa'),
    (select count(*) from w where w.user_id = p.id and w.category = 'bloqueio')
  from profiles p left join g on g.user_id = p.id
  where p.status = 'approved' and public.is_approved()
$$;
revoke all on function public.ranking() from public, anon;
grant execute on function public.ranking() to authenticated;

-- =====================================================================
-- Parte 8: e-mail no perfil (login com Google) + votações por tipo.
-- =====================================================================
alter table public.profiles add column if not exists email text;
update public.profiles p set email = u.email from auth.users u where u.id = p.id and p.email is null;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles (id, name, email)
  values (new.id, left(coalesce(nullif(trim(coalesce(new.raw_user_meta_data ->> 'name', new.raw_user_meta_data ->> 'full_name')), ''), split_part(new.email, '@', 1)), 40), new.email)
  on conflict (id) do nothing;
  return new;
end $$;

create table if not exists public.polls (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('mvp','ataque','levantador','defesa','bloqueio','passe','saque','time','outro')),
  title text not null check (char_length(title) between 2 and 60),
  list_id uuid references public.lists(id) on delete set null,
  closes_at timestamptz not null,
  created_by uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at timestamptz not null default now()
);
create table if not exists public.poll_votes (
  poll_id uuid not null references public.polls(id) on delete cascade,
  voter uuid not null references public.profiles(id) on delete cascade,
  target text not null,
  created_at timestamptz not null default now(),
  primary key (poll_id, voter)
);
alter table public.polls enable row level security;
alter table public.poll_votes enable row level security;
drop policy if exists "votação: ver" on public.polls;
drop policy if exists "votação: admin cria" on public.polls;
drop policy if exists "votação: admin altera" on public.polls;
drop policy if exists "votação: admin apaga" on public.polls;
drop policy if exists "voto da votação: ver o meu" on public.poll_votes;
create policy "votação: ver" on public.polls for select to authenticated using (public.is_approved());
create policy "votação: admin cria" on public.polls for insert to authenticated with check (public.is_admin());
create policy "votação: admin altera" on public.polls for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "votação: admin apaga" on public.polls for delete to authenticated using (public.is_admin());
create policy "voto da votação: ver o meu" on public.poll_votes for select to authenticated using (voter = auth.uid());

-- votar (ou trocar o voto) enquanto a votação está aberta
create or replace function public.cast_poll_vote(p_poll uuid, p_target text) returns void
language plpgsql security definer set search_path = public as $$
declare p polls; l lists; n int;
begin
  if not is_approved() then raise exception 'Sem acesso.'; end if;
  select * into p from polls where id = p_poll;
  if p.id is null then raise exception 'Votação não encontrada.'; end if;
  if now() > p.closes_at then raise exception 'A votação já fechou.'; end if;
  if p.kind = 'time' then
    select * into l from lists where id = p.list_id;
    n := coalesce(jsonb_array_length(l.teams), 0);
    if p_target !~ '^team:[0-9]{1,3}$' then raise exception 'Time não encontrado.'; end if;
    if substr(p_target, 6)::int >= n then raise exception 'Time não encontrado.'; end if;
  else
    if p_target = auth.uid()::text then raise exception 'Não vale votar em você mesmo.'; end if;
    if not exists (select 1 from profiles where id::text = p_target and status = 'approved') then raise exception 'Pessoa não encontrada.'; end if;
    if p.list_id is not null and not exists (select 1 from entries where list_id = p.list_id and user_id::text = p_target and kind = 'membro') then
      raise exception 'Essa pessoa não estava nesse jogo.';
    end if;
  end if;
  insert into poll_votes (poll_id, voter, target) values (p_poll, auth.uid(), p_target)
  on conflict (poll_id, voter) do update set target = excluded.target, created_at = now();
end $$;

-- placar; com a votação aberta, só o total (organizadores veem tudo)
create or replace function public.poll_results(p_poll uuid)
returns table (target text, votes bigint, total_voters bigint, closed boolean)
language plpgsql stable security definer set search_path = public as $$
declare p polls; is_closed boolean; total bigint;
begin
  if not is_approved() then raise exception 'Sem acesso.'; end if;
  select * into p from polls where id = p_poll;
  if p.id is null then return; end if;
  is_closed := now() > p.closes_at;
  select count(*) into total from poll_votes v where v.poll_id = p_poll;
  if is_closed or is_admin() then
    return query select v.target, count(*)::bigint, total, is_closed
      from poll_votes v where v.poll_id = p_poll group by v.target order by 2 desc;
    if found then return; end if;
  end if;
  return query select null::text, 0::bigint, total, is_closed;
end $$;

-- quem ganhou cada votação encerrada (empate conta; "melhor time" vale para todo mundo do time)
create or replace function public.poll_wins()
returns table (user_id uuid, kind text, title text, poll_id uuid, closes_at timestamptz)
language sql stable security definer set search_path = public as $$
  with cp as (select * from polls p where now() > p.closes_at),
  counts as (select v.poll_id, v.target, count(*) c from poll_votes v join cp on cp.id = v.poll_id group by 1, 2),
  tops as (select poll_id, max(c) m from counts group by 1),
  winners as (select c.poll_id, c.target from counts c join tops t using (poll_id) where c.c = t.m),
  people as (
    select w.poll_id, pr.id as uid from winners w join profiles pr on pr.id::text = w.target
    union
    select w.poll_id, e.user_id from winners w
      join cp on cp.id = w.poll_id
      join lists l on l.id = cp.list_id
      cross join lateral jsonb_array_elements(case when jsonb_typeof(l.teams) = 'array' then l.teams else '[]'::jsonb end) with ordinality as t(team, idx)
      cross join lateral (select t.team ->> 'setter' as eid union all select jsonb_array_elements_text(t.team -> 'players')) ids
      join entries e on e.id::text = ids.eid and e.kind = 'membro'
      where w.target = 'team:' || (t.idx - 1)
  )
  select pp.uid, cp.kind, cp.title, cp.id, cp.closes_at from people pp join cp on cp.id = pp.poll_id
  where public.is_approved()
$$;

revoke all on function public.cast_poll_vote(uuid, text) from public, anon;
revoke all on function public.poll_results(uuid) from public, anon;
revoke all on function public.poll_wins() from public, anon;
grant execute on function public.cast_poll_vote(uuid, text) to authenticated;
grant execute on function public.poll_results(uuid) to authenticated;
grant execute on function public.poll_wins() to authenticated;

do $$ begin
  begin alter publication supabase_realtime add table public.polls; exception when duplicate_object then null; end;
end $$;

-- =====================================================================
-- Parte 9: presença, placar (rodízio), caixa do racha e retrospectiva.
-- =====================================================================
-- quem saiu da lista (para contar desistência em cima da hora)
create table if not exists public.drops (
  id bigserial primary key,
  list_id uuid, user_id uuid, name text,
  dropped_at timestamptz not null default now(),
  late boolean not null default false,
  by_admin boolean not null default false
);
alter table public.drops enable row level security;
drop policy if exists "saídas: admin vê" on public.drops;
create policy "saídas: admin vê" on public.drops for select to authenticated using (public.is_admin());

create or replace function public.log_drop() returns trigger
language plpgsql security definer set search_path = public as $$
declare l lists; pos bigint; starts timestamptz;
begin
  if old.kind <> 'membro' then return old; end if;
  select * into l from lists where id = old.list_id;
  if l.id is null then return old; end if; -- a lista inteira foi apagada
  select count(*) into pos from entries e
    where e.list_id = old.list_id and e.kind <> 'convidado' and (e.created_at, e.id) < (old.created_at, old.id);
  if pos >= l.spots then return old; end if; -- estava na espera: não conta
  starts := (l.game_date + l.start_time::time) at time zone 'America/Sao_Paulo';
  insert into drops (list_id, user_id, name, late, by_admin)
  values (old.list_id, old.user_id, old.name, now() between starts - interval '24 hours' and starts + interval '3 hours',
          public.is_admin() and old.user_id is distinct from auth.uid());
  return old;
end $$;
drop trigger if exists on_entry_deleted on public.entries;
create trigger on_entry_deleted after delete on public.entries for each row execute function public.log_drop();

-- presença de cada um (só conta quem estava dentro das vagas)
create or replace function public.player_stats()
returns table (user_id uuid, name text, games bigint, last12 bigint, last_game date, late_drops bigint, total_lists bigint)
language sql stable security definer set search_path = public as $$
  with past as (select id, game_date, spots, row_number() over (order by game_date desc, start_time desc) rn
                from lists where game_date < (now() at time zone 'America/Sao_Paulo')::date),
  ent as (select e.user_id, e.kind, p.game_date, p.rn, p.spots,
            row_number() over (partition by e.list_id order by (e.kind = 'convidado'), e.created_at, e.id) pos
          from entries e join past p on p.id = e.list_id),
  pe as (select * from ent where kind = 'membro' and pos <= spots)
  select pr.id, pr.name,
    (select count(*) from pe where pe.user_id = pr.id),
    (select count(*) from pe where pe.user_id = pr.id and pe.rn <= 12),
    (select max(pe.game_date) from pe where pe.user_id = pr.id),
    (select count(*) from drops d where d.user_id = pr.id and d.late and not d.by_admin),
    (select count(*) from past where rn <= 12)
  from profiles pr where pr.status = 'approved' and public.is_approved()
$$;

-- placar: cada set jogado (times = posição no sorteio da lista)
create table if not exists public.matches (
  id uuid primary key default gen_random_uuid(),
  list_id uuid not null references public.lists(id) on delete cascade,
  team_a int not null, team_b int not null,
  score_a int not null check (score_a between 0 and 99),
  score_b int not null check (score_b between 0 and 99),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  check (team_a <> team_b), check (score_a <> score_b)
);
alter table public.matches enable row level security;
drop policy if exists "placar: ver" on public.matches;
drop policy if exists "placar: anotar" on public.matches;
drop policy if exists "placar: apagar" on public.matches;
create policy "placar: ver" on public.matches for select to authenticated using (public.is_approved());
create policy "placar: anotar" on public.matches for insert to authenticated with check (
  created_by = auth.uid() and (public.is_admin() or exists (
    select 1 from public.entries e where e.list_id = matches.list_id and e.user_id = auth.uid() and e.kind = 'membro')));
create policy "placar: apagar" on public.matches for delete to authenticated using (public.is_admin() or created_by = auth.uid());

-- sets vencidos por pessoa no mês
create or replace function public.month_board(p_month date)
returns table (user_id uuid, name text, wins bigint, played bigint)
language sql stable security definer set search_path = public as $$
  with m as (select mt.team_a, mt.team_b, mt.score_a, mt.score_b, mt.id, l.teams from matches mt join lists l on l.id = mt.list_id
    where l.game_date >= date_trunc('month', p_month)::date and l.game_date < (date_trunc('month', p_month) + interval '1 month')::date
      and jsonb_typeof(l.teams) = 'array'),
  side as (select id, teams -> team_a as t, score_a > score_b as won from m
           union all select id, teams -> team_b, score_b > score_a from m),
  mem as (select s.id, s.won, e.user_id from side s
    cross join lateral (select s.t ->> 'setter' as eid union all select jsonb_array_elements_text(coalesce(s.t -> 'players', '[]'::jsonb))) ids
    join entries e on e.id::text = ids.eid and e.kind = 'membro')
  select p.id, p.name, count(*) filter (where mem.won), count(*)
  from mem join profiles p on p.id = mem.user_id
  where public.is_approved()
  group by p.id, p.name
$$;

-- caixa do racha: entradas e gastos lançados pelos organizadores
create table if not exists public.cash (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('in', 'out')),
  amount numeric(10,2) not null check (amount > 0),
  description text not null check (char_length(description) between 1 and 80),
  day date not null default (now() at time zone 'America/Sao_Paulo')::date,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);
alter table public.cash enable row level security;
drop policy if exists "caixa: ver" on public.cash;
drop policy if exists "caixa: admin lança" on public.cash;
drop policy if exists "caixa: admin altera" on public.cash;
drop policy if exists "caixa: admin apaga" on public.cash;
create policy "caixa: ver" on public.cash for select to authenticated using (public.is_approved());
create policy "caixa: admin lança" on public.cash for insert to authenticated with check (public.is_admin());
create policy "caixa: admin altera" on public.cash for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "caixa: admin apaga" on public.cash for delete to authenticated using (public.is_admin());

-- resumo do caixa: pagamentos confirmados, quanto falta e lançamentos
create or replace function public.cash_summary()
returns table (received numeric, pending numeric, pending_people bigint, manual_in numeric, manual_out numeric)
language sql stable security definer set search_path = public as $$
  with ent as (select e.paid, l.price, l.game_date, l.spots,
      row_number() over (partition by e.list_id order by (e.kind = 'convidado'), e.created_at, e.id) pos
    from entries e join lists l on l.id = e.list_id)
  select coalesce(sum(price) filter (where paid = 'confirmed'), 0),
    coalesce(sum(price) filter (where paid <> 'confirmed' and pos <= spots and game_date <= (now() at time zone 'America/Sao_Paulo')::date), 0),
    count(*) filter (where paid <> 'confirmed' and pos <= spots and price > 0 and game_date <= (now() at time zone 'America/Sao_Paulo')::date),
    (select coalesce(sum(amount), 0) from cash where kind = 'in'),
    (select coalesce(sum(amount), 0) from cash where kind = 'out')
  from ent where public.is_approved()
$$;

-- retrospectiva do mês (para o card do grupo)
create or replace function public.month_recap(p_month date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare m0 date := date_trunc('month', p_month)::date;
        m1 date := (date_trunc('month', p_month) + interval '1 month')::date;
        res jsonb;
begin
  if not is_approved() then raise exception 'Sem acesso.'; end if;
  with ml as (select l.*, now() > _vote_closes(l) as vclosed from lists l
              where l.game_date >= m0 and l.game_date < m1 and l.game_date < (now() at time zone 'America/Sao_Paulo')::date),
  ent as (select e.user_id, e.kind, ml.spots,
            row_number() over (partition by e.list_id order by (e.kind = 'convidado'), e.created_at, e.id) pos
          from entries e join ml on ml.id = e.list_id),
  pres as (select ent.user_id, count(*) n from ent where kind = 'membro' and pos <= spots group by 1),
  dv as (select v.list_id, v.category, v.entry_id, count(*) c,
           max(count(*)) over (partition by v.list_id, v.category) mx
         from votes v join ml on ml.id = v.list_id where ml.vclosed group by 1, 2, 3),
  vw as (select e.user_id from dv join entries e on e.id = dv.entry_id where dv.c = dv.mx and e.kind = 'membro'
         union all
         select pw.user_id from poll_wins() pw where pw.closes_at >= m0 and pw.closes_at < m1),
  best as (select vw.user_id, count(*) n from vw group by 1),
  board as (select * from month_board(m0))
  select jsonb_build_object(
    'games', (select count(*) from ml),
    'players', (select count(*) from pres),
    'sets', (select count(*) from matches mt join ml on ml.id = mt.list_id),
    'present', coalesce((select jsonb_agg(jsonb_build_object('name', p.name, 'n', x.n)) from pres x join profiles p on p.id = x.user_id
                         where x.n = (select max(n) from pres)), '[]'::jsonb),
    'best', coalesce((select jsonb_agg(jsonb_build_object('name', p.name, 'n', x.n)) from best x join profiles p on p.id = x.user_id
                      where x.n = (select max(n) from best)), '[]'::jsonb),
    'king', coalesce((select jsonb_agg(jsonb_build_object('name', b.name, 'n', b.wins, 'p', b.played)) from board b
                      where b.wins > 0 and b.wins = (select max(wins) from board)), '[]'::jsonb)
  ) into res;
  return res;
end $$;

revoke all on function public.player_stats() from public, anon;
revoke all on function public.month_board(date) from public, anon;
revoke all on function public.cash_summary() from public, anon;
revoke all on function public.month_recap(date) from public, anon;
grant execute on function public.player_stats() to authenticated;
grant execute on function public.month_board(date) to authenticated;
grant execute on function public.cash_summary() to authenticated;
grant execute on function public.month_recap(date) to authenticated;

do $$ begin
  begin alter publication supabase_realtime add table public.matches; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.cash; exception when duplicate_object then null; end;
end $$;

-- =====================================================================
-- Parte 10: mensalistas, perfil do jogador (posição/número) e histórico da lista.
-- =====================================================================
alter table public.profiles add column if not exists monthly boolean not null default false;
alter table public.profiles add column if not exists posicao text;
alter table public.profiles add column if not exists jersey text;
do $$ begin
  alter table public.profiles add constraint profiles_posicao_check
    check (posicao is null or posicao in ('levantador', 'ponteiro', 'oposto', 'central', 'libero', 'coringa'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.profiles add constraint profiles_jersey_check check (jersey is null or char_length(jersey) <= 3);
exception when duplicate_object then null; end $$;
alter table public.entries add column if not exists fixed boolean not null default false;
alter table public.drops add column if not exists in_main boolean not null default true;
alter table public.drops add column if not exists kind text;
alter table public.drops add column if not exists removed_by text;

-- registra toda saída (espera e convidados também); "em cima da hora" só para quem estava nas vagas
create or replace function public.log_drop() returns trigger
language plpgsql security definer set search_path = public as $$
declare l lists; pos bigint; starts timestamptz; inside boolean; who text;
begin
  select * into l from lists where id = old.list_id;
  if l.id is null then return old; end if; -- a lista inteira foi apagada
  select count(*) into pos from entries e
    where e.list_id = old.list_id and e.kind <> 'convidado' and (e.created_at, e.id) < (old.created_at, old.id);
  inside := old.kind <> 'convidado' and pos < l.spots;
  starts := (l.game_date + l.start_time::time) at time zone 'America/Sao_Paulo';
  select name into who from profiles where id = auth.uid() and id is distinct from old.user_id;
  insert into drops (list_id, user_id, name, kind, in_main, removed_by, late, by_admin)
  values (old.list_id, case when old.kind = 'convidado' then null else old.user_id end, old.name, old.kind, inside, who,
          inside and old.kind = 'membro' and now() between starts - interval '24 hours' and starts + interval '3 hours',
          public.is_admin() and old.user_id is distinct from auth.uid());
  return old;
end $$;

-- mensalistas entram sozinhos em toda lista nova
create or replace function public.add_monthly() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into entries (list_id, user_id, name, kind, is_setter, fixed)
  select new.id, p.id, p.name, 'membro', p.is_setter, true
  from profiles p where p.monthly and p.status = 'approved'
  order by p.name limit new.spots
  on conflict do nothing;
  return new;
end $$;
drop trigger if exists on_list_created on public.lists;
create trigger on_list_created after insert on public.lists for each row execute function public.add_monthly();

-- organizador coloca os mensalistas numa lista que já existia
create or replace function public.admin_add_monthly(p_list uuid) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not is_admin() then raise exception 'Só organizadores podem fazer isso.'; end if;
  insert into entries (list_id, user_id, name, kind, is_setter, fixed)
  select p_list, p.id, p.name, 'membro', p.is_setter, true
  from profiles p where p.monthly and p.status = 'approved'
    and not exists (select 1 from entries e where e.list_id = p_list and e.user_id = p.id and e.kind = 'membro')
  order by p.name
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;

-- cada um escolhe a própria posição e número
create or replace function public.set_my_profile(p_position text, p_jersey text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_position is not null and p_position <> '' and p_position not in ('levantador', 'ponteiro', 'oposto', 'central', 'libero', 'coringa') then
    raise exception 'Posição inválida.';
  end if;
  update profiles set posicao = nullif(p_position, ''),
    jersey = nullif(left(trim(coalesce(p_jersey, '')), 3), ''),
    is_setter = case when p_position = 'levantador' then true else is_setter end
  where id = auth.uid();
end $$;

-- posição e número de todo mundo aprovado
create or replace function public.player_cards()
returns table (user_id uuid, name text, posicao text, jersey text, monthly boolean)
language sql stable security definer set search_path = public as $$
  select p.id, p.name, p.posicao, p.jersey, p.monthly from profiles p
  where p.status = 'approved' and public.is_approved()
$$;

-- histórico da lista: quem entrou e quem saiu, com horário
create or replace function public.list_log(p_list uuid)
returns table (at timestamptz, name text, action text, kind text, note text)
language sql stable security definer set search_path = public as $$
  select * from (
    select e.created_at, e.name, 'entrou'::text, e.kind,
      case when e.fixed then 'mensalista' when e.kind = 'avulso' then 'colocado por ' || coalesce(e.invited_by, 'organizador')
           when e.kind = 'convidado' then 'convidado de ' || coalesce(e.invited_by, '?') end
    from entries e where e.list_id = p_list
    union all
    select d.dropped_at, d.name, 'saiu'::text, coalesce(d.kind, 'membro'),
      case when d.removed_by is not null then 'tirado por ' || d.removed_by end
    from drops d where d.list_id = p_list
  ) x where public.is_approved()
  order by 1
$$;

revoke all on function public.admin_add_monthly(uuid) from public, anon;
revoke all on function public.set_my_profile(text, text) from public, anon;
revoke all on function public.player_cards() from public, anon;
revoke all on function public.list_log(uuid) from public, anon;
grant execute on function public.admin_add_monthly(uuid) to authenticated;
grant execute on function public.set_my_profile(text, text) to authenticated;
grant execute on function public.player_cards() to authenticated;
grant execute on function public.list_log(uuid) to authenticated;

-- =====================================================================
-- Avaliação dos jogadores (ataque, defesa, saque de 1 a 5), favoritos e gênero.
-- Voto secreto e único: cada pessoa avalia cada jogador uma vez (inclusive a si mesma).
-- Só organizadores veem notas e votos. A média alimenta o sorteio dos times.
-- =====================================================================
alter table public.profiles add column if not exists gender text;
-- contas extras da mesma pessoa ficam fora da avaliação
alter table public.profiles add column if not exists rateable boolean not null default true;
do $$ begin
  alter table public.profiles add constraint profiles_gender_check check (gender is null or gender in ('M', 'F'));
exception when duplicate_object then null; end $$;

create table if not exists public.player_ratings (
  rater uuid not null references public.profiles on delete cascade,
  ratee uuid not null references public.profiles on delete cascade,
  ataque smallint not null check (ataque between 1 and 5),
  defesa smallint not null check (defesa between 1 and 5),
  saque smallint not null check (saque between 1 and 5),
  created_at timestamptz not null default now(),
  primary key (rater, ratee)
);
alter table public.player_ratings enable row level security;
drop policy if exists "avaliação: só admin vê" on public.player_ratings;
create policy "avaliação: só admin vê" on public.player_ratings for select to authenticated using (public.is_admin());

create table if not exists public.favorites (
  player uuid not null references public.profiles on delete cascade,
  fav uuid not null references public.profiles on delete cascade,
  created_at timestamptz not null default now(),
  primary key (player, fav),
  check (player <> fav)
);
alter table public.favorites enable row level security;
drop policy if exists "favoritos: ver os meus" on public.favorites;
create policy "favoritos: ver os meus" on public.favorites for select to authenticated using (player = auth.uid() or public.is_admin());

-- quem eu ainda não avaliei (eu primeiro, depois os mais novos)
create or replace function public.rating_pending()
returns table (id uuid, name text, is_me boolean)
language sql stable security definer set search_path = public as $$
  select p.id, p.name, p.id = auth.uid() from profiles p
  where p.status = 'approved' and p.rateable and public.is_approved()
    and not exists (select 1 from player_ratings r where r.rater = auth.uid() and r.ratee = p.id)
  order by (p.id = auth.uid()) desc, p.created_at desc, p.name
$$;

-- quem aparece para avaliar e para escolher como favorito
create or replace function public.rating_players()
returns table (id uuid, name text)
language sql stable security definer set search_path = public as $$
  select p.id, p.name from profiles p where p.status = 'approved' and p.rateable and public.is_approved() order by p.name
$$;

create or replace function public.rate_player(p_player uuid, p_ataque int, p_defesa int, p_saque int) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_approved() then raise exception 'Sem acesso.'; end if;
  if p_ataque not between 1 and 5 or p_defesa not between 1 and 5 or p_saque not between 1 and 5 then
    raise exception 'Dê de 1 a 5 estrelas em cada item.';
  end if;
  if not exists (select 1 from profiles where id = p_player and status = 'approved' and rateable) then raise exception 'Jogador não encontrado.'; end if;
  insert into player_ratings (rater, ratee, ataque, defesa, saque) values (auth.uid(), p_player, p_ataque, p_defesa, p_saque)
  on conflict (rater, ratee) do nothing;
  if not found then raise exception 'Você já avaliou esse jogador. O voto é único.'; end if;
end $$;

create or replace function public.set_favorites(p_ids uuid[]) returns void
language plpgsql security definer set search_path = public as $$
declare ids uuid[];
begin
  if not is_approved() then raise exception 'Sem acesso.'; end if;
  select coalesce(array_agg(distinct x), '{}') into ids from unnest(coalesce(p_ids, '{}')) x where x <> auth.uid();
  if cardinality(ids) > 5 then raise exception 'Escolha até 5 pessoas.'; end if;
  if (select count(*) from profiles where id = any(ids) and status = 'approved' and rateable) <> cardinality(ids) then raise exception 'Jogador inválido.'; end if;
  delete from favorites where player = auth.uid();
  insert into favorites (player, fav) select auth.uid(), x from unnest(ids) x;
end $$;

-- notas médias (só organizadores)
create or replace function public.rating_scores()
returns table (user_id uuid, name text, gender text, ataque numeric, defesa numeric, saque numeric, geral numeric, votos bigint, propria numeric, rated bigint, favs bigint)
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Só organizadores.'; end if;
  return query
  select p.id, p.name, p.gender,
    round(avg(r.ataque), 2), round(avg(r.defesa), 2), round(avg(r.saque), 2),
    round(avg((r.ataque + r.defesa + r.saque) / 3.0), 2), count(r.rater),
    round(max(case when r.rater = p.id then (r.ataque + r.defesa + r.saque) / 3.0 end), 2),
    (select count(*) from player_ratings x where x.rater = p.id),
    (select count(*) from favorites f where f.fav = p.id)
  from profiles p left join player_ratings r on r.ratee = p.id
  where p.status = 'approved' and p.rateable
  group by p.id order by p.name;
end $$;

revoke all on function public.rating_pending() from public, anon;
revoke all on function public.rating_players() from public, anon;
revoke all on function public.rate_player(uuid, int, int, int) from public, anon;
revoke all on function public.set_favorites(uuid[]) from public, anon;
revoke all on function public.rating_scores() from public, anon;
grant execute on function public.rating_pending() to authenticated;
grant execute on function public.rating_players() to authenticated;
grant execute on function public.rate_player(uuid, int, int, int) to authenticated;
grant execute on function public.set_favorites(uuid[]) to authenticated;
grant execute on function public.rating_scores() to authenticated;

-- =====================================================================
-- Blacklist: até 3 pessoas com quem a pessoa prefere não cair no mesmo time.
-- Secreta: só a própria pessoa e os organizadores veem. O sorteio evita juntar esses pares.
-- =====================================================================
create table if not exists public.avoids (
  player uuid not null references public.profiles on delete cascade,
  other uuid not null references public.profiles on delete cascade,
  created_at timestamptz not null default now(),
  primary key (player, other),
  check (player <> other)
);
alter table public.avoids enable row level security;
drop policy if exists "blacklist: ver a minha" on public.avoids;
create policy "blacklist: ver a minha" on public.avoids for select to authenticated using (player = auth.uid() or public.is_admin());

create or replace function public.set_avoids(p_ids uuid[]) returns void
language plpgsql security definer set search_path = public as $$
declare ids uuid[];
begin
  if not is_approved() then raise exception 'Sem acesso.'; end if;
  select coalesce(array_agg(distinct x), '{}') into ids from unnest(coalesce(p_ids, '{}')) x where x <> auth.uid();
  if cardinality(ids) > 3 then raise exception 'Escolha até 3 pessoas.'; end if;
  if (select count(*) from profiles where id = any(ids) and status = 'approved' and rateable) <> cardinality(ids) then raise exception 'Jogador inválido.'; end if;
  delete from avoids where player = auth.uid();
  insert into avoids (player, other) select auth.uid(), x from unnest(ids) x;
  delete from favorites where player = auth.uid() and fav = any(ids); -- não dá para ser favorito e blacklist ao mesmo tempo
end $$;

revoke all on function public.set_avoids(uuid[]) from public, anon;
grant execute on function public.set_avoids(uuid[]) to authenticated;

-- médias de cada jogador (só organizadores), mostradas na lista e no perfil
drop function if exists public.rating_averages();
create function public.rating_averages()
returns table (user_id uuid, geral numeric, ataque numeric, defesa numeric, saque numeric, votos bigint)
language sql stable security definer set search_path = public as $$
  select r.ratee, round(avg((r.ataque + r.defesa + r.saque) / 3.0), 1),
    round(avg(r.ataque), 1), round(avg(r.defesa), 1), round(avg(r.saque), 1), count(*)
  from player_ratings r join profiles p on p.id = r.ratee
  where p.status = 'approved' and p.rateable and public.is_admin()
  group by r.ratee
$$;
revoke all on function public.rating_averages() from public, anon;
grant execute on function public.rating_averages() to authenticated;

-- =====================================================================
-- Avaliação de quem não tem conta (avulsos e convidados), identificados pelo nome.
-- A nota vale para as próximas listas em que o mesmo nome aparecer.
-- =====================================================================
create table if not exists public.guests (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 40),
  gender text check (gender is null or gender in ('M', 'F')),
  created_at timestamptz not null default now()
);
create unique index if not exists guests_name on public.guests (lower(name));
alter table public.guests enable row level security;
drop policy if exists "convidados: ver" on public.guests;
create policy "convidados: ver" on public.guests for select to authenticated using (public.is_approved());

create table if not exists public.guest_ratings (
  rater uuid not null references public.profiles on delete cascade,
  guest uuid not null references public.guests on delete cascade,
  ataque smallint not null check (ataque between 1 and 5),
  defesa smallint not null check (defesa between 1 and 5),
  saque smallint not null check (saque between 1 and 5),
  created_at timestamptz not null default now(),
  primary key (rater, guest)
);
alter table public.guest_ratings enable row level security;
drop policy if exists "avaliação convidado: só admin vê" on public.guest_ratings;
create policy "avaliação convidado: só admin vê" on public.guest_ratings for select to authenticated using (public.is_admin());

create or replace function public._guest_id(p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare n text := left(trim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g')), 40); gid uuid;
begin
  if n = '' then raise exception 'Nome vazio.'; end if;
  select id into gid from guests where lower(name) = lower(n);
  if gid is null then
    insert into guests (name) values (n) on conflict ((lower(name))) do nothing;
    select id into gid from guests where lower(name) = lower(n);
  end if;
  return gid;
end $$;
revoke all on function public._guest_id(text) from public, anon, authenticated;

create or replace function public.rate_guest(p_name text, p_ataque int, p_defesa int, p_saque int) returns void
language plpgsql security definer set search_path = public as $$
declare gid uuid;
begin
  if not is_approved() then raise exception 'Sem acesso.'; end if;
  if p_ataque not between 1 and 5 or p_defesa not between 1 and 5 or p_saque not between 1 and 5 then
    raise exception 'Dê de 1 a 5 estrelas em cada item.';
  end if;
  if not exists (select 1 from entries where lower(name) = lower(trim(p_name)) and kind <> 'membro') then
    raise exception 'Convidado não encontrado na lista.';
  end if;
  gid := _guest_id(p_name);
  insert into guest_ratings (rater, guest, ataque, defesa, saque) values (auth.uid(), gid, p_ataque, p_defesa, p_saque)
  on conflict (rater, guest) do nothing;
  if not found then raise exception 'Você já avaliou essa pessoa. O voto é único.'; end if;
end $$;

-- nomes de convidados que eu já avaliei
create or replace function public.my_guest_rated() returns table (name text)
language sql stable security definer set search_path = public as $$
  select g.name from guest_ratings r join guests g on g.id = r.guest where r.rater = auth.uid() and public.is_approved()
$$;

-- médias dos convidados (só organizadores)
create or replace function public.guest_averages()
returns table (name text, gender text, geral numeric, ataque numeric, defesa numeric, saque numeric, votos bigint)
language sql stable security definer set search_path = public as $$
  select g.name, g.gender, round(avg((r.ataque + r.defesa + r.saque) / 3.0), 1),
    round(avg(r.ataque), 1), round(avg(r.defesa), 1), round(avg(r.saque), 1), count(r.rater)
  from guests g left join guest_ratings r on r.guest = g.id
  where public.is_admin()
  group by g.id
$$;

create or replace function public.admin_set_guest_gender(p_name text, p_gender text) returns void
language plpgsql security definer set search_path = public as $$
declare gid uuid;
begin
  if not is_admin() then raise exception 'Só organizadores.'; end if;
  if p_gender is not null and p_gender not in ('M', 'F') then raise exception 'Gênero inválido.'; end if;
  gid := _guest_id(p_name);
  update guests set gender = p_gender where id = gid;
end $$;

revoke all on function public.rate_guest(text, int, int, int) from public, anon;
revoke all on function public.my_guest_rated() from public, anon;
revoke all on function public.guest_averages() from public, anon;
revoke all on function public.admin_set_guest_gender(text, text) from public, anon;
grant execute on function public.rate_guest(text, int, int, int) to authenticated;
grant execute on function public.my_guest_rated() to authenticated;
grant execute on function public.guest_averages() to authenticated;
grant execute on function public.admin_set_guest_gender(text, text) to authenticated;

-- quem votou em quem: só as contas do Carlos Winicius
create or replace function public.is_owner() returns boolean
language sql stable as $$
  select auth.uid() in ('aa2b9e5d-ec43-497d-bb09-6e991756124a', '48a72649-62e5-4a30-9118-ecef17bd0d4b', '643d9258-0d11-4d48-9565-6349993f2215')
$$;
drop policy if exists "avaliação: só admin vê" on public.player_ratings;
drop policy if exists "avaliação: só o dono vê" on public.player_ratings;
create policy "avaliação: só o dono vê" on public.player_ratings for select to authenticated using (public.is_owner());
drop policy if exists "avaliação convidado: só admin vê" on public.guest_ratings;
drop policy if exists "avaliação convidado: só o dono vê" on public.guest_ratings;
create policy "avaliação convidado: só o dono vê" on public.guest_ratings for select to authenticated using (public.is_owner());
