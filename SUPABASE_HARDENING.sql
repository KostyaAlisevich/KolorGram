-- KolorGram: consolidated server-side fixes (additive; does not drop user data)
-- Run once in Supabase SQL Editor after the base KolorGram schema exists.

-- 1) Public channel discovery.
alter table public.chats
  add column if not exists is_public boolean not null default false,
  add column if not exists is_official boolean not null default false;

-- Only the channel owned by the creator account is promoted to the shared official channel.
update public.chats c
set is_public = true, is_official = true
where c.type = 'channel'
  and c.title = 'KolorGram • Официальный канал'
  and exists (
    select 1 from public.profiles p
    where p.id = c.created_by and p.role = 'creator'
  );

-- 2) SECURITY DEFINER helpers used by RLS policies.
create or replace function public.kg_is_chat_member(p_chat_id uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select auth.uid() is not null and exists (
    select 1 from public.chat_members cm
    where cm.chat_id = p_chat_id and cm.user_id = auth.uid()
  );
$$;

create or replace function public.kg_is_staff()
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select auth.uid() is not null and exists (
    select 1 from public.profiles p
    where p.id = auth.uid()
      and p.role in ('creator','deputy','admin','senior_moderator','moderator','support')
  );
$$;

revoke all on function public.kg_is_chat_member(uuid) from public, anon;
revoke all on function public.kg_is_staff() from public, anon;
grant execute on function public.kg_is_chat_member(uuid) to authenticated;
grant execute on function public.kg_is_staff() to authenticated;

-- 3) Chat/channel RLS policies.
alter table public.chats enable row level security;
alter table public.chat_members enable row level security;
alter table public.messages enable row level security;

drop policy if exists kg_chats_select_member_or_public on public.chats;
create policy kg_chats_select_member_or_public
on public.chats for select to authenticated
using (
  created_by = auth.uid()
  or (type = 'channel' and is_public = true)
  or public.kg_is_chat_member(id)
);

drop policy if exists kg_chats_insert_owner on public.chats;
create policy kg_chats_insert_owner
on public.chats for insert to authenticated
with check (
  created_by = auth.uid()
  and (is_official = false or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'creator'))
);

drop policy if exists kg_chat_members_select_for_members on public.chat_members;
create policy kg_chat_members_select_for_members
on public.chat_members for select to authenticated
using (user_id = auth.uid() or public.kg_is_chat_member(chat_id));

drop policy if exists kg_chat_members_insert_self_or_chat_creator on public.chat_members;
create policy kg_chat_members_insert_self_or_chat_creator
on public.chat_members for insert to authenticated
with check (
  (
    user_id = auth.uid()
    and exists (
      select 1 from public.chats c
      where c.id = chat_id and c.type = 'channel' and c.is_public = true
    )
  )
  or exists (
    select 1 from public.chats c
    where c.id = chat_id and c.created_by = auth.uid()
  )
);

drop policy if exists kg_messages_select_chat_members on public.messages;
create policy kg_messages_select_chat_members
on public.messages for select to authenticated
using (public.kg_is_chat_member(chat_id));

drop policy if exists kg_messages_insert_sender_member on public.messages;
create policy kg_messages_insert_sender_member
on public.messages for insert to authenticated
with check (sender_id = auth.uid() and public.kg_is_chat_member(chat_id));

drop policy if exists kg_messages_update_own on public.messages;
create policy kg_messages_update_own
on public.messages for update to authenticated
using (sender_id = auth.uid() and public.kg_is_chat_member(chat_id))
with check (sender_id = auth.uid() and public.kg_is_chat_member(chat_id));

drop policy if exists kg_messages_delete_own on public.messages;
create policy kg_messages_delete_own
on public.messages for delete to authenticated
using (sender_id = auth.uid() and public.kg_is_chat_member(chat_id));

-- Only the creator may mark a channel as the official KolorGram channel.
create or replace function public.kg_protect_official_channel_flag()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $guard$
declare
  v_is_creator boolean;
begin
  if current_user in ('authenticated','anon') then
    select exists(
      select 1 from public.profiles p
      where p.id = auth.uid() and p.role = 'creator'
    ) into v_is_creator;
    if tg_op = 'INSERT' then
      if coalesce(new.is_official,false) and not coalesce(v_is_creator,false) then
        raise exception 'Только создатель может создать официальный канал';
      end if;
    elsif new.is_official is distinct from old.is_official
       and not coalesce(v_is_creator,false) then
      raise exception 'Только создатель может менять признак официального канала';
    end if;
  end if;
  return new;
