-- Guardar shorts (Ideas), además de me gusta.
-- NO aplicada a producción (proyecto xxzjuzuouobfzbezuwxs). Hay que correrla a mano.
--
-- Mismo patrón que set_idea_like: columnas en idea_video_interactions y una
-- RPC security definer que solo escribe la fila de auth.uid(). La tabla ya
-- tiene RLS de lectura propia y no tiene políticas de escritura: el cliente
-- no puede insertar ni actualizar filas ajenas (ni las suyas) por REST.
-- Así no se abre un camino para falsificar view_count o liked.

alter table public.idea_video_interactions
  add column if not exists saved boolean not null default false,
  add column if not exists saved_at timestamptz;

comment on column public.idea_video_interactions.saved is
  'El usuario guardó el short para volver a verlo. Independiente de liked.';
comment on column public.idea_video_interactions.saved_at is
  'Cuándo se guardó. Null si saved es false. Ordena la lista Guardados.';

create index if not exists idea_video_interactions_user_saved_at
  on public.idea_video_interactions (user_id, saved_at desc)
  where saved;

create index if not exists idea_video_interactions_user_liked_at
  on public.idea_video_interactions (user_id, liked_at desc)
  where liked;

-- La política de lectura propia ya existe ("Users read own idea interactions").
-- Se vuelve a declarar por si esta migración corre en una base que aún no la tiene.
alter table public.idea_video_interactions enable row level security;

drop policy if exists "Users read own idea interactions" on public.idea_video_interactions;
create policy "Users read own idea interactions"
  on public.idea_video_interactions
  for select
  to authenticated
  using (auth.uid() = user_id);

create or replace function public.set_idea_save(p_video_id uuid, p_saved boolean)
returns boolean
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  if not exists (
    select 1 from public.idea_videos where id = p_video_id and is_published
  ) then
    raise exception 'idea_video_not_found' using errcode = 'P0002';
  end if;
  insert into public.idea_video_interactions (user_id, video_id, saved, saved_at)
  values (
    v_uid,
    p_video_id,
    coalesce(p_saved, false),
    case when p_saved then now() end
  )
  on conflict (user_id, video_id) do update
    set saved = excluded.saved,
        saved_at = excluded.saved_at,
        last_seen_at = now();
  return coalesce(p_saved, false);
end
$function$;

revoke all on function public.set_idea_save(uuid, boolean) from public, anon;
grant execute on function public.set_idea_save(uuid, boolean) to authenticated, service_role;

