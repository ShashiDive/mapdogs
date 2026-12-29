-- =====================================================================
-- Mapdogs build step 8: location step, complete spec (29 December 2026)
--
-- Run this ONCE in Supabase > SQL Editor, after scripts 01 to 05.
-- It keeps every existing sighting.
--
-- What it changes:
--   * Location sources are now exif, google_link, admin and live (camera
--     photos), or empty when there is only a description. Older values
--     are renamed (link -> google_link, live_moved -> live).
--   * Every sighting keeps where its pin started (orig_lat, orig_lng),
--     before any dragging, and has a location_status: needs_review for
--     every new upload, confirmed once an admin approves it.
--   * An admin moving or placing a pin sets the source to admin.
--   * Only confirmed locations appear on the public map.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Table changes
-- ---------------------------------------------------------------------

alter table public.submissions
  add column if not exists orig_lat double precision,
  add column if not exists orig_lng double precision,
  add column if not exists location_status text not null default 'needs_review';

alter table public.submissions drop constraint if exists submissions_location_status_check;
alter table public.submissions add constraint submissions_location_status_check
  check (location_status in ('needs_review', 'confirmed'));

alter table public.submissions alter column location_source drop not null;
alter table public.submissions drop constraint if exists submissions_location_source_check;
alter table public.submissions drop constraint if exists submissions_location_check;

-- Rename the older values.
update public.submissions set location_source = 'google_link' where location_source = 'link';
update public.submissions set location_source = 'live' where location_source = 'live_moved';
update public.submissions set location_source = 'admin' where pin_placed_by is not null;
update public.submissions set location_source = null where location_source = 'description' and lat is null;
update public.submissions set location_source = 'admin' where location_source = 'description';
update public.submissions set orig_lat = lat, orig_lng = lng where orig_lat is null and lat is not null;
update public.submissions set location_status = 'confirmed' where status = 'approved';

alter table public.submissions add constraint submissions_location_source_check
  check (location_source in ('exif', 'google_link', 'admin', 'live', 'manual'));   -- manual: sightings from before December 2026

-- A pin has a source; no pin means no source and a description.
alter table public.submissions add constraint submissions_location_check check (
  ((lat is null) = (lng is null))
  and ((lat is null) = (location_source is null))
  and (lat is not null or length(btrim(coalesce(location_text, ''))) >= 10)
  and (location_status <> 'confirmed' or lat is not null)
);

-- ---------------------------------------------------------------------
-- 2. Saving a sighting (replaces the version from script 01)
-- ---------------------------------------------------------------------

create or replace function public.submit_sighting(p jsonb) returns json
language plpgsql security definer set search_path = '' as $$
declare
  v_uid     uuid := auth.uid();
  v_cid     uuid;
  v_blocked boolean;
  v_id      uuid;
  v_choice  text;
  v_dog     bigint;
  v_photos  jsonb;
  v_photo   jsonb;
  v_prefix  text;
  v_path    text;
  v_pos     int := 0;
  v_time    timestamptz;
  v_result  json;
  v_source  text;
  v_lat     double precision;
  v_lng     double precision;
  v_text    text;
  v_link    text;
  v_diag    jsonb;
  v_olat    double precision;
  v_olng    double precision;