end;
$guard$;

drop trigger if exists kg_protect_official_channel_flag on public.chats;
create trigger kg_protect_official_channel_flag
before insert or update on public.chats
for each row execute function public.kg_protect_official_channel_flag();

-- 4) Message read receipts and reactions.
-- These tables were referenced by the client but were absent from the schema
-- inventory previously supplied for this project. Create them if missing.
create table if not exists public.message_reads (
  id uuid primary key default gen_random_uuid(),
  message_id uuid not null references public.messages(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  read_at timestamptz not null default now()
);

create table if not exists public.message_reactions (
  id uuid primary key default gen_random_uuid(),
  message_id uuid not null references public.messages(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  emoji text not null,
  created_at timestamptz not null default now()
);

alter table public.message_reads enable row level security;
alter table public.message_reactions enable row level security;

-- Remove only duplicate receipt/reaction rows before creating the conflict keys
-- required by the browser upsert calls.
delete from public.message_reads a
using public.message_reads b
where a.message_id = b.message_id
  and a.user_id = b.user_id
  and a.ctid < b.ctid;

delete from public.message_reactions a
using public.message_reactions b
where a.message_id = b.message_id
  and a.user_id = b.user_id
  and a.emoji = b.emoji
  and a.ctid < b.ctid;

create unique index if not exists kg_message_reads_unique
on public.message_reads(message_id, user_id);

create unique index if not exists kg_message_reactions_unique
on public.message_reactions(message_id, user_id, emoji);

drop policy if exists kg_message_reads_select_chat on public.message_reads;
create policy kg_message_reads_select_chat
on public.message_reads for select to authenticated
using (
  user_id = auth.uid()
  or exists (
    select 1 from public.messages m
    where m.id = message_id and public.kg_is_chat_member(m.chat_id)
  )
);

drop policy if exists kg_message_reads_insert_self on public.message_reads;
create policy kg_message_reads_insert_self
on public.message_reads for insert to authenticated
with check (
  user_id = auth.uid()
  and exists (
    select 1 from public.messages m
    where m.id = message_id and public.kg_is_chat_member(m.chat_id)
  )
);

drop policy if exists kg_message_reads_update_self on public.message_reads;
create policy kg_message_reads_update_self
on public.message_reads for update to authenticated
using (user_id = auth.uid())
with check (user_id = auth.uid());

drop policy if exists kg_message_reactions_select_chat on public.message_reactions;
create policy kg_message_reactions_select_chat
on public.message_reactions for select to authenticated
using (
  user_id = auth.uid()
  or exists (
    select 1 from public.messages m
    where m.id = message_id and public.kg_is_chat_member(m.chat_id)
  )
);

drop policy if exists kg_message_reactions_insert_self on public.message_reactions;
create policy kg_message_reactions_insert_self
on public.message_reactions for insert to authenticated
with check (
  user_id = auth.uid()
  and exists (
    select 1 from public.messages m
    where m.id = message_id and public.kg_is_chat_member(m.chat_id)
  )
);

drop policy if exists kg_message_reactions_update_self on public.message_reactions;
create policy kg_message_reactions_update_self
on public.message_reactions for update to authenticated
using (user_id = auth.uid())
with check (user_id = auth.uid());

drop policy if exists kg_message_reactions_delete_self on public.message_reactions;
create policy kg_message_reactions_delete_self
on public.message_reactions for delete to authenticated
using (user_id = auth.uid());

-- 5) Private chat attachment bucket. Object path starts with the chat UUID.
insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('attachments','attachments',false,3145728,null)
on conflict (id) do update set
  public = false,
  file_size_limit = 3145728,
  allowed_mime_types = null;

drop policy if exists kg_attachments_read_chat_members on storage.objects;
create policy kg_attachments_read_chat_members
on storage.objects for select to authenticated
using (
  bucket_id = 'attachments'
  and exists (
    select 1 from public.chat_members cm
    where cm.chat_id::text = (storage.foldername(name))[1]
      and cm.user_id = auth.uid()
  )
);

drop policy if exists kg_attachments_upload_chat_members on storage.objects;
create policy kg_attachments_upload_chat_members
on storage.objects for insert to authenticated
with check (
  bucket_id = 'attachments'
  and exists (
    select 1 from public.chat_members cm
    where cm.chat_id::text = (storage.foldername(name))[1]
      and cm.user_id = auth.uid()
  )
);

drop policy if exists kg_attachments_update_chat_members on storage.objects;
create policy kg_attachments_update_chat_members
on storage.objects for update to authenticated
using (
  bucket_id = 'attachments'
  and exists (
    select 1 from public.chat_members cm
    where cm.chat_id::text = (storage.foldername(name))[1]
      and cm.user_id = auth.uid()
  )
)
with check (
  bucket_id = 'attachments'
  and exists (
    select 1 from public.chat_members cm
    where cm.chat_id::text = (storage.foldername(name))[1]
      and cm.user_id = auth.uid()
  )
);

drop policy if exists kg_attachments_delete_chat_members on storage.objects;
create policy kg_attachments_delete_chat_members
on storage.objects for delete to authenticated
using (
  bucket_id = 'attachments'
  and exists (
    select 1 from public.chat_members cm
    where cm.chat_id::text = (storage.foldername(name))[1]
      and cm.user_id = auth.uid()
  )
);

-- Keep new profiles in the least-privileged state by default.
alter table public.profiles
  alter column role set default 'user',
  alter column is_verified set default false,
  alter column is_banned set default false;

update public.profiles set role = 'user' where role is null;
update public.profiles set is_verified = false where is_verified is null;
update public.profiles set is_banned = false where is_banned is null;

-- 6) Protect privileged profile fields from direct browser updates.
create or replace function public.kg_protect_profile_privileged_fields()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  if current_user in ('authenticated','anon') then
    if tg_op = 'INSERT' then
      new.role := 'user';
      new.is_verified := false;
      new.is_banned := false;
    else
      if new.role is distinct from old.role
         or new.is_verified is distinct from old.is_verified
         or new.is_banned is distinct from old.is_banned then
        raise exception 'Изменять роль, подтверждение и блокировку может только серверная функция';
      end if;
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists kg_protect_profile_privileged_fields on public.profiles;
create trigger kg_protect_profile_privileged_fields
before insert or update on public.profiles
for each row execute function public.kg_protect_profile_privileged_fields();

