-- Motrésor : schéma Supabase
-- À coller dans Supabase > SQL Editor, puis « Run ». Peut être relancé sans danger.
-- Toutes les écritures passent par des fonctions serveur : un joueur ne peut ni tricher sur les tirages,
-- ni modifier l'encre ou les cartes d'un autre.

-- ============ Tables ============

create table if not exists public.words (
  r      int primary key,              -- rang de fréquence, 0 = mot le plus employé
  word   text not null,
  cap    int  not null,                -- nombre d'exemplaires du tirage
  lim    boolean not null default false,
  burned int  not null default 0
);

alter table public.words add column if not exists freq real not null default 0;

-- liste compacte des mots pour le site : [[mot, fréquence, tirage, limité], ...]
create or replace function public.words_list() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_array(word, freq, cap, case when lim then 1 else 0 end) order by r), '[]'::jsonb) from public.words
$$;

create table if not exists public.profiles (
  id         uuid primary key references auth.users(id) on delete cascade,
  pseudo     text,
  pseudo_key text unique,
  since      timestamptz not null default now(),
  ink        int not null default 0,
  stock      int not null default 5,
  tick       timestamptz not null default now(),
  opened     int not null default 0,
  vitrine    jsonb not null default '[]'::jsonb,
  friends    uuid[] not null default '{}',
  is_admin   boolean not null default false   -- boosters illimités pour les tests
);

create table if not exists public.copies (
  r           int not null references public.words(r),
  s           int not null,                 -- numéro de l'exemplaire
  owner       uuid references public.profiles(id) on delete set null,  -- null = dans la pioche
  escrow      boolean not null default false,  -- mis de côté pour une vente ou un échange
  first_owner uuid,
  owners      int not null default 1,       -- nombre de propriétaires à ce jour
  acquired_at timestamptz not null default now(),
  primary key (r, s)
);
create index if not exists copies_owner_idx on public.copies(owner);

create table if not exists public.listings (
  id       uuid primary key default gen_random_uuid(),
  kind     text not null check (kind in ('auction','trade','direct')),
  seller   uuid not null references public.profiles(id) on delete cascade,
  r        int not null,
  s        int not null,
  price    int not null default 1,
  bid      int not null default 0,
  bidder   uuid references public.profiles(id) on delete set null,
  ends     timestamptz,
  to_user  uuid references public.profiles(id) on delete cascade,
  want_r   int,
  want_s   int,
  created  timestamptz not null default now()
);

create table if not exists public.offers (
  id         uuid primary key default gen_random_uuid(),
  listing_id uuid not null references public.listings(id) on delete cascade,
  by_user    uuid not null references public.profiles(id) on delete cascade,
  r          int not null,
  s          int not null,
  created    timestamptz not null default now()
);

create table if not exists public.activity (
  id      bigserial primary key,
  user_id uuid not null references public.profiles(id) on delete cascade,
  txt     text not null,
  at      timestamptz not null default now()
);
create index if not exists activity_user_idx on public.activity(user_id, at desc);

-- ============ Lecture : tout le monde connecté lit, personne n'écrit directement ============

alter table public.words    enable row level security;
alter table public.profiles enable row level security;
alter table public.copies   enable row level security;
alter table public.listings enable row level security;
alter table public.offers   enable row level security;
alter table public.activity enable row level security;

drop policy if exists words_read    on public.words;
drop policy if exists profiles_read on public.profiles;
drop policy if exists copies_read   on public.copies;
drop policy if exists listings_read on public.listings;
drop policy if exists offers_read   on public.offers;
drop policy if exists activity_read on public.activity;

create policy words_read    on public.words    for select using (true);
create policy profiles_read on public.profiles for select to authenticated using (true);
create policy copies_read   on public.copies   for select to authenticated using (true);
create policy listings_read on public.listings for select to authenticated using (true);
create policy offers_read   on public.offers   for select to authenticated using (true);
create policy activity_read on public.activity for select to authenticated using (user_id = auth.uid());

grant usage on schema public to anon, authenticated;
grant select on public.words to anon, authenticated;
grant select on public.profiles, public.copies, public.listings, public.offers, public.activity to authenticated;
revoke insert, update, delete, truncate on public.words, public.profiles, public.copies, public.listings, public.offers, public.activity from anon, authenticated;

-- ============ Outils internes ============