begin
  if v_uid is null then
    raise exception 'not_signed_in' using errcode = 'P0001';
  end if;

  select c.id, c.blocked into v_cid, v_blocked
  from public.contributor_devices d
  join public.contributors c on c.id = d.contributor_id
  where d.auth_uid = v_uid;
  if v_cid is null then
    raise exception 'not_registered' using errcode = 'P0001';
  end if;
  if v_blocked then
    raise exception 'blocked' using errcode = 'P0001';   -- FR-53
  end if;

  v_id := (p ->> 'id')::uuid;
  if v_id is null then
    raise exception 'bad_request' using errcode = 'P0001';
  end if;

  -- Same sighting sent twice: return what was saved the first time.
  select s.dog_id into v_dog from public.submissions s
   where s.id = v_id and s.contributor_id = v_cid;
  if found then
    return json_build_object(
      'submission_id', v_id,
      'dog_id', v_dog,
      'dog_code', (select code from public.dogs where id = v_dog),
      'dog_name', (select name from public.dogs where id = v_dog),
      'dog_photo_count', (select count(*) from public.dog_photos(v_dog)));
  end if;

  -- About 30 sightings per hour per contributor (NFR-13).
  if (select count(*) from public.submissions
      where contributor_id = v_cid and created_at > now() - interval '1 hour') >= 30 then
    raise exception 'rate_limited' using errcode = 'P0001';
  end if;

  v_photos := p -> 'photos';
  if jsonb_typeof(v_photos) <> 'array'
     or jsonb_array_length(v_photos) < 1 or jsonb_array_length(v_photos) > 5 then
    raise exception 'bad_photos' using errcode = 'P0001';   -- FR-07
  end if;

  -- Location: a confirmed pin, a description, or both.
  v_source := nullif(p ->> 'location_source', '');
  -- Pages opened before this update send the older names.
  v_source := case v_source when 'link' then 'google_link' when 'live_moved' then 'live'
                            when 'description' then null else v_source end;
  v_text := nullif(left(btrim(regexp_replace(coalesce(p ->> 'location_text', ''), '\s+', ' ', 'g')), 300), '');
  v_link := nullif(left(btrim(coalesce(p ->> 'location_link', '')), 500), '');
  if v_link is not null and v_link !~* '^https://([a-z0-9-]+\.)*(google\.[a-z.]+|goo\.gl)/' then
    v_link := null;    -- only Google Maps links are kept
  end if;
  if v_source is null then
    -- No pin: the description is required.
    if v_text is null or length(v_text) < 10 then
      raise exception 'bad_location' using errcode = 'P0001';
    end if;
    v_lat := null;
    v_lng := null;
  elsif v_source in ('exif', 'google_link', 'live', 'manual') then
    v_lat := (p ->> 'lat')::double precision;
    v_lng := (p ->> 'lng')::double precision;
    if v_lat is null or v_lng is null
       or v_lat not between -90 and 90 or v_lng not between -180 and 180 then
      raise exception 'bad_location' using errcode = 'P0001';
    end if;
    -- Where the pin started, before any dragging.
    v_olat := coalesce((p ->> 'orig_lat')::double precision, v_lat);
    v_olng := coalesce((p ->> 'orig_lng')::double precision, v_lng);
    if v_olat not between -90 and 90 or v_olng not between -180 and 180 then
      v_olat := v_lat;
      v_olng := v_lng;
    end if;
  else
    raise exception 'bad_location' using errcode = 'P0001';
  end if;

  -- Diagnostics are a small object; anything odd is dropped (FR-64).
  v_diag := p -> 'diagnostics';
  if v_diag is null or jsonb_typeof(v_diag) <> 'object' or length(v_diag::text) > 2000 then
    v_diag := '{}'::jsonb;
  end if;

  v_choice := p ->> 'choice';
  if v_choice in ('known', 'add_more') then
    v_dog := (p ->> 'dog_id')::bigint;
    if not exists (
      select 1 from public.dogs d
      where d.id = v_dog and d.merged_into is null
        and (d.status = 'approved' or (d.status = 'pending' and d.created_by = v_cid))
    ) then
      raise exception 'dog_not_found' using errcode = 'P0001';
    end if;
  elsif v_choice = 'new' then
    insert into public.dogs (name, sex, age_group, notes, created_by)
    values (
      nullif(left(btrim(p -> 'new_dog' ->> 'name'), 40), ''),
      nullif(p -> 'new_dog' ->> 'sex', ''),
      nullif(p -> 'new_dog' ->> 'age_group', ''),
      nullif(left(btrim(p -> 'new_dog' ->> 'notes'), 280), ''),
      v_cid)
    returning id into v_dog;
  elsif v_choice = 'unsure' then
    v_dog := null;
  else
    raise exception 'bad_choice' using errcode = 'P0001';
  end if;

  -- The phone's clock decides the time, but not more than a day ahead.
  v_time := least(coalesce((p ->> 'captured_at')::timestamptz, now()), now() + interval '1 day');

  insert into public.submissions (
    id, contributor_id, auth_uid, dog_id, choice, lat, lng, accuracy_m, location_source,
    location_text, location_link, diagnostics, orig_lat, orig_lng, location_status,
    captured_at, ear_notch, collar, injured)
  values (
    v_id, v_cid, v_uid, v_dog, v_choice, v_lat, v_lng,
    case when v_source in ('live', 'manual') then (p ->> 'accuracy_m')::double precision end,
    v_source, v_text, v_link, v_diag, v_olat, v_olng, 'needs_review',
    v_time,
    nullif(p ->> 'ear_notch', ''), nullif(p ->> 'collar', ''), nullif(p ->> 'injured', ''));

  -- Photo files must be in this phone's own folder for this sighting.
  v_prefix := v_uid::text || '/' || v_id::text || '/';
  for v_photo in select * from jsonb_array_elements(v_photos) loop
    v_pos := v_pos + 1;
    v_path := v_photo ->> 'path';
    if v_path is null or left(v_path, length(v_prefix)) <> v_prefix
       or v_path !~ '^[0-9a-f-]+/[0-9a-f-]+/[0-9a-f-]+\.jpg$' then
      raise exception 'bad_photo_path' using errcode = 'P0001';
    end if;
    insert into public.photos (
      id, submission_id, dog_id, storage_path, angle, source, position,
      width, height, bytes, exif_lat, exif_lng, exif_time, quality_warning)
    values (
      (v_photo ->> 'id')::uuid, v_id, v_dog, v_path,
      v_photo ->> 'angle', v_photo ->> 'source', v_pos,
      (v_photo ->> 'width')::integer, (v_photo ->> 'height')::integer, (v_photo ->> 'bytes')::integer,
      (v_photo ->> 'exif_lat')::double precision, (v_photo ->> 'exif_lng')::double precision,
      (v_photo ->> 'exif_time')::timestamptz,
      nullif(v_photo ->> 'quality_warning', ''));
  end loop;

  select json_build_object(
    'submission_id', v_id,
    'dog_id', v_dog,
    'dog_code', d.code,
    'dog_name', d.name,
    'dog_photo_count', (select count(*) from public.dog_photos(v_dog)))
  into v_result
  from (select 1) x
  left join public.dogs d on d.id = v_dog;

  return v_result;
