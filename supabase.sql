-- ============================================================
--  Braise : base de données (à coller dans Supabase > SQL Editor)
--  Peut être relancé sans risque : rien n'est effacé.
-- ============================================================

create table if not exists public.braise_users (
  pseudo     text primary key check (pseudo ~ '^[a-z0-9_.-]{3,24}$'),
  created_at timestamptz not null default now()
);

create table if not exists public.braise_decks (
  id         uuid primary key,
  pseudo     text not null references public.braise_users(pseudo) on delete cascade,
  data       jsonb not null default '{}'::jsonb,
  mtime      bigint not null default 0,
  deleted    boolean not null default false,
  updated_at timestamptz not null default now()
);

create table if not exists public.braise_cards (
  id         uuid primary key,
  deck_id    uuid not null references public.braise_decks(id) on delete cascade,
  pseudo     text not null references public.braise_users(pseudo) on delete cascade,
  data       jsonb not null default '{}'::jsonb,
  mtime      bigint not null default 0,
  deleted    boolean not null default false,
  updated_at timestamptz not null default now()
);

create index if not exists braise_decks_sync on public.braise_decks (pseudo, updated_at);
create index if not exists braise_cards_sync on public.braise_cards (pseudo, updated_at);
create index if not exists braise_cards_deck on public.braise_cards (deck_id);

-- Personne ne lit les tables directement : tout passe par les fonctions ci-dessous.
alter table public.braise_users enable row level security;
alter table public.braise_decks enable row level security;
alter table public.braise_cards enable row level security;
revoke all on public.braise_users, public.braise_decks, public.braise_cards from anon, authenticated;

-- Créer un compte : renvoie 'ok', 'exists' ou 'invalid'
create or replace function public.braise_signup(p_pseudo text)
returns text language plpgsql security definer set search_path = public as $$
declare v text := lower(btrim(coalesce(p_pseudo, '')));
begin
  if v !~ '^[a-z0-9_.-]{3,24}$' then return 'invalid'; end if;
  insert into braise_users (pseudo) values (v) on conflict do nothing;
  if not found then return 'exists'; end if;
  return 'ok';
end $$;

-- Se connecter : vrai si le pseudo existe
create or replace function public.braise_login(p_pseudo text)
returns boolean language sql security definer set search_path = public stable as $$
  select exists (select 1 from braise_users where pseudo = lower(btrim(coalesce(p_pseudo, ''))));
$$;

-- Recevoir les sections et les cartes d'un pseudo (tout, ou seulement ce qui a changé depuis p_since)
create or replace function public.braise_pull(p_pseudo text, p_since timestamptz default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v text := lower(btrim(coalesce(p_pseudo, '')));
  v_now timestamptz := now();
begin
  if not exists (select 1 from braise_users where pseudo = v) then
    return jsonb_build_object('error', 'unknown_user');
  end if;
  return jsonb_build_object(
    'server_time', v_now,
    'decks', coalesce((
      select jsonb_agg(jsonb_build_object('id', id, 'data', data, 'mtime', mtime, 'deleted', deleted))
      from braise_decks
      where pseudo = v and ((p_since is null and not deleted) or updated_at > p_since)
    ), '[]'::jsonb),
    'cards', coalesce((
      select jsonb_agg(jsonb_build_object('id', id, 'deck_id', deck_id, 'data', data, 'mtime', mtime, 'deleted', deleted))
      from braise_cards
      where pseudo = v and ((p_since is null and not deleted) or updated_at > p_since)
    ), '[]'::jsonb)
  );
end $$;

-- Envoyer des changements. La version la plus récente (mtime) gagne.
create or replace function public.braise_push(p_pseudo text, p_decks jsonb default '[]'::jsonb, p_cards jsonb default '[]'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v text := lower(btrim(coalesce(p_pseudo, '')));
begin
  if not exists (select 1 from braise_users where pseudo = v) then
    return jsonb_build_object('error', 'unknown_user');
  end if;

  insert into braise_decks as t (id, pseudo, data, mtime, deleted, updated_at)
  select (d->>'id')::uuid, v, coalesce(d->'data', '{}'::jsonb), coalesce((d->>'mtime')::bigint, 0),
         coalesce((d->>'deleted')::boolean, false), now()
  from jsonb_array_elements(coalesce(p_decks, '[]'::jsonb)) d
  on conflict (id) do update
    set data = excluded.data, mtime = excluded.mtime, deleted = excluded.deleted, updated_at = now()
    where t.pseudo = excluded.pseudo and excluded.mtime >= t.mtime;

  -- une section supprimée emporte ses cartes
  delete from braise_cards c using braise_decks k
  where c.deck_id = k.id and k.pseudo = v and k.deleted;

  insert into braise_cards as t (id, deck_id, pseudo, data, mtime, deleted, updated_at)
  select (c->>'id')::uuid, (c->>'deck_id')::uuid, v, coalesce(c->'data', '{}'::jsonb),
         coalesce((c->>'mtime')::bigint, 0), coalesce((c->>'deleted')::boolean, false), now()
  from jsonb_array_elements(coalesce(p_cards, '[]'::jsonb)) c
  where exists (select 1 from braise_decks k
                where k.id = (c->>'deck_id')::uuid and k.pseudo = v and not k.deleted)
  on conflict (id) do update
    set data = excluded.data, mtime = excluded.mtime, deleted = excluded.deleted, updated_at = now()
    where t.pseudo = excluded.pseudo and excluded.mtime >= t.mtime;

  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.braise_signup(text), public.braise_login(text),
  public.braise_pull(text, timestamptz), public.braise_push(text, jsonb, jsonb) from public;
grant execute on function public.braise_signup(text), public.braise_login(text),
  public.braise_pull(text, timestamptz), public.braise_push(text, jsonb, jsonb) to anon, authenticated;