-- 7) Server-side role management.
create or replace function public.kolor_set_user_role(
  p_target_user_id uuid,
  p_new_role text
)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_actor_role text;
  v_target_role text;
begin
  if auth.uid() is null then raise exception 'Требуется авторизация'; end if;
  select role into v_actor_role from public.profiles where id = auth.uid() for update;
  if coalesce(v_actor_role,'') not in ('creator','deputy') then raise exception 'Недостаточно прав'; end if;
  if coalesce(p_new_role,'') not in ('creator','deputy','admin','senior_moderator','moderator','support','user') then
    raise exception 'Неизвестная роль';
  end if;
  if v_actor_role <> 'creator' and p_new_role in ('creator','deputy') then
    raise exception 'Назначать создателя и заместителя может только создатель';
  end if;
  select role into v_target_role from public.profiles where id = p_target_user_id for update;
  if not found then raise exception 'Пользователь не найден'; end if;
  if v_target_role = 'creator' and v_actor_role <> 'creator' then
    raise exception 'Нельзя изменить роль создателя';
  end if;
  if p_target_user_id = auth.uid() and v_actor_role = 'creator' and p_new_role <> 'creator' then
    raise exception 'Создатель не может снять роль с самого себя';
  end if;
  update public.profiles set role = p_new_role where id = p_target_user_id;
end;
$$;

revoke all on function public.kolor_set_user_role(uuid,text) from public, anon;
grant execute on function public.kolor_set_user_role(uuid,text) to authenticated;

-- 8) Server-side moderation flags and warning history.
create table if not exists public.kg_moderation_warnings (
  id uuid primary key default gen_random_uuid(),
  target_user_id uuid not null references public.profiles(id) on delete cascade,
  moderator_id uuid not null references public.profiles(id) on delete restrict,
  reason text not null check (length(trim(reason)) between 1 and 500),
  created_at timestamptz not null default now()
);

create index if not exists kg_moderation_warnings_created_idx
on public.kg_moderation_warnings(created_at desc);