end;
$$;

-- ---------------------------------------------------------------------
-- 3. Approval needs a pin (FR-63)
-- ---------------------------------------------------------------------

create or replace function internal.apply_approval(p_submission uuid, p_admin uuid default null) returns void
language plpgsql security definer set search_path = '' as $$
declare
  s public.submissions;
begin
  select * into s from public.submissions where id = p_submission for update;
  if not found then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if s.status not in ('screening', 'review') then
    raise exception 'wrong_status' using errcode = 'P0001';
  end if;
  if s.dog_id is null then
    -- "Not sure" sightings need a dog chosen first (FR-32).
    raise exception 'needs_dog' using errcode = 'P0001';
  end if;
  if s.lat is null then
    -- No pin yet: an admin places it first.
    raise exception 'needs_location' using errcode = 'P0001';
  end if;

  update public.submissions
     set status = 'approved',
         location_status = 'confirmed',
         reviewed_by = p_admin,
         reviewed_at = now(),
         screened_at = coalesce(screened_at, now()),
         screened_by = coalesce(screened_by, p_admin)
   where id = p_submission;

  update public.dogs d
     set status = 'approved',
         last_seen_at = s.captured_at,
         last_lat = s.lat,
         last_lng = s.lng,
         ear_notch = coalesce(s.ear_notch, d.ear_notch),
         collar = coalesce(s.collar, d.collar),
         injured = coalesce(s.injured, d.injured)
   where d.id = s.dog_id
     and (d.last_seen_at is null or d.last_seen_at <= s.captured_at);

  -- Older sighting approved after a newer one: still approve the dog.
  update public.dogs set status = 'approved'
   where id = s.dog_id and status = 'pending';

  insert into public.admin_log (admin_user_id, action, target_type, target_id)
  values (p_admin, 'approve', 'submission', p_submission::text);
end;
$$;

-- ---------------------------------------------------------------------
-- 4. Admin pages: show how the location was given (FR-63)
-- ---------------------------------------------------------------------