create or replace function public._me() returns uuid language plpgsql stable as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  return auth.uid();
end $$;

create or replace function public._tier(p_r int) returns int language sql immutable as $$
  select case when p_r < 50 then 0 when p_r < 400 then 1 when p_r < 2000 then 2 when p_r < 6000 then 3 else 4 end
$$;

create or replace function public._circ(p_r int) returns int language sql stable as $$
  select count(*)::int from public.copies where r = p_r and owner is not null
$$;

create or replace function public._cote(p_r int, p_s int) returns int language plpgsql stable as $$
declare v_cap int; v_base numeric; k numeric := 1; sold boolean;
begin
  select cap into v_cap from public.words where r = p_r;
  v_base := (array[250,60,20,8,4])[public._tier(p_r)+1];
  if p_s = 1 then k := 3; elsif p_s <= 3 then k := 1.6; end if;
  if p_s = v_cap and p_s > 1 then k := k * 1.3; end if;
  sold := public._circ(p_r) >= v_cap;
  return greatest(1, round(v_base * power(60.0 / v_cap, 0.7) * k * (case when sold then 1.5 else 1 end)));
end $$;

create or replace function public._word(p_r int) returns text language sql stable as $$
  select word from public.words where r = p_r
$$;

create or replace function public._log(p_user uuid, p_txt text) returns void language sql as $$
  insert into public.activity(user_id, txt) values (p_user, p_txt)
$$;

create or replace function public._pkey(p text) returns text language sql immutable as $$
  select regexp_replace(
    translate(replace(replace(lower(p),'œ','oe'),'æ','ae'),
      'àâäáãåçéèêëíìîïñóòôöõúùûüýÿ', 'aaaaaaceeeeiiiinooooouuuuyy'),
    '[^a-z0-9_.-]', '', 'g')
$$;

-- recharge : 1 booster toutes les 20 minutes, 5 au maximum
create or replace function public._regen(p_id uuid) returns public.profiles language plpgsql as $$
declare p public.profiles; n int;
begin
  select * into p from public.profiles where id = p_id for update;
  if p.stock >= 5 then
    p.tick := now();
  else
    n := floor(extract(epoch from (now() - p.tick)) / 1200);
    if n > 0 then
      p.stock := least(5, p.stock + n);
      p.tick := case when p.stock >= 5 then now() else p.tick + make_interval(mins => 20 * n) end;
    end if;
  end if;
  update public.profiles set stock = p.stock, tick = p.tick where id = p_id;
  return p;
end $$;

create or replace function public._vitrine_drop(p_user uuid, p_r int, p_s int) returns void language sql as $$
  update public.profiles
     set vitrine = coalesce((select jsonb_agg(e) from jsonb_array_elements(vitrine) e
                             where not ((e->>0)::int = p_r and (e->>1)::int = p_s)), '[]'::jsonb)
   where id = p_user
$$;

-- donne un exemplaire à un nouveau propriétaire (vente ou échange)
create or replace function public._transfer(p_r int, p_s int, p_to uuid) returns void language plpgsql as $$
declare v_from uuid;
begin
  select owner into v_from from public.copies where r = p_r and s = p_s;
  if v_from is not null then perform public._vitrine_drop(v_from, p_r, p_s); end if;
  update public.copies set owner = p_to, escrow = false, owners = owners + 1, acquired_at = now()
   where r = p_r and s = p_s;
end $$;

-- ============ Compte ============

create or replace function public.get_me() returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); p public.profiles;
begin
  insert into public.profiles(id) values (uid) on conflict (id) do nothing;
  p := public._regen(uid);
  return to_jsonb(p) || jsonb_build_object('server_now', now());
end $$;

create or replace function public.register_pseudo(p_pseudo text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); v text := btrim(p_pseudo); k text; old text;
begin
  if char_length(v) < 3 then raise exception 'pseudo_short'; end if;
  if char_length(v) > 20 then raise exception 'pseudo_long'; end if;
  if v !~ '^[[:alnum:]_.-]+$' then raise exception 'pseudo_chars'; end if;
  k := public._pkey(v);
  if char_length(k) < 3 or k !~ '[a-z0-9]' then raise exception 'pseudo_short'; end if;
  insert into public.profiles(id) values (uid) on conflict (id) do nothing;
  if exists (select 1 from public.profiles where pseudo_key = k and id <> uid) then raise exception 'pseudo_taken'; end if;
  select pseudo into old from public.profiles where id = uid;
  begin
    update public.profiles set pseudo = v, pseudo_key = k where id = uid;
  exception when unique_violation then raise exception 'pseudo_taken';
  end;
  perform public._log(uid, case when old is null then 'Compte créé : bienvenue, ' || v || ' !' else 'Pseudo changé en ' || v || '.' end);
  return public.get_me();