-- Un guardado también es gusto, más débil que un me gusta.
-- Me gusta suma 3. Guardar suma 1.5: más que verlo completo (1) y menos que
-- un me gusta o que "Ver el zap" (4 por toque). Guardar un libro ya suma en
-- este mismo perfil (CTE saved, +2); un short guardado no puede quedar mudo.
-- Si además lo saltó (ratio < 0.2, -2), el guardado deja la señal casi en cero.
-- Va antes de get_idea_feed: esa función llama a get_user_taste al crearse.
create or replace function public.get_user_taste()
returns table (
  kind text,
  slug text,
  name text,
  score double precision,
  s_libros double precision,
  s_ideas double precision,
  n integer,
  s_busquedas double precision
)
language sql
stable
set search_path to 'public'
as $function$
  with me as (select auth.uid() as uid),
  prog as (
    select p.book_id,
           case when bool_or(p.is_completed) then 8.0
                else 2.0 + 4.0 * coalesce(max(p.progress_percent), 0) / 100.0 end as sig,
           max(coalesce(p.completed_at, p.updated_at, p.created_at)) as ts
    from public.user_progress p where p.user_id = (select uid from me) group by p.book_id
  ),
  saved as (
    select s.book_id, 2.0 as sig, max(s.created_at) as ts
    from public.user_saved_books s where s.user_id = (select uid from me) group by s.book_id
  ),
  rated as (
    select r.book_id, (max(r.rating) - 3) * 2.0 as sig, max(coalesce(r.updated_at, r.created_at)) as ts
    from public.book_user_ratings r
    where r.user_id = (select uid from me) and r.deleted_at is null group by r.book_id
  ),
  libros as (
    select b.id as book_id, c.slug as cat,
           ( (coalesce(pr.sig, 0) + coalesce(sv.sig, 0) + coalesce(rt.sig, 0))
             * power(0.85, row_number() over (
                 order by greatest(pr.ts, sv.ts, rt.ts) desc nulls last, b.id) - 1) )::double precision as w
    from public.books b
    join public.categories c on c.id = b.category_id
    left join prog pr on pr.book_id = b.id
    left join saved sv on sv.book_id = b.id
    left join rated rt on rt.book_id = b.id
    where pr.book_id is not null or sv.book_id is not null or rt.book_id is not null
  ),
  ideas as (
    select v.categories, v.topics,
      ( ( (case when i.liked then 3 else 0 end)
          + (case when i.saved then 1.5 else 0 end)
          + least(i.zap_taps, 3) * 4
          + (case when i.max_watch_ratio >= 0.9 then 1
                  when i.view_count > 0 and i.max_watch_ratio < 0.2 then -2
                  else 0 end) )
        * power(0.92, row_number() over (
            order by greatest(i.last_seen_at, i.liked_at, i.saved_at) desc nulls last, i.video_id) - 1)
      )::double precision as w
    from public.idea_video_interactions i
    join public.idea_videos v on v.id = i.video_id
    where i.user_id = (select uid from me)
  ),
  busq as (
    select e.book_id, lower(public.unaccent(e.query)) as q,
           ((case when e.book_id is not null then 3.0 else 1.5 end)
             * power(0.85, row_number() over (order by e.created_at desc, e.id desc) - 1))::double precision as w
    from public.book_search_events e
    where e.user_id = (select uid from me) and e.created_at > now() - interval '180 days'
    order by e.created_at desc, e.id desc limit 200
  ),
  ev as (
    select 'categoria' as kind, l.cat as slug, l.w, 'libros' as src from libros l
    union all
    select 'tema', t.slug, l.w, 'libros'
      from libros l join public.book_tags bt on bt.book_id = l.book_id
      join public.tags t on t.id = bt.tag_id and t.deleted_at is null
    union all
    select 'categoria', c, x.w, 'ideas' from ideas x, unnest(x.categories) as c
    union all
    select 'tema', t, x.w, 'ideas' from ideas x, unnest(x.topics) as t
    union all
    select 'categoria', c.slug, s.w, 'busquedas'
      from busq s join public.books b on b.id = s.book_id join public.categories c on c.id = b.category_id
    union all
    select 'tema', t.slug, s.w, 'busquedas'
      from busq s join public.book_tags bt on bt.book_id = s.book_id
      join public.tags t on t.id = bt.tag_id and t.deleted_at is null
    union all
    select 'categoria', c.slug, s.w, 'busquedas'
      from busq s join public.categories c
        on lower(public.unaccent(c.name)) = s.q or (char_length(s.q) >= 5 and lower(public.unaccent(c.name)) like s.q || '%')
      where s.book_id is null
    union all
    select 'tema', t.slug, s.w, 'busquedas'
      from busq s join public.tags t
        on t.deleted_at is null
       and (lower(public.unaccent(t.name)) = s.q or (char_length(s.q) >= 5 and lower(public.unaccent(t.name)) like s.q || '%'))
      where s.book_id is null
  )
  select ev.kind, ev.slug,
         coalesce(max(c.name), max(t.name), ev.slug) as name,
         sum(ev.w) as score,
         coalesce(sum(ev.w) filter (where ev.src = 'libros'), 0) as s_libros,
         coalesce(sum(ev.w) filter (where ev.src = 'ideas'), 0) as s_ideas,
         count(*)::int as n,
         coalesce(sum(ev.w) filter (where ev.src = 'busquedas'), 0) as s_busquedas
  from ev
  left join public.categories c on ev.kind = 'categoria' and c.slug = ev.slug
  left join public.tags t on ev.kind = 'tema' and t.slug = ev.slug
  group by ev.kind, ev.slug
  order by ev.kind, score desc;
$function$;

revoke all on function public.get_user_taste() from public, anon;
grant execute on function public.get_user_taste() to authenticated, service_role;

-- El feed tiene que devolver saved para pintar el botón al volver a un short.
-- Cambiar el RETURNS TABLE obliga a recrear la función. saved va al final
-- para no mover las columnas que ya leen las apps publicadas.
drop function if exists public.get_idea_feed(integer, uuid[], boolean);

