-- Tropa Finder blocklist (lib/widgets/voter_blocklist_dialog.dart): a voter_flags row puts a voter
-- on HOLD. Rows now carry an optional evidence photo, and admins can take a voter off the
-- blocklist (deletes their voter_flags rows, which sync through PowerSync like any other delete;
-- the photo stays in the bucket). Also carries over the old web system's blocklist (step 1b).
-- Run once in the Supabase SQL editor (or `supabase db push`) BEFORE releasing the app build that
-- sends photo_path; safe to run again.

-- 1. Evidence photo: a path in the blocklist-images bucket (compressed JPEG), `<voter_id>/<ms>.jpg`.
alter table public.voter_flags add column if not exists photo_path text;
-- Cursor column of the backup sync (lib/services/fallback_sync.dart).
create index if not exists voter_flags_created_at_idx on public.voter_flags (created_at);

-- 1b. Carry over the old web system's blocklist (TROPA-main `voter_blocklist`: one row per voter
-- with a note and an image in blocklist-images). Same voters, same photos: photo_path points at the
-- existing files, nothing is copied or moved. Each row keeps its id, so re-running copies nothing
-- twice. The voter_flags_apply trigger sets voters.is_flagged for each one. voter_blocklist itself
-- is left as it is, as a backup.
do $$
begin
  if to_regclass('public.voter_blocklist') is not null then
    execute $copy$
      insert into public.voter_flags (id, voter_id, reason, flagged_by, photo_path, created_at)
      select b.id, b.voter_id, coalesce(nullif(trim(b.note), ''), 'BLOCKLISTED (OLD SYSTEM)'),
             b.created_by, nullif(trim(b.image_path), ''), b.created_at
      from public.voter_blocklist b
      on conflict (id) do nothing
    $copy$;
    -- It was readable with the public anon key (no sign-in); keep it for signed-in users only.
    execute 'revoke select, insert, update, delete on public.voter_blocklist from anon';
  end if;
end;
$$;

-- 2. Only admins take voters off the blocklist.
drop policy if exists "Admins can unflag voters" on public.voter_flags;
create policy "Admins can unflag voters" on public.voter_flags
  for delete to authenticated using (public.has_tropa_permission('system_admin'));

-- Keep voters.is_flagged / flag_reason in step when flags are removed (online searches read them).
create or replace function public.unapply_voter_flag() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  remaining text;
  still_flagged boolean;
begin
  select true, f.reason into still_flagged, remaining
  from public.voter_flags f
  where f.voter_id = old.voter_id
  order by f.created_at desc
  limit 1;
  update public.voters
  set is_flagged = coalesce(still_flagged, false),
      flag_reason = case when still_flagged then remaining else null end
  where id = old.voter_id;
  return old;
end;
$$;
drop trigger if exists voter_flags_unapply on public.voter_flags;
create trigger voter_flags_unapply after delete on public.voter_flags
  for each row execute function public.unapply_voter_flag();

-- Removals reach devices during backup sync too.
drop trigger if exists log_deleted_record on public.voter_flags;
create trigger log_deleted_record after delete on public.voter_flags
  for each row execute function public.log_deleted_record();

-- 3. Evidence photos live in the existing blocklist-images bucket (created in the dashboard).
-- The app shows them through signed URLs, so the bucket can be switched to private.
insert into storage.buckets (id, name, public)
values ('blocklist-images', 'blocklist-images', false)
on conflict (id) do nothing;

drop policy if exists "Authenticated users can view blocklist photos" on storage.objects;
create policy "Authenticated users can view blocklist photos" on storage.objects
  for select to authenticated using (bucket_id = 'blocklist-images');
drop policy if exists "Authenticated users can upload blocklist photos" on storage.objects;
create policy "Authenticated users can upload blocklist photos" on storage.objects
  for insert to authenticated with check (bucket_id = 'blocklist-images');
drop policy if exists "Admins can delete blocklist photos" on storage.objects;
create policy "Admins can delete blocklist photos" on storage.objects
  for delete to authenticated
  using (bucket_id = 'blocklist-images' and public.has_tropa_permission('system_admin'));