alter table public.kg_moderation_warnings enable row level security;
drop policy if exists kg_moderation_warnings_select_staff on public.kg_moderation_warnings;
create policy kg_moderation_warnings_select_staff
on public.kg_moderation_warnings for select to authenticated
using (public.kg_is_staff());

create or replace function public.kolor_set_user_flags(
  p_target_user_id uuid,
  p_is_banned boolean,
  p_is_verified boolean
)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_actor_role text;
  v_target_role text;
begin
  if auth.uid() is null then raise exception 'Требуется авторизация'; end if;
  select role into v_actor_role from public.profiles where id = auth.uid();
  if coalesce(v_actor_role,'') not in ('creator','deputy','admin','senior_moderator') then raise exception 'Недостаточно прав'; end if;
  select role into v_target_role from public.profiles where id = p_target_user_id for update;
  if not found then raise exception 'Пользователь не найден'; end if;
  if v_target_role = 'creator' and v_actor_role <> 'creator' then raise exception 'Нельзя менять статус создателя'; end if;
  if p_target_user_id = auth.uid() and coalesce(p_is_banned,false) then raise exception 'Нельзя заблокировать самого себя'; end if;
  update public.profiles
  set is_banned = coalesce(p_is_banned,false),
      is_verified = coalesce(p_is_verified,false)
  where id = p_target_user_id;
end;
$$;

create or replace function public.kolor_issue_warning(
  p_target_user_id uuid,
  p_reason text
)
returns uuid
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_actor_role text;
  v_warning_id uuid;
begin
  if auth.uid() is null then raise exception 'Требуется авторизация'; end if;
  select role into v_actor_role from public.profiles where id = auth.uid();
  if coalesce(v_actor_role,'') not in ('creator','deputy','admin','senior_moderator','moderator') then raise exception 'Недостаточно прав'; end if;
  if length(trim(coalesce(p_reason,''))) not between 1 and 500 then raise exception 'Причина должна содержать от 1 до 500 символов'; end if;
  if not exists(select 1 from public.profiles where id = p_target_user_id) then raise exception 'Пользователь не найден'; end if;
  insert into public.kg_moderation_warnings(target_user_id,moderator_id,reason)
  values(p_target_user_id,auth.uid(),trim(p_reason))
  returning id into v_warning_id;
  return v_warning_id;
end;
$$;

revoke all on function public.kolor_set_user_flags(uuid,boolean,boolean) from public, anon;
revoke all on function public.kolor_issue_warning(uuid,text) from public, anon;
grant execute on function public.kolor_set_user_flags(uuid,boolean,boolean) to authenticated;
grant execute on function public.kolor_issue_warning(uuid,text) to authenticated;

-- 9) Persistent per-user rate limit for Kolor AI.
create table if not exists public.kg_ai_rate_limits (
  user_id uuid primary key references auth.users(id) on delete cascade,
  minute_started_at timestamptz not null default now(),
  minute_count integer not null default 0,
  day_started_at date not null default current_date,
  day_count integer not null default 0
);

alter table public.kg_ai_rate_limits enable row level security;
revoke all on public.kg_ai_rate_limits from public, anon, authenticated;

create or replace function public.kg_ai_check_rate_limit()
returns boolean
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_minute_count integer;
  v_day_count integer;
begin
  if auth.uid() is null then raise exception 'Требуется авторизация'; end if;
  insert into public.kg_ai_rate_limits as current_usage(user_id,minute_started_at,minute_count,day_started_at,day_count)
  values(auth.uid(),now(),1,current_date,1)
  on conflict(user_id) do update set
    minute_count = case
      when current_usage.minute_started_at < now() - interval '1 minute' then 1
      else current_usage.minute_count + 1
    end,
    minute_started_at = case
      when current_usage.minute_started_at < now() - interval '1 minute' then now()
      else current_usage.minute_started_at
    end,
    day_count = case
      when current_usage.day_started_at < current_date then 1
      else current_usage.day_count + 1
    end,
    day_started_at = current_date
  returning minute_count,day_count into v_minute_count,v_day_count;
  return v_minute_count <= 12 and v_day_count <= 200;
end;
$$;

revoke all on function public.kg_ai_check_rate_limit() from public, anon;
grant execute on function public.kg_ai_check_rate_limit() to authenticated;