create or replace function internal.submission_json(p_id uuid) returns json
language sql stable security definer set search_path = '' as $$
  select json_build_object(
    'id', s.id,
    'status', s.status,
    'created_at', s.created_at,
    'captured_at', s.captured_at,
    'choice', s.choice,
    'lat', s.lat,
    'lng', s.lng,
    'accuracy_m', s.accuracy_m,
    'accuracy_flag', s.accuracy_flag,
    'location_source', s.location_source,
    'location_text', s.location_text,
    'location_link', s.location_link,
    'location_status', s.location_status,
    'orig_lat', s.orig_lat,
    'orig_lng', s.orig_lng,
    'pin_placed', s.pin_placed_by is not null,
    'ear_notch', s.ear_notch,
    'collar', s.collar,
    'injured', s.injured,
    'contributor', json_build_object('id', c.id, 'nickname', c.nickname, 'tag', c.tag, 'blocked', c.blocked),
    'dog', case when d.id is null then null else
             json_build_object('id', d.id, 'code', d.code, 'name', d.name, 'status', d.status,
                               'sex', d.sex, 'age_group', d.age_group, 'notes', d.notes) end,
    'photos', coalesce((
      select json_agg(json_build_object(
               'id', p.id, 'path', p.storage_path, 'angle', p.angle, 'source', p.source,
               'quality_warning', p.quality_warning, 'flags', p.flags, 'hidden', p.hidden,
               'dog_id', p.dog_id, 'exif_lat', p.exif_lat, 'exif_lng', p.exif_lng)
             order by p.position)
      from public.photos p where p.submission_id = s.id), '[]'::json)
  )
  from public.submissions s
  join public.contributors c on c.id = s.contributor_id
  left join public.dogs d on d.id = s.dog_id
  where s.id = p_id;
$$;

-- Place or move a sighting's pin before approving it (FR-63).
create or replace function public.admin_set_location(p_submission uuid, p_lat double precision, p_lng double precision)
returns json
language plpgsql security definer set search_path = '' as $$
declare
  v_old public.submissions;
begin
  perform internal.require_role(array['reviewer', 'screener']);
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
    raise exception 'bad_location' using errcode = 'P0001';
  end if;
  select * into v_old from public.submissions where id = p_submission for update;
  if not found then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  if v_old.status not in ('screening', 'review') then
    raise exception 'wrong_status' using errcode = 'P0001';
  end if;
  update public.submissions
     set lat = p_lat, lng = p_lng, accuracy_m = null, location_source = 'admin',
         pin_placed_by = auth.uid(), pin_placed_at = now()
   where id = p_submission;
  perform internal.log_action('set_location', 'submission', p_submission::text,
    jsonb_build_object('from_lat', v_old.lat, 'from_lng', v_old.lng, 'from_source', v_old.location_source,
                       'lat', p_lat, 'lng', p_lng));
  return internal.submission_json(p_submission);
end;
$$;

revoke execute on function public.admin_set_location(uuid, double precision, double precision) from public, anon;
grant execute on function public.admin_set_location(uuid, double precision, double precision) to authenticated;

-- Export: description, link and diagnostics too (FR-39, FR-64).
create or replace function public.admin_export() returns json
language plpgsql stable security definer set search_path = '' as $$
begin
  perform internal.require_role(array['reviewer', 'screener']);
  return json_build_object(
    'exported_at', now(),
    'dogs', coalesce((
      select json_agg(json_build_object(
        'dog_id', d.code, 'name', d.name, 'status', d.status, 'sex', d.sex,
        'age_group', d.age_group, 'notes', d.notes, 'ear_notch', d.ear_notch,
        'collar', d.collar, 'injured', d.injured, 'last_seen_at', d.last_seen_at,
        'last_lat', d.last_lat, 'last_lng', d.last_lng, 'created_at', d.created_at,
        'merged_into', (select m.code from public.dogs m where m.id = d.merged_into))
        order by d.id)
      from public.dogs d), '[]'::json),
    'photos', coalesce((
      select json_agg(json_build_object(
        'photo_id', p.id, 'path', p.storage_path, 'dog_id', d.code, 'angle', p.angle,
        'source', p.source, 'width', p.width, 'height', p.height, 'bytes', p.bytes,
        'quality_warning', p.quality_warning, 'flags', array_to_string(p.flags, ' '),
        'hidden', p.hidden, 'sighting_id', s.id, 'sighting_status', s.status,
        'choice', s.choice, 'lat', s.lat, 'lng', s.lng, 'accuracy_m', s.accuracy_m,
        'location_source', s.location_source, 'location_text', s.location_text,
        'location_link', s.location_link, 'location_status', s.location_status,
        'orig_lat', s.orig_lat, 'orig_lng', s.orig_lng, 'pin_placed_by_admin', s.pin_placed_by is not null,
        'captured_at', s.captured_at,
        'ear_notch', s.ear_notch, 'collar', s.collar, 'injured', s.injured,
        'exif_lat', p.exif_lat, 'exif_lng', p.exif_lng, 'exif_time', p.exif_time,
        'diag_device', s.diagnostics ->> 'device',
        'diag_permission', s.diagnostics ->> 'permission',
        'diag_live_found', s.diagnostics ->> 'live_found',
        'diag_live_accuracy_m', s.diagnostics ->> 'live_accuracy_m',
        'diag_live_wait_ms', s.diagnostics ->> 'live_wait_ms',
        'diag_photo_gps', s.diagnostics ->> 'photo_gps',
        'diag_first_photo', s.diagnostics ->> 'first_photo',
        'contributor', c.nickname || ' #' || c.tag, 'uploaded_at', p.created_at)
        order by s.created_at, p.position)
      from public.photos p
      join public.submissions s on s.id = p.submission_id
      join public.contributors c on c.id = s.contributor_id
      left join public.dogs d on d.id = p.dog_id
      where s.status <> 'deleted'), '[]'::json)
  );