end $$;

create or replace function public.reset_collection() returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me();
begin
  update public.copies set owner = null, escrow = false where owner = uid and not escrow;
  update public.profiles set ink = 0, stock = 5, tick = now(), opened = 0, vitrine = '[]'::jsonb where id = uid;
  perform public._log(uid, 'Collection remise à zéro.');
  return public.get_me();
end $$;

create or replace function public.set_vitrine(p_items jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); e jsonb; clean jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 6 then raise exception 'vitrine_invalid'; end if;
  for e in select * from jsonb_array_elements(p_items) loop
    if not exists (select 1 from public.copies where r = (e->>0)::int and s = (e->>1)::int and owner = uid and not escrow) then
      raise exception 'card_not_owned';
    end if;
    clean := clean || jsonb_build_array(jsonb_build_array((e->>0)::int, (e->>1)::int));
  end loop;
  update public.profiles set vitrine = clean where id = uid;
end $$;

create or replace function public.set_friend(p_friend uuid, p_add boolean) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me();
begin
  if p_friend = uid then return; end if;
  if p_add then
    update public.profiles set friends = array_append(array_remove(friends, p_friend), p_friend) where id = uid;
  else
    update public.profiles set friends = array_remove(friends, p_friend) where id = uid;
  end if;
end $$;

-- ============ Boosters ============

create or replace function public.open_booster() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := public._me(); p public.profiles;
  froms int[] := array[0,50,400,2000,6000]; tos int[] := array[50,400,2000,6000,12000];
  weights numeric[] := array[0.5,2.5,7,20,70];
  i int; t int; tries int; x numeric; tot numeric; v_r int; v_s int; v_cap int; picked int[] := '{}';
  had boolean; out jsonb := '[]'::jsonb; maxt int;
begin
  p := public._regen(uid);
  if p.pseudo is null then raise exception 'no_pseudo'; end if;
  if not p.is_admin then
    if p.stock <= 0 then raise exception 'no_booster'; end if;
    update public.profiles set stock = stock - 1, tick = case when stock >= 5 then now() else tick end where id = uid;
  end if;
  for i in 0..4 loop
    maxt := case when i = 4 then 3 else 4 end;          -- la 5e carte est au moins Peu commune
    tot := 0; for t in 0..maxt loop tot := tot + weights[t+1]; end loop;
    x := random() * tot; t := maxt;
    for j in 0..maxt loop x := x - weights[j+1]; if x < 0 then t := j; exit; end if; end loop;
    v_s := null;
    for tries in 0..39 loop
      if tries = 20 then t := least(4, t + 1); end if;
      v_r := froms[t+1] + floor(random() * (tos[t+1] - froms[t+1]))::int;
      if v_r = any(picked) then continue; end if;
      perform pg_advisory_xact_lock(424242, v_r);
      select cap into v_cap from public.words where r = v_r;
      if v_cap is null or public._circ(v_r) >= v_cap then continue; end if;
      select g into v_s from generate_series(1, v_cap) g
       where not exists (select 1 from public.copies c where c.r = v_r and c.s = g and c.owner is not null)
       order by random() limit 1;
      if v_s is null then continue; end if;
      had := exists (select 1 from public.copies where r = v_r and owner = uid);
      insert into public.copies(r, s, owner, first_owner, owners)
      values (v_r, v_s, uid, uid, 1)
      on conflict (r, s) do update set owner = uid, escrow = false, owners = public.copies.owners + 1, acquired_at = now();
      picked := picked || v_r;
      out := out || jsonb_build_array(jsonb_build_object('r', v_r, 's', v_s, 'dup', had));
      exit;
    end loop;
  end loop;
  update public.profiles set opened = opened + 1 where id = uid;
  return jsonb_build_object('cards', out, 'me', public.get_me());
end $$;