-- 10) Audio-call access policies.
alter table public.calls enable row level security;
alter table public.call_signals enable row level security;

drop policy if exists kg_calls_select_participant on public.calls;
create policy kg_calls_select_participant
on public.calls for select to authenticated
using (caller_id = auth.uid() or receiver_id = auth.uid());

drop policy if exists kg_calls_insert_caller on public.calls;
create policy kg_calls_insert_caller
on public.calls for insert to authenticated
with check (
  caller_id = auth.uid()
  and receiver_id <> auth.uid()
  and exists (
    select 1
    from public.chat_members a
    join public.chat_members b on b.chat_id = a.chat_id
    join public.chats c on c.id = a.chat_id
    where a.user_id = auth.uid()
      and b.user_id = receiver_id
      and c.type = 'private'
  )
);

drop policy if exists kg_calls_update_participant on public.calls;
create policy kg_calls_update_participant
on public.calls for update to authenticated
using (caller_id = auth.uid() or receiver_id = auth.uid())
with check (caller_id = auth.uid() or receiver_id = auth.uid());

drop policy if exists kg_call_signals_select_participant on public.call_signals;
create policy kg_call_signals_select_participant
on public.call_signals for select to authenticated
using (
  exists (
    select 1 from public.calls c
    where c.id = call_id and (c.caller_id = auth.uid() or c.receiver_id = auth.uid())
  )
);

drop policy if exists kg_call_signals_insert_sender on public.call_signals;
create policy kg_call_signals_insert_sender
on public.call_signals for insert to authenticated
with check (
  sender_id = auth.uid()
  and exists (
    select 1 from public.calls c
    where c.id = call_id
      and ((c.caller_id = auth.uid() and c.receiver_id = call_signals.receiver_id)
        or (c.receiver_id = auth.uid() and c.caller_id = call_signals.receiver_id))
  )
);

-- 11) Support read access; writes are performed by the validated SECURITY DEFINER RPCs.
alter table public.support_tickets enable row level security;
alter table public.support_replies enable row level security;

drop policy if exists kg_support_tickets_select_owner_or_staff on public.support_tickets;
create policy kg_support_tickets_select_owner_or_staff
on public.support_tickets for select to authenticated
using (user_id = auth.uid() or public.kg_is_staff());

drop policy if exists kg_support_replies_select_owner_or_staff on public.support_replies;
create policy kg_support_replies_select_owner_or_staff
on public.support_replies for select to authenticated
using (
  public.kg_is_staff()
  or exists (
    select 1 from public.support_tickets t
    where t.id = ticket_id and t.user_id = auth.uid()
  )
);

-- 12) Add realtime tables where available.
do $$
declare
  t text;
begin
  if exists(select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array[
      'profiles','chats','chat_members','messages','message_reads',
      'message_reactions','calls','call_signals','support_tickets',
      'support_replies','kg_moderation_warnings'
    ] loop
      if to_regclass('public.' || t) is not null then
        begin
          execute format('alter publication supabase_realtime add table public.%I',t);
        exception when duplicate_object then
          null;
        end;
      end if;
    end loop;
  end if;
exception when insufficient_privilege then
  raise notice 'Enable Supabase Realtime for KolorGram tables in the dashboard.';
end $$;


-- Restrictive guards ensure older permissive policies cannot broaden access.
drop policy if exists kg_guard_chats_select on public.chats;
create policy kg_guard_chats_select
on public.chats as restrictive for select to authenticated
using (
  created_by = auth.uid()
  or (type = 'channel' and is_public = true)
  or public.kg_is_chat_member(id)
);

drop policy if exists kg_guard_chats_insert on public.chats;
create policy kg_guard_chats_insert
on public.chats as restrictive for insert to authenticated
with check (
  created_by = auth.uid()
  and (is_official = false or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'creator'))
);

drop policy if exists kg_guard_chat_members_select on public.chat_members;
create policy kg_guard_chat_members_select
on public.chat_members as restrictive for select to authenticated
using (user_id = auth.uid() or public.kg_is_chat_member(chat_id));