end;
$$;

-- ---------------------------------------------------------------------
-- 5. Contributor side
-- ---------------------------------------------------------------------

-- Only confirmed locations are public. Unconfirmed sightings are shown
-- only to the contributor who sent them, and only once they have a pin.
create or replace function public.map_pending()
returns table (
  is_mine      boolean,
  lat          double precision,
  lng          double precision,
  created_at   timestamptz,
  dog_code     text,
  dog_name     text,
  thumb_path   text
)
language sql stable security definer set search_path = '' as $$
  with me as (select internal.my_contributor_id() as cid)
  select
    (s.contributor_id = me.cid) is true as mine,
    case when s.contributor_id = me.cid then s.lat else internal.round_coord(s.lat) end,
    case when s.contributor_id = me.cid then s.lng else internal.round_coord(s.lng) end,
    s.created_at,
    case when s.contributor_id = me.cid then d.code end,
    case when s.contributor_id = me.cid then d.name end,
    case when s.contributor_id = me.cid then
      (select p.storage_path from public.photos p
        where p.submission_id = s.id and not p.hidden
        order by p.position limit 1)
    end
  from public.submissions s
  cross join me
  join public.contributors c on c.id = s.contributor_id
  left join public.dogs d on d.id = s.dog_id
  where s.status in ('screening', 'review') and not c.blocked and s.lat is not null
    and s.contributor_id = me.cid
  order by s.created_at desc
  limit 500;
$$;

-- Sighting details for the contributor, now with their description (FR-55).
create or replace function public.my_submission_detail(p_id uuid) returns json
language sql stable security definer set search_path = '' as $$
  select json_build_object(
    'id', s.id,
    'status', s.status,
    'reject_reason', s.reject_reason,
    'created_at', s.created_at,
    'captured_at', s.captured_at,
    'choice', s.choice,
    'location_source', s.location_source,
    'location_text', s.location_text,
    'has_pin', s.lat is not null,
    'ear_notch', s.ear_notch,
    'collar', s.collar,
    'injured', s.injured,
    'dog', case when d.id is null then null else json_build_object(
             'id', d.id, 'code', d.code, 'name', d.name, 'sex', d.sex,
             'age_group', d.age_group, 'notes', d.notes, 'status', d.status) end,
    'photos', case when s.status in ('rejected', 'deleted') then '[]'::json else coalesce((
      select json_agg(json_build_object(
               'path', p.storage_path, 'angle', p.angle, 'source', p.source,
               'hidden', p.hidden,
               'moved_to', case when p.dog_id is distinct from s.dog_id then pd.code end)
             order by p.position)
      from public.photos p
      left join public.dogs pd on pd.id = p.dog_id
      where p.submission_id = s.id), '[]'::json) end
  )
  from public.submissions s
  left join public.dogs d on d.id = s.dog_id
  where s.id = p_id
    and s.contributor_id = internal.my_contributor_id();
$$;

select 'Mapdogs location review is ready' as result;