create or replace function public.buy_booster() returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me();
begin
  update public.profiles set ink = ink - 30, stock = stock + 1 where id = uid and ink >= 30;
  if not found then raise exception 'not_enough_ink'; end if;
  return public.get_me();
end $$;

create or replace function public.burn_copy(p_r int, p_s int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); gain int;
begin
  perform 1 from public.copies where r = p_r and s = p_s and owner = uid and not escrow for update;
  if not found then raise exception 'card_not_owned'; end if;
  gain := greatest(1, round(public._cote(p_r, p_s) / 2.0));
  perform public._vitrine_drop(uid, p_r, p_s);
  update public.copies set owner = null, escrow = false where r = p_r and s = p_s;
  update public.words set burned = burned + 1 where r = p_r;
  update public.profiles set ink = ink + gain where id = uid;
  perform public._log(uid, 'Tu as brûlé « ' || public._word(p_r) || ' » n° ' || p_s || ' (+' || gain || ' encre). Son numéro retourne dans la pioche.');
  return jsonb_build_object('gain', gain);
end $$;

-- ============ Marché ============

create or replace function public.list_card(p_r int, p_s int, p_kind text, p_price int, p_minutes int) returns uuid
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); v_id uuid;
begin
  if p_kind not in ('auction','trade') then raise exception 'bad_kind'; end if;
  if p_kind = 'auction' and p_minutes not in (5, 60, 1440) then raise exception 'bad_duration'; end if;
  update public.copies set escrow = true where r = p_r and s = p_s and owner = uid and not escrow;
  if not found then raise exception 'card_not_owned'; end if;
  perform public._vitrine_drop(uid, p_r, p_s);
  insert into public.listings(kind, seller, r, s, price, ends)
  values (p_kind, uid, p_r, p_s, greatest(1, coalesce(p_price, 1)),
          case when p_kind = 'auction' then now() + make_interval(mins => p_minutes) end)
  returning id into v_id;
  perform public._log(uid, 'Tu as mis « ' || public._word(p_r) || ' » n° ' || p_s ||
    case when p_kind = 'auction' then ' aux enchères à partir de ' || greatest(1, p_price) || ' encre.' else ' à l’échange.' end);
  return v_id;
end $$;

create or replace function public.place_bid(p_id uuid, p_amount int) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); l public.listings; v_min int; extra int;
begin
  select * into l from public.listings where id = p_id for update;
  if not found or l.kind <> 'auction' then raise exception 'listing_gone'; end if;
  if l.ends <= now() then raise exception 'auction_ended'; end if;
  if l.seller = uid then raise exception 'own_listing'; end if;
  v_min := case when l.bid > 0 then l.bid + greatest(1, ceil(l.bid * 0.05)::int) else l.price end;
  if p_amount < v_min then raise exception 'bid_too_low:%', v_min; end if;
  extra := case when l.bidder = uid then p_amount - l.bid else p_amount end;
  update public.profiles set ink = ink - extra where id = uid and ink >= extra;
  if not found then raise exception 'not_enough_ink'; end if;
  if l.bidder is not null and l.bidder <> uid then
    update public.profiles set ink = ink + l.bid where id = l.bidder;
    perform public._log(l.bidder, 'Ton enchère sur « ' || public._word(l.r) || ' » n° ' || l.s || ' a été dépassée : ' || l.bid || ' encre te reviennent.');
  end if;
  update public.listings
     set bid = p_amount, bidder = uid,
         ends = case when ends - now() < interval '30 seconds' then now() + interval '30 seconds' else ends end
   where id = p_id;
  perform public._log(uid, 'Tu as enchéri ' || p_amount || ' encre sur « ' || public._word(l.r) || ' » n° ' || l.s || '.');
end $$;

-- clôt les enchères terminées ; appelable par n'importe quel joueur connecté
create or replace function public.settle_auctions() returns int
language plpgsql security definer set search_path = public as $$
declare l public.listings; n int := 0;
begin
  for l in select * from public.listings where kind = 'auction' and ends <= now() for update skip locked loop
    if l.bidder is not null then
      perform public._transfer(l.r, l.s, l.bidder);
      update public.profiles set ink = ink + l.bid where id = l.seller;
      perform public._log(l.bidder, 'Tu as remporté « ' || public._word(l.r) || ' » n° ' || l.s || ' pour ' || l.bid || ' encre.');
      perform public._log(l.seller, '« ' || public._word(l.r) || ' » n° ' || l.s || ' est vendu ' || l.bid || ' encre.');
    else
      update public.copies set escrow = false where r = l.r and s = l.s;
      perform public._log(l.seller, 'Aucune enchère sur « ' || public._word(l.r) || ' » n° ' || l.s || ' : la carte revient dans ta collection.');
    end if;
    delete from public.listings where id = l.id;
    n := n + 1;
  end loop;
  return n;