drop policy if exists kg_guard_chat_members_insert on public.chat_members;
create policy kg_guard_chat_members_insert
on public.chat_members as restrictive for insert to authenticated
with check (
  (
    user_id = auth.uid()
    and exists (select 1 from public.chats c where c.id = chat_id and c.type = 'channel' and c.is_public = true)
  )
  or exists (select 1 from public.chats c where c.id = chat_id and c.created_by = auth.uid())
);

drop policy if exists kg_guard_messages_select on public.messages;
create policy kg_guard_messages_select
on public.messages as restrictive for select to authenticated
using (public.kg_is_chat_member(chat_id));

drop policy if exists kg_guard_messages_insert on public.messages;
create policy kg_guard_messages_insert
on public.messages as restrictive for insert to authenticated
with check (sender_id = auth.uid() and public.kg_is_chat_member(chat_id));

drop policy if exists kg_guard_messages_update on public.messages;
create policy kg_guard_messages_update
on public.messages as restrictive for update to authenticated
using (sender_id = auth.uid() and public.kg_is_chat_member(chat_id))
with check (sender_id = auth.uid() and public.kg_is_chat_member(chat_id));

drop policy if exists kg_guard_messages_delete on public.messages;
create policy kg_guard_messages_delete
on public.messages as restrictive for delete to authenticated
using (sender_id = auth.uid() and public.kg_is_chat_member(chat_id));

drop policy if exists kg_guard_message_reads_select on public.message_reads;
create policy kg_guard_message_reads_select
on public.message_reads as restrictive for select to authenticated
using (
  user_id = auth.uid()
  or exists (select 1 from public.messages m where m.id = message_id and public.kg_is_chat_member(m.chat_id))
);

drop policy if exists kg_guard_message_reads_write on public.message_reads;
drop policy if exists kg_guard_message_reads_insert on public.message_reads;
drop policy if exists kg_guard_message_reads_update on public.message_reads;
drop policy if exists kg_guard_message_reads_delete on public.message_reads;
create policy kg_guard_message_reads_insert
on public.message_reads as restrictive for insert to authenticated
with check (
  user_id = auth.uid()
  and exists (select 1 from public.messages m where m.id = message_id and public.kg_is_chat_member(m.chat_id))
);
create policy kg_guard_message_reads_update
on public.message_reads as restrictive for update to authenticated
using (user_id = auth.uid() and exists (select 1 from public.messages m where m.id = message_id and public.kg_is_chat_member(m.chat_id)))
with check (user_id = auth.uid() and exists (select 1 from public.messages m where m.id = message_id and public.kg_is_chat_member(m.chat_id)));
create policy kg_guard_message_reads_delete
on public.message_reads as restrictive for delete to authenticated
using (user_id = auth.uid());

drop policy if exists kg_guard_message_reactions_select on public.message_reactions;
create policy kg_guard_message_reactions_select
on public.message_reactions as restrictive for select to authenticated
using (
  user_id = auth.uid()
  or exists (select 1 from public.messages m where m.id = message_id and public.kg_is_chat_member(m.chat_id))
);

drop policy if exists kg_guard_message_reactions_write on public.message_reactions;
drop policy if exists kg_guard_message_reactions_insert on public.message_reactions;
drop policy if exists kg_guard_message_reactions_update on public.message_reactions;
drop policy if exists kg_guard_message_reactions_delete on public.message_reactions;
create policy kg_guard_message_reactions_insert
on public.message_reactions as restrictive for insert to authenticated
with check (
  user_id = auth.uid()
  and exists (select 1 from public.messages m where m.id = message_id and public.kg_is_chat_member(m.chat_id))
);
create policy kg_guard_message_reactions_update
on public.message_reactions as restrictive for update to authenticated
using (user_id = auth.uid() and exists (select 1 from public.messages m where m.id = message_id and public.kg_is_chat_member(m.chat_id)))
with check (user_id = auth.uid() and exists (select 1 from public.messages m where m.id = message_id and public.kg_is_chat_member(m.chat_id)));
create policy kg_guard_message_reactions_delete
on public.message_reactions as restrictive for delete to authenticated
using (user_id = auth.uid());

drop policy if exists kg_guard_attachments_read on storage.objects;
create policy kg_guard_attachments_read
on storage.objects as restrictive for select to authenticated
using (
  bucket_id <> 'attachments'
  or exists (select 1 from public.chat_members cm where cm.chat_id::text = (storage.foldername(name))[1] and cm.user_id = auth.uid())
);

