-- KolorGram: сообщения от имени стартового сообщества
-- Выполнить один раз в Supabase SQL Editor.
-- Сообщество: 97fc6a20-86ac-4c7b-a821-40e76cadee40

alter table public.messages
  add column if not exists sender_community_name text;

create or replace function public.kg_community_dm_send_one(
  p_community_id uuid,
  p_target_user_id uuid,
  p_message text
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_global_role text;
  v_community_role text;
  v_community_name text;
  v_target_banned boolean;
  v_chat_id uuid;
  v_text text := btrim(coalesce(p_message, ''));
  v_chat_title text;
begin
  if v_actor is null then
    raise exception 'Необходима авторизация';
  end if;
  if v_text = '' or length(v_text) > 4000 then
    raise exception 'Текст должен содержать от 1 до 4000 символов';
  end if;
  if p_target_user_id is null or p_target_user_id = v_actor then
    raise exception 'Некорректный получатель';
  end if;

  select role into v_global_role
  from public.profiles
  where id = v_actor;

  select name into v_community_name
  from public.kg_communities
  where id = p_community_id;

  if v_community_name is null then
    raise exception 'Сообщество не найдено';
  end if;

  select role into v_community_role
  from public.kg_community_members
  where community_id = p_community_id
    and user_id = v_actor
  limit 1;

  if coalesce(v_global_role, '') not in ('creator', 'deputy')
     and coalesce(v_community_role, '') not in ('owner', 'admin') then
    raise exception 'Нет прав отправлять сообщения от имени этого сообщества';
  end if;

  select is_banned into v_target_banned
  from public.profiles
  where id = p_target_user_id;

  if not found then
    raise exception 'Пользователь не найден';
  end if;
  if coalesce(v_target_banned, false) then
    raise exception 'Нельзя отправить сообщение заблокированному пользователю';
  end if;

  v_chat_title := 'Сообщество: ' || v_community_name;

  -- Повторно используем личный чат этого сообщества с тем же пользователем.
  select c.id into v_chat_id
  from public.chats c
  where c.type = 'private'
    and c.title = v_chat_title
    and exists (
      select 1 from public.chat_members cm
      where cm.chat_id = c.id and cm.user_id = v_actor
    )
    and exists (
      select 1 from public.chat_members cm
      where cm.chat_id = c.id and cm.user_id = p_target_user_id
    )
    and (select count(*) from public.chat_members cm where cm.chat_id = c.id) = 2
  order by c.created_at desc
  limit 1;

  if v_chat_id is null then
    insert into public.chats (type, title, created_by)
    values ('private', v_chat_title, v_actor)
    returning id into v_chat_id;
  end if;

  if not exists (
    select 1 from public.chat_members
    where chat_id = v_chat_id and user_id = v_actor
  ) then
    insert into public.chat_members (chat_id, user_id, member_role)
    values (v_chat_id, v_actor, 'owner');
  end if;

  if not exists (
    select 1 from public.chat_members
    where chat_id = v_chat_id and user_id = p_target_user_id
  ) then
    insert into public.chat_members (chat_id, user_id, member_role)
    values (v_chat_id, p_target_user_id, 'member');
  end if;

  insert into public.messages (
    chat_id, sender_id, content, message_type, sender_community_name
  )
  values (
    v_chat_id, v_actor, v_text, 'text', v_community_name
  );

  return v_chat_id;
end;
$$;

revoke all on function public.kg_community_dm_send_one(uuid, uuid, text) from public, anon, authenticated;

create or replace function public.kg_community_send_dm(
  p_community_id uuid,
  p_target_user_id uuid,
  p_message text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_chat_id uuid;
begin
  v_chat_id := public.kg_community_dm_send_one(
    p_community_id, p_target_user_id, p_message
  );
  return jsonb_build_object('sent_count', 1, 'chat_id', v_chat_id);
end;
$$;

create or replace function public.kg_community_broadcast_dm(
  p_community_id uuid,
  p_message text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_global_role text;
  v_community_role text;
  v_target record;
  v_sent integer := 0;
begin
  if v_actor is null then
    raise exception 'Необходима авторизация';
  end if;

  select role into v_global_role from public.profiles where id = v_actor;
  select role into v_community_role
  from public.kg_community_members
  where community_id = p_community_id and user_id = v_actor
  limit 1;

  if coalesce(v_global_role, '') not in ('creator', 'deputy')
     and coalesce(v_community_role, '') not in ('owner', 'admin') then
    raise exception 'Нет прав отправлять сообщения от имени этого сообщества';
  end if;

  for v_target in
    select id
    from public.profiles
    where id <> v_actor
      and coalesce(is_banned, false) = false
    order by id
  loop
    perform public.kg_community_dm_send_one(
      p_community_id, v_target.id, p_message
    );
    v_sent := v_sent + 1;
  end loop;

  return jsonb_build_object('sent_count', v_sent);
end;
$$;

revoke all on function public.kg_community_send_dm(uuid, uuid, text) from public, anon;
revoke all on function public.kg_community_broadcast_dm(uuid, text) from public, anon;
grant execute on function public.kg_community_send_dm(uuid, uuid, text) to authenticated;
grant execute on function public.kg_community_broadcast_dm(uuid, text) to authenticated;