end $$;

-- retire une vente (vendeur) ou refuse une proposition directe (destinataire)
create or replace function public.cancel_listing(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); l public.listings; o public.offers;
begin
  select * into l from public.listings where id = p_id for update;
  if not found then raise exception 'listing_gone'; end if;
  if not (l.seller = uid or (l.kind = 'direct' and l.to_user = uid)) then raise exception 'not_allowed'; end if;
  if l.kind = 'auction' and l.bidder is not null then raise exception 'has_bids'; end if;
  for o in select * from public.offers where listing_id = p_id loop
    update public.copies set escrow = false where r = o.r and s = o.s;
    perform public._log(o.by_user, 'La vente de « ' || public._word(l.r) || ' » a été retirée : « ' || public._word(o.r) || ' » n° ' || o.s || ' te revient.');
  end loop;
  update public.copies set escrow = false where r = l.r and s = l.s;
  if l.kind = 'direct' and l.to_user = uid then
    perform public._log(l.seller, 'Échange refusé : « ' || public._word(l.r) || ' » n° ' || l.s || ' te revient.');
    perform public._log(uid, 'Tu as refusé l’échange contre « ' || public._word(l.want_r) || ' » n° ' || l.want_s || '.');
  else
    perform public._log(uid, 'Tu as retiré « ' || public._word(l.r) || ' » n° ' || l.s || '.');
  end if;
  delete from public.listings where id = p_id;
end $$;

create or replace function public.make_offer(p_listing uuid, p_r int, p_s int) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); l public.listings;
begin
  select * into l from public.listings where id = p_listing for update;
  if not found or l.kind <> 'trade' then raise exception 'listing_gone'; end if;
  if l.seller = uid then raise exception 'own_listing'; end if;
  if exists (select 1 from public.offers where listing_id = p_listing and by_user = uid) then raise exception 'already_offered'; end if;
  update public.copies set escrow = true where r = p_r and s = p_s and owner = uid and not escrow;
  if not found then raise exception 'card_not_owned'; end if;
  perform public._vitrine_drop(uid, p_r, p_s);
  insert into public.offers(listing_id, by_user, r, s) values (p_listing, uid, p_r, p_s);
  perform public._log(uid, 'Tu proposes « ' || public._word(p_r) || ' » n° ' || p_s || ' en échange de « ' || public._word(l.r) || ' ».');
end $$;

create or replace function public.withdraw_offer(p_offer uuid) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); o public.offers;
begin
  select * into o from public.offers where id = p_offer and by_user = uid for update;
  if not found then raise exception 'offer_gone'; end if;
  update public.copies set escrow = false where r = o.r and s = o.s;
  delete from public.offers where id = p_offer;
  perform public._log(uid, 'Tu as retiré ton offre « ' || public._word(o.r) || ' » n° ' || o.s || '.');
end $$;

create or replace function public.accept_offer(p_offer uuid) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); o public.offers; l public.listings; x public.offers;
begin
  select * into o from public.offers where id = p_offer;
  if not found then raise exception 'offer_gone'; end if;
  select * into l from public.listings where id = o.listing_id for update;
  if not found or l.seller <> uid then raise exception 'not_allowed'; end if;
  perform public._transfer(l.r, l.s, o.by_user);
  perform public._transfer(o.r, o.s, uid);
  for x in select * from public.offers where listing_id = l.id and id <> o.id loop
    update public.copies set escrow = false where r = x.r and s = x.s;
    perform public._log(x.by_user, 'L’échange pour « ' || public._word(l.r) || ' » s’est conclu avec quelqu’un d’autre : « ' || public._word(x.r) || ' » n° ' || x.s || ' te revient.');
  end loop;
  delete from public.listings where id = l.id;
  perform public._log(uid, 'Échange conclu : tu donnes « ' || public._word(l.r) || ' » n° ' || l.s || ' et reçois « ' || public._word(o.r) || ' » n° ' || o.s || '.');
  perform public._log(o.by_user, 'Échange accepté : tu reçois « ' || public._word(l.r) || ' » n° ' || l.s || ' contre « ' || public._word(o.r) || ' » n° ' || o.s || '.');