drop policy if exists kg_guard_attachments_insert on storage.objects;
create policy kg_guard_attachments_insert
on storage.objects as restrictive for insert to authenticated
with check (
  bucket_id <> 'attachments'
  or exists (select 1 from public.chat_members cm where cm.chat_id::text = (storage.foldername(name))[1] and cm.user_id = auth.uid())
);

drop policy if exists kg_guard_attachments_update on storage.objects;
create policy kg_guard_attachments_update
on storage.objects as restrictive for update to authenticated
using (
  bucket_id <> 'attachments'
  or exists (select 1 from public.chat_members cm where cm.chat_id::text = (storage.foldername(name))[1] and cm.user_id = auth.uid())
)
with check (
  bucket_id <> 'attachments'
  or exists (select 1 from public.chat_members cm where cm.chat_id::text = (storage.foldername(name))[1] and cm.user_id = auth.uid())
);

drop policy if exists kg_guard_attachments_delete on storage.objects;
create policy kg_guard_attachments_delete
on storage.objects as restrictive for delete to authenticated
using (
  bucket_id <> 'attachments'
  or exists (select 1 from public.chat_members cm where cm.chat_id::text = (storage.foldername(name))[1] and cm.user_id = auth.uid())
);

drop policy if exists kg_guard_calls_select on public.calls;
create policy kg_guard_calls_select
on public.calls as restrictive for select to authenticated
using (caller_id = auth.uid() or receiver_id = auth.uid());

drop policy if exists kg_guard_calls_insert on public.calls;
create policy kg_guard_calls_insert
on public.calls as restrictive for insert to authenticated
with check (
  caller_id = auth.uid()
  and receiver_id <> auth.uid()
  and exists (
    select 1
    from public.chat_members a
    join public.chat_members b on b.chat_id = a.chat_id
    join public.chats c on c.id = a.chat_id
    where a.user_id = auth.uid()
      and b.user_id = receiver_id
      and c.type = 'private'
  )
);

drop policy if exists kg_guard_calls_update on public.calls;
create policy kg_guard_calls_update
on public.calls as restrictive for update to authenticated
using (caller_id = auth.uid() or receiver_id = auth.uid())
with check (caller_id = auth.uid() or receiver_id = auth.uid());

drop policy if exists kg_guard_call_signals_select on public.call_signals;
create policy kg_guard_call_signals_select
on public.call_signals as restrictive for select to authenticated
using (
  exists (select 1 from public.calls c where c.id = call_id and (c.caller_id = auth.uid() or c.receiver_id = auth.uid()))
);

drop policy if exists kg_guard_call_signals_insert on public.call_signals;
create policy kg_guard_call_signals_insert
on public.call_signals as restrictive for insert to authenticated
with check (
  sender_id = auth.uid()
  and exists (
    select 1 from public.calls c
    where c.id = call_id
      and ((c.caller_id = auth.uid() and c.receiver_id = call_signals.receiver_id)
        or (c.receiver_id = auth.uid() and c.caller_id = call_signals.receiver_id))
  )
);

drop policy if exists kg_guard_support_tickets_select on public.support_tickets;
create policy kg_guard_support_tickets_select
on public.support_tickets as restrictive for select to authenticated
using (user_id = auth.uid() or public.kg_is_staff());

drop policy if exists kg_guard_support_replies_select on public.support_replies;
create policy kg_guard_support_replies_select
on public.support_replies as restrictive for select to authenticated
using (
  public.kg_is_staff()
  or exists (select 1 from public.support_tickets t where t.id = ticket_id and t.user_id = auth.uid())
);

drop policy if exists kg_guard_moderation_warnings_select on public.kg_moderation_warnings;
create policy kg_guard_moderation_warnings_select
on public.kg_moderation_warnings as restrictive for select to authenticated
using (public.kg_is_staff());

-- Prevent either call participant from rewriting the identity of the other participant.
create or replace function public.kg_protect_call_participants()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  if new.caller_id is distinct from old.caller_id
     or new.receiver_id is distinct from old.receiver_id then
    raise exception 'Нельзя изменять участников существующего звонка';
  end if;
  return new;
end;
$$;

drop trigger if exists kg_protect_call_participants on public.calls;
create trigger kg_protect_call_participants
before update on public.calls
for each row execute function public.kg_protect_call_participants();