create function public.get_idea_feed(
  p_limit integer default 8,
  p_exclude uuid[] default '{}'::uuid[],
  p_concepts boolean default false
)
returns table (
  id uuid,
  slug text,
  book_id uuid,
  idea_n integer,
  title text,
  category text,
  topics text[],
  format text,
  kind text,
  duration_s numeric,
  video_path text,
  poster_path text,
  source_note text,
  book_title text,
  book_author text,
  book_cover_url text,
  liked boolean,
  seen boolean,
  score double precision,
  category_name text,
  saved boolean
)
language sql
set search_path to 'public'
as $function$
  with recursive me as (select auth.uid() as uid),
  taste as materialized (select * from public.get_user_taste()),
  cat as (select tt.slug as c, tt.score as s, tt.n, max(tt.score) over () as smax
          from taste tt where tt.kind = 'categoria'),
  top as (select tt.slug as t, tt.score as s from taste tt where tt.kind = 'tema'),
  scored as (
    select v.id, v.slug, v.book_id, v.idea_n, v.title, v.category, v.categories, v.topics, v.format, v.kind,
           v.duration_s, v.video_path, v.poster_path, v.source_note,
           b.title as book_title, b.author as book_author, b.cover_url as book_cover_url,
           coalesce(i.liked, false) as liked, coalesce(i.view_count, 0) > 0 as seen,
           ( coalesce(ca.afin, 0)
             + coalesce(ca.explora, 0)
             + 2 * coalesce(tp.s, 0) / (abs(coalesce(tp.s, 0)) + 3)
             + (case when coalesce(i.view_count, 0) = 0 then 6 else -4 * least(i.view_count, 5) end)
             + random() * 3 )::double precision as s0,
           cg.name as category_name,
           coalesce(i.saved, false) as saved
    from public.idea_videos v
    left join public.books b on b.id = v.book_id
    left join public.categories cg on cg.slug = v.category
    left join public.idea_video_interactions i on i.video_id = v.id and i.user_id = (select uid from me)
    left join lateral (
      select sum(x.f * (case x.k when 1 then 1.0 when 2 then 0.5 else 0.25 end)) as afin,
             case when bool_or(x.s > 0 and x.n <= 2 and x.s >= 0.5 * x.smax) then 1.5 else 0 end as explora
      from (select 4 * cat.s / (abs(cat.s) + 3) as f, cat.s, cat.n, cat.smax,
                   row_number() over (order by 4 * cat.s / (abs(cat.s) + 3) desc) as k
            from cat where cat.c = any(v.categories)) x
    ) ca on true
    left join lateral (select sum(top.s) as s from top where top.t = any(v.topics)) tp on true
    where v.is_published = true
      and not (v.id = any(coalesce(p_exclude, '{}')))
      and (case when v.book_id is null
                then coalesce(p_concepts, false) and v.kind = 'concepto'
                else b.id is not null and b.is_published = true and b.deleted_at is null end)
  ),
  pick as (
    (select 1 as step, array[sc.id] as ids, sc.categories as cats, array[sc.book_id] as books,
            sc.id as pid, sc.s0 as pscore
     from scored sc order by sc.s0 desc limit 1)
    union all
    select p.step + 1, p.ids || n.nid, p.cats || n.ncats, p.books || n.nbook, n.nid, n.nscore
    from pick p
    cross join lateral (
      select sc.id as nid, sc.categories as ncats, sc.book_id as nbook,
             sc.s0 - 3.0 * (select count(*) from unnest(p.cats) pc where pc = any(sc.categories))::double precision
                         / greatest(cardinality(sc.categories), 1)
                   - 1.0 * (select count(*) from unnest(p.books) pb where pb = sc.book_id) as nscore
      from scored sc where not (sc.id = any(p.ids))
      order by 4 desc limit 1
    ) n
    where p.step < greatest(1, least(coalesce(p_limit, 8), 30))
  )
  select d.id, d.slug, d.book_id, d.idea_n, d.title, d.category, d.topics, d.format, d.kind, d.duration_s,
         d.video_path, d.poster_path, d.source_note, d.book_title, d.book_author, d.book_cover_url,
         d.liked, d.seen, p.pscore, d.category_name, d.saved
  from pick p join scored d on d.id = p.pid
  order by p.step;
$function$;

revoke all on function public.get_idea_feed(integer, uuid[], boolean) from public, anon;
grant execute on function public.get_idea_feed(integer, uuid[], boolean) to authenticated, service_role;

-- Lista de shorts guardados o con me gusta, el más reciente primero.
-- p_which: 'saved' | 'liked'. Misma forma que get_idea_feed, más marked_at.
create or replace function public.list_my_idea_videos(p_which text)
returns table (
  id uuid,
  slug text,
  book_id uuid,
  idea_n integer,
  title text,
  category text,
  topics text[],
  format text,
  kind text,
  duration_s numeric,
  video_path text,
  poster_path text,
  source_note text,
  book_title text,
  book_author text,
  book_cover_url text,
  liked boolean,
  seen boolean,
  score double precision,
  category_name text,
  saved boolean,
  marked_at timestamptz
)
language plpgsql
stable
security invoker
set search_path to 'public'
as $function$
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  if p_which is null or p_which not in ('saved', 'liked') then
    raise exception 'idea_list_kind' using errcode = '22023';
  end if;

  return query
  select
    v.id,
    v.slug,
    v.book_id,
    v.idea_n,
    v.title,
    v.category,
    v.topics,
    v.format,
    v.kind,
    v.duration_s,
    v.video_path,
    v.poster_path,
    v.source_note,
    b.title,
    b.author,
    b.cover_url,
    i.liked,
    i.view_count > 0,
    0::double precision,
    coalesce(cg.name, ''),
    i.saved,
    case when p_which = 'saved' then i.saved_at else i.liked_at end
  from public.idea_video_interactions i
  join public.idea_videos v on v.id = i.video_id and v.is_published
  left join public.books b on b.id = v.book_id
  left join public.categories cg on cg.slug = v.category
  where i.user_id = auth.uid()
    and (
      (p_which = 'saved' and i.saved)
      or (p_which = 'liked' and i.liked)
    )
  order by
    case when p_which = 'saved' then i.saved_at else i.liked_at end desc nulls last,
    v.id;
end
$function$;

revoke all on function public.list_my_idea_videos(text) from public, anon;
grant execute on function public.list_my_idea_videos(text) to authenticated, service_role;
