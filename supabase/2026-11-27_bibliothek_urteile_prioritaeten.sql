-- BAL – Erweiterung 27.11.2026
-- Bibliothek (GEW-Broschüren u. a.), Volltext für die KI, Urteile & Klagen,
-- Prioritäten-Abstimmung, Nickname-Regel im Forum, KI-Suche mit Quellen.

-- ---------- Hilfsfunktionen ----------
create or replace function public.bal_aktiv() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and mitglied_status = 'aktiv')
$$;
create or replace function public.bal_funktion() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and mitglied_status = 'aktiv'
                 and (is_admin or funktion is not null))
$$;
revoke all on function public.bal_aktiv() from public, anon;
revoke all on function public.bal_funktion() from public, anon;
grant execute on function public.bal_aktiv() to authenticated;
grant execute on function public.bal_funktion() to authenticated;

-- ---------- Bibliothek ----------
create table if not exists public.bibliothek (
  id bigint generated always as identity primary key,
  titel text not null check (char_length(titel) between 3 and 300),
  art text not null default 'Broschüre',
  herausgeber text not null default 'GEW',
  kategorie text not null default 'Allgemein',
  bundesland text,                       -- null = bundesweit
  erschienen text,
  beschreibung text check (beschreibung is null or char_length(beschreibung) <= 2000),
  url text check (url is null or url ~* '^https?://'),
  datei_pfad text,
  datei_name text,
  ki_aktiv boolean not null default true,
  abschnitte_anzahl int not null default 0,
  erstellt_von uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.bibliothek enable row level security;
create policy bib_lesen on public.bibliothek for select to authenticated using (public.bal_aktiv());
create policy bib_neu on public.bibliothek for insert to authenticated with check (public.bal_funktion());
create policy bib_aendern on public.bibliothek for update to authenticated using (public.bal_funktion()) with check (public.bal_funktion());
create policy bib_loeschen on public.bibliothek for delete to authenticated using (public.bal_funktion());

create table if not exists public.dokument_abschnitte (
  id bigint generated always as identity primary key,
  dokument_id bigint not null references public.bibliothek(id) on delete cascade,
  nr int not null,
  seite int,
  text text not null check (char_length(text) <= 4000),
  fts tsvector generated always as (to_tsvector('german'::regconfig, text)) stored
);
create index if not exists dokument_abschnitte_fts on public.dokument_abschnitte using gin (fts);
create index if not exists dokument_abschnitte_dok on public.dokument_abschnitte (dokument_id);
alter table public.dokument_abschnitte enable row level security;
-- Mitglieder lesen den Rohtext nicht direkt; die KI greift über ki_suche() zu.
create policy abs_lesen on public.dokument_abschnitte for select to authenticated using (public.bal_funktion());
create policy abs_neu on public.dokument_abschnitte for insert to authenticated with check (public.bal_funktion());
create policy abs_loeschen on public.dokument_abschnitte for delete to authenticated using (public.bal_funktion());

-- Dateien (nur eigene Dokumente oder mit Erlaubnis des Herausgebers)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('bibliothek', 'bibliothek', false, 52428800, array['application/pdf'])
on conflict (id) do nothing;
create policy bib_datei_lesen on storage.objects for select to authenticated
  using (bucket_id = 'bibliothek' and public.bal_aktiv());
create policy bib_datei_neu on storage.objects for insert to authenticated
  with check (bucket_id = 'bibliothek' and public.bal_funktion());
create policy bib_datei_loeschen on storage.objects for delete to authenticated
  using (bucket_id = 'bibliothek' and public.bal_funktion());

-- ---------- Urteile & Klagen ----------
create table if not exists public.urteile (
  id bigint generated always as identity primary key,
  art text not null default 'Urteil' check (art in ('Urteil','Beschluss','Vergleich','Klage (laufend)','Klage (beendet)')),
  gericht text not null,
  instanz text not null default 'BAG' check (instanz in ('ArbG','LAG','BAG','EuGH','BVerfG','Sonstige')),
  datum date,
  aktenzeichen text,
  thema text not null,
  titel text not null check (char_length(titel) between 5 and 300),
  kurz text not null check (char_length(kurz) <= 3000),
  bedeutung text check (bedeutung is null or char_length(bedeutung) <= 3000),
  ergebnis text not null default 'grundsatz'
    check (ergebnis in ('gewonnen','verloren','teilweise','vergleich','offen','grundsatz')),
  bundesland text,
  url text check (url is null or url ~* '^https?://'),
  quelle text,
  klaerung_id bigint references public.klaerungsfragen(id) on delete set null,
  ki_aktiv boolean not null default true,
  geprueft boolean not null default false,
  erstellt_von uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  fts tsvector generated always as (to_tsvector('german'::regconfig,
    coalesce(titel,'') || ' ' || coalesce(kurz,'') || ' ' || coalesce(bedeutung,'') || ' ' ||
    coalesce(thema,'') || ' ' || coalesce(gericht,'') || ' ' || coalesce(aktenzeichen,''))) stored
);
create index if not exists urteile_fts on public.urteile using gin (fts);
alter table public.urteile enable row level security;
create policy urt_lesen on public.urteile for select to authenticated using (public.bal_aktiv());
create policy urt_neu on public.urteile for insert to authenticated
  with check (public.bal_aktiv() and erstellt_von = auth.uid() and (not geprueft or public.bal_funktion()));
create policy urt_aendern on public.urteile for update to authenticated
  using (public.bal_funktion() or (erstellt_von = auth.uid() and not geprueft))
  with check (public.bal_funktion() or (erstellt_von = auth.uid() and not geprueft));
create policy urt_loeschen on public.urteile for delete to authenticated
  using (public.bal_funktion() or (erstellt_von = auth.uid() and not geprueft));

-- ---------- Prioritäten: 10 Punkte pro Mitglied, max. 5 pro Thema ----------
create table if not exists public.prio_stimmen (
  frage_id bigint not null references public.klaerungsfragen(id) on delete cascade,
  mitglied_id uuid not null references public.profiles(id) on delete cascade default auth.uid(),
  punkte smallint not null check (punkte between 1 and 5),
  updated_at timestamptz not null default now(),
  primary key (frage_id, mitglied_id)
);
alter table public.prio_stimmen enable row level security;
create policy prio_eigene on public.prio_stimmen for select to authenticated using (mitglied_id = auth.uid());

create or replace function public.prio_setzen(p_frage bigint, p_punkte int) returns void
language plpgsql security definer set search_path = public as $$
declare v_sum int; v_status text;
begin
  if not bal_aktiv() then raise exception 'Nur für aktive Mitglieder'; end if;
  if p_punkte < 0 or p_punkte > 5 then raise exception 'Pro Thema sind 0 bis 5 Punkte möglich'; end if;
  perform pg_advisory_xact_lock(hashtext('prio' || auth.uid()::text));
  select status into v_status from klaerungsfragen where id = p_frage;
  if v_status is null then raise exception 'Thema nicht gefunden'; end if;
  if p_punkte = 0 then
    delete from prio_stimmen where frage_id = p_frage and mitglied_id = auth.uid(); return;
  end if;
  if v_status = 'erledigt' then raise exception 'Erledigte Themen bekommen keine Punkte mehr'; end if;
  select coalesce(sum(s.punkte), 0) into v_sum
    from prio_stimmen s join klaerungsfragen k on k.id = s.frage_id
   where s.mitglied_id = auth.uid() and s.frage_id <> p_frage and k.status <> 'erledigt';
  if v_sum + p_punkte > 10 then
    raise exception 'Du hast nur noch % Punkte frei', 10 - v_sum;
  end if;
  insert into prio_stimmen (frage_id, mitglied_id, punkte) values (p_frage, auth.uid(), p_punkte)
  on conflict (frage_id, mitglied_id) do update set punkte = excluded.punkte, updated_at = now();
end $$;

create or replace function public.prio_ergebnis()
returns table (frage_id bigint, punkte bigint, stimmen bigint, punkte_angestellt bigint)
language sql stable security definer set search_path = public as $$
  select s.frage_id::bigint, sum(s.punkte)::bigint, count(*)::bigint,
         coalesce(sum(s.punkte) filter (where p.beschaeftigung = 'angestellt'), 0)::bigint
    from prio_stimmen s join profiles p on p.id = s.mitglied_id
   where bal_aktiv() and p.mitglied_status = 'aktiv'
   group by s.frage_id
$$;
revoke all on function public.prio_setzen(bigint, int) from public, anon;
revoke all on function public.prio_ergebnis() from public, anon;
grant execute on function public.prio_setzen(bigint, int) to authenticated;
grant execute on function public.prio_ergebnis() to authenticated;

-- ---------- Forum: Nickname darf nicht den Nachnamen enthalten ----------
create or replace function public.nickname_pruefen() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_nach text;
begin
  select nachname into v_nach from mitglieder_privat where id = new.id;
  if v_nach is not null and char_length(trim(v_nach)) >= 3
     and position(lower(trim(v_nach)) in lower(new.anzeigename)) > 0 then
    raise exception 'Bitte wähle einen Nickname ohne deinen echten Namen.' using errcode = 'check_violation';
  end if;
  return new;
end $$;
drop trigger if exists profiles_nickname on public.profiles;
create trigger profiles_nickname before update of anzeigename on public.profiles
  for each row when (new.anzeigename is distinct from old.anzeigename)
  execute function public.nickname_pruefen();

-- ---------- KI: Suche über alle Quellen ----------
create or replace function public.ki_suche(p_frage text, p_anzahl int default 8)
returns table (typ text, ref_id bigint, titel text, auszug text, quelle text, url text, seite int, rang float8)
language sql stable security definer set search_path = public as $$
  with q as (
    select case when count(*) = 0 then null
                else to_tsquery('simple', string_agg(quote_literal(u.lexeme), ' | ')) end as tq
      from unnest(to_tsvector('german'::regconfig, left(coalesce(p_frage, ''), 2000))) as u(lexeme, positions, weights)
  ), treffer as (
    select 'wissen'::text, w.id::bigint, w.frage, w.antwort,
           'BAL-Wissen' || coalesce(': ' || w.kategorie, '') || coalesce(' (Quellen: ' || w.quellen || ')', ''),
           null::text, null::int,
           ts_rank_cd(to_tsvector('german'::regconfig, w.frage || ' ' || w.antwort || ' ' || coalesce(w.quellen, '')), q.tq, 1)::float8 * 1.2
      from wissen w, q
     where to_tsvector('german'::regconfig, w.frage || ' ' || w.antwort || ' ' || coalesce(w.quellen, '')) @@ q.tq
    union all
    select 'klaerung', k.id::bigint, 'Klärungsfrage: ' || k.titel,
           concat_ws(E'\n', k.kurz, k.rechtslage, 'Status: ' || k.status),
           'BAL-Klärungsliste Nr. ' || k.id, null, null,
           ts_rank_cd(to_tsvector('german'::regconfig, k.titel || ' ' || coalesce(k.kurz, '') || ' ' || coalesce(k.rechtslage, '')), q.tq, 1)::float8
      from klaerungsfragen k, q
     where to_tsvector('german'::regconfig, k.titel || ' ' || coalesce(k.kurz, '') || ' ' || coalesce(k.rechtslage, '')) @@ q.tq
    union all
    select 'urteil', u.id, u.titel,
           concat_ws(E'\n', u.kurz, 'Bedeutung: ' || u.bedeutung, 'Ergebnis aus Sicht der Lehrkraft: ' || u.ergebnis),
           concat_ws(', ', u.gericht, u.art || coalesce(' vom ' || to_char(u.datum, 'DD.MM.YYYY'), ''), u.aktenzeichen),
           u.url, null, ts_rank_cd(u.fts, q.tq, 1)::float8 * 1.1
      from urteile u, q
     where u.ki_aktiv and u.fts @@ q.tq
    union all
    select 'bibliothek', b.id, b.titel, concat_ws(E'\n', b.beschreibung, 'Art: ' || b.art),
           b.herausgeber || ': ' || b.titel || coalesce(' (' || b.erschienen || ')', ''), b.url, null,
           ts_rank_cd(to_tsvector('german'::regconfig, b.titel || ' ' || coalesce(b.beschreibung, '') || ' ' || b.kategorie), q.tq, 1)::float8 * 0.8
      from bibliothek b, q
     where b.ki_aktiv and to_tsvector('german'::regconfig, b.titel || ' ' || coalesce(b.beschreibung, '') || ' ' || b.kategorie) @@ q.tq
    union all
    select 'dokument', b.id, b.titel, a.text,
           b.herausgeber || ': ' || b.titel || coalesce(', S. ' || a.seite, ''), b.url, a.seite,
           ts_rank_cd(a.fts, q.tq, 1)::float8
      from dokument_abschnitte a join bibliothek b on b.id = a.dokument_id, q
     where b.ki_aktiv and a.fts @@ q.tq
  )
  select * from treffer t(typ, ref_id, titel, auszug, quelle, url, seite, rang)
   where public.bal_aktiv()
   order by rang desc
   limit greatest(1, least(coalesce(p_anzahl, 8), 15))
$$;

create or replace function public.ki_statistik() returns json
language sql stable security definer set search_path = public as $$
  select case when bal_aktiv() then json_build_object(
    'wissen', (select count(*) from wissen),
    'klaerung', (select count(*) from klaerungsfragen),
    'urteile', (select count(*) from urteile where ki_aktiv),
    'dokumente', (select count(*) from bibliothek where ki_aktiv),
    'abschnitte', (select count(*) from dokument_abschnitte a join bibliothek b on b.id = a.dokument_id where b.ki_aktiv)
  ) end
$$;
revoke all on function public.ki_suche(text, int) from public, anon;
revoke all on function public.ki_statistik() from public, anon;
grant execute on function public.ki_suche(text, int) to authenticated;
grant execute on function public.ki_statistik() to authenticated;