end $$;

-- ============ Échanges directs entre amis ============

create or replace function public.propose_direct(p_to uuid, p_give_r int, p_give_s int, p_want_r int, p_want_s int) returns uuid
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); v_id uuid;
begin
  if p_to = uid then raise exception 'not_allowed'; end if;
  if not exists (select 1 from public.copies where r = p_want_r and s = p_want_s and owner = p_to and not escrow) then raise exception 'card_gone'; end if;
  update public.copies set escrow = true where r = p_give_r and s = p_give_s and owner = uid and not escrow;
  if not found then raise exception 'card_not_owned'; end if;
  perform public._vitrine_drop(uid, p_give_r, p_give_s);
  insert into public.listings(kind, seller, r, s, to_user, want_r, want_s)
  values ('direct', uid, p_give_r, p_give_s, p_to, p_want_r, p_want_s) returning id into v_id;
  perform public._log(uid, 'Tu proposes « ' || public._word(p_give_r) || ' » n° ' || p_give_s || ' contre « ' || public._word(p_want_r) || ' » n° ' || p_want_s || '.');
  return v_id;
end $$;

create or replace function public.accept_direct(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := public._me(); l public.listings;
begin
  select * into l from public.listings where id = p_id and kind = 'direct' for update;
  if not found or l.to_user <> uid then raise exception 'listing_gone'; end if;
  perform 1 from public.copies where r = l.want_r and s = l.want_s and owner = uid and not escrow for update;
  if not found then raise exception 'card_gone'; end if;
  perform public._transfer(l.want_r, l.want_s, l.seller);
  perform public._transfer(l.r, l.s, uid);
  delete from public.listings where id = p_id;
  perform public._log(uid, 'Échange conclu : tu donnes « ' || public._word(l.want_r) || ' » n° ' || l.want_s || ' et reçois « ' || public._word(l.r) || ' » n° ' || l.s || '.');
  perform public._log(l.seller, 'Échange accepté : tu reçois « ' || public._word(l.want_r) || ' » n° ' || l.want_s || ' contre « ' || public._word(l.r) || ' » n° ' || l.s || '.');
end $$;

-- ============ Droits ============

revoke all on function public._me(), public._tier(int), public._circ(int), public._cote(int,int), public._word(int),
  public._log(uuid,text), public._pkey(text), public._regen(uuid), public._vitrine_drop(uuid,int,int),
  public._transfer(int,int,uuid) from public, anon, authenticated;
grant execute on function public._pkey(text) to authenticated;

revoke all on function public.get_me(), public.register_pseudo(text), public.reset_collection(), public.set_vitrine(jsonb),
  public.set_friend(uuid,boolean), public.open_booster(), public.buy_booster(), public.burn_copy(int,int),
  public.list_card(int,int,text,int,int), public.place_bid(uuid,int), public.settle_auctions(), public.cancel_listing(uuid),
  public.make_offer(uuid,int,int), public.withdraw_offer(uuid), public.accept_offer(uuid),
  public.propose_direct(uuid,int,int,int,int), public.accept_direct(uuid) from public, anon;
grant execute on function public.get_me(), public.register_pseudo(text), public.reset_collection(), public.set_vitrine(jsonb),
  public.set_friend(uuid,boolean), public.open_booster(), public.buy_booster(), public.burn_copy(int,int),
  public.list_card(int,int,text,int,int), public.place_bid(uuid,int), public.settle_auctions(), public.cancel_listing(uuid),
  public.make_offer(uuid,int,int), public.withdraw_offer(uuid), public.accept_offer(uuid),
  public.propose_direct(uuid,int,int,int,int), public.accept_direct(uuid) to authenticated;

grant execute on function public.words_list() to anon, authenticated;

-- ============ Temps réel ============

do $$
declare t text;
begin
  foreach t in array array['copies','listings','offers','profiles','activity','words'] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception when others then null;   -- déjà ajoutée, ou publication absente
    end;
  end loop;
end $$;
