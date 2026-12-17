-- KolorGram: управление участниками групп
-- Выполнить один раз в Supabase SQL Editor.
alter table public.chat_members
  add column if not exists is_muted boolean not null default false,
  add column if not exists muted_until timestamptz;

create or replace function public.kg_group_members(p_chat_id uuid)
returns table(user_id uuid, username text, display_name text, member_role text, is_muted boolean, muted_until timestamptz, joined_at timestamptz)
language plpgsql security definer set search_path=pg_catalog, public
as $$
begin
  if auth.uid() is null then raise exception 'Требуется авторизация'; end if;
  if not exists(select 1 from public.chat_members cm where cm.chat_id=p_chat_id and cm.user_id=auth.uid()) then
    raise exception 'Вы не состоите в этой группе';
  end if;
  if not exists(select 1 from public.chats c where c.id=p_chat_id and c.type='group') then
    raise exception 'Это не групповой чат';
  end if;
  return query
    select cm.user_id, p.username, coalesce(p.display_name,p.username), cm.member_role,
           cm.is_muted, cm.muted_until, cm.joined_at
    from public.chat_members cm
    left join public.profiles p on p.id=cm.user_id
    where cm.chat_id=p_chat_id
    order by case cm.member_role when 'owner' then 0 when 'admin' then 1 else 2 end, cm.joined_at;
end;
$$;

create or replace function public.kg_group_set_admin(p_chat_id uuid,p_user_id uuid,p_make_admin boolean)
returns void language plpgsql security definer set search_path=pg_catalog, public
as $$
declare v_actor_role text; v_target_role text;
begin
  if auth.uid() is null then raise exception 'Требуется авторизация'; end if;
  if not exists(select 1 from public.chats c where c.id=p_chat_id and c.type='group') then raise exception 'Это не групповой чат'; end if;
  select member_role into v_actor_role from public.chat_members where chat_id=p_chat_id and user_id=auth.uid();
  if coalesce(v_actor_role,'') <> 'owner' then raise exception 'Назначать и снимать администраторов может только владелец группы'; end if;
  select member_role into v_target_role from public.chat_members where chat_id=p_chat_id and user_id=p_user_id;
  if not found then raise exception 'Участник не найден'; end if;
  if v_target_role='owner' then raise exception 'Нельзя изменить владельца группы'; end if;
  update public.chat_members set member_role=case when p_make_admin then 'admin' else 'member' end
    where chat_id=p_chat_id and user_id=p_user_id;
end;
$$;

create or replace function public.kg_group_kick(p_chat_id uuid,p_user_id uuid)
returns void language plpgsql security definer set search_path=pg_catalog, public
as $$
declare v_actor_role text; v_target_role text;
begin
  if auth.uid() is null then raise exception 'Требуется авторизация'; end if;
  if not exists(select 1 from public.chats c where c.id=p_chat_id and c.type='group') then raise exception 'Это не групповой чат'; end if;
  select member_role into v_actor_role from public.chat_members where chat_id=p_chat_id and user_id=auth.uid();
  if coalesce(v_actor_role,'') not in ('owner','admin') then raise exception 'Недостаточно прав'; end if;
  select member_role into v_target_role from public.chat_members where chat_id=p_chat_id and user_id=p_user_id;
  if not found then raise exception 'Участник не найден'; end if;
  if v_target_role='owner' or (v_target_role='admin' and v_actor_role<>'owner') then
    raise exception 'Нельзя исключить этого участника';
  end if;
  if p_user_id=auth.uid() then raise exception 'Нельзя исключить самого себя'; end if;
  delete from public.chat_members where chat_id=p_chat_id and user_id=p_user_id;
end;
$$;

create or replace function public.kg_group_mute(p_chat_id uuid,p_user_id uuid,p_minutes integer)
returns void language plpgsql security definer set search_path=pg_catalog, public
as $$
declare v_actor_role text; v_target_role text;
begin
  if auth.uid() is null then raise exception 'Требуется авторизация'; end if;
  if not exists(select 1 from public.chats c where c.id=p_chat_id and c.type='group') then raise exception 'Это не групповой чат'; end if;
  select member_role into v_actor_role from public.chat_members where chat_id=p_chat_id and user_id=auth.uid();
  if coalesce(v_actor_role,'') not in ('owner','admin') then raise exception 'Недостаточно прав'; end if;
  select member_role into v_target_role from public.chat_members where chat_id=p_chat_id and user_id=p_user_id;
  if not found then raise exception 'Участник не найден'; end if;
  if v_target_role='owner' or (v_target_role='admin' and v_actor_role<>'owner') then
    raise exception 'Нельзя изменить ограничения этого участника';
  end if;
  if p_user_id=auth.uid() then raise exception 'Нельзя ограничить самого себя'; end if;
  if p_minutes=0 then
    update public.chat_members set is_muted=false,muted_until=null where chat_id=p_chat_id and user_id=p_user_id;
  elsif p_minutes between 1 and 10080 then
    update public.chat_members set is_muted=true,muted_until=now()+make_interval(mins=>p_minutes)
      where chat_id=p_chat_id and user_id=p_user_id;
  else
    raise exception 'Укажите срок от 1 минуты до 7 дней или 0 для снятия мута';
  end if;
end;
$$;

create or replace function public.kg_group_invite(p_chat_id uuid,p_user_id uuid)
returns void language plpgsql security definer set search_path=pg_catalog, public
as $$
declare v_actor_role text;
begin
  if auth.uid() is null then raise exception 'Требуется авторизация'; end if;
  if not exists(select 1 from public.chats c where c.id=p_chat_id and c.type='group') then raise exception 'Это не групповой чат'; end if;
  select member_role into v_actor_role from public.chat_members where chat_id=p_chat_id and user_id=auth.uid();
  if coalesce(v_actor_role,'') not in ('owner','admin') then raise exception 'Приглашать участников могут только владелец и администраторы'; end if;
  insert into public.chat_members(chat_id,user_id,member_role)
    values(p_chat_id,p_user_id,'member') on conflict(chat_id,user_id) do nothing;
end;
$$;

-- Запрет отправки сообщений участником, пока действует мут.
create or replace function public.kg_block_muted_group_message()
returns trigger language plpgsql security definer set search_path=pg_catalog, public
as $$
begin
  if exists(
    select 1 from public.chats c
    join public.chat_members cm on cm.chat_id=c.id
    where c.id=new.chat_id and c.type='group' and cm.user_id=new.sender_id
      and cm.is_muted=true and (cm.muted_until is null or cm.muted_until>now())
  ) then
    raise exception 'Вы временно не можете отправлять сообщения в этой группе';
  end if;
  return new;
end;
$$;
drop trigger if exists kg_block_muted_group_message on public.messages;
create trigger kg_block_muted_group_message before insert on public.messages
for each row execute function public.kg_block_muted_group_message();

revoke all on function public.kg_group_members(uuid) from public, anon;
revoke all on function public.kg_group_set_admin(uuid,uuid,boolean) from public, anon;
revoke all on function public.kg_group_kick(uuid,uuid) from public, anon;
revoke all on function public.kg_group_mute(uuid,uuid,integer) from public, anon;
revoke all on function public.kg_group_invite(uuid,uuid) from public, anon;
revoke all on function public.kg_block_muted_group_message() from public, anon;

grant execute on function public.kg_group_members(uuid) to authenticated;
grant execute on function public.kg_group_set_admin(uuid,uuid,boolean) to authenticated;
grant execute on function public.kg_group_kick(uuid,uuid) to authenticated;
grant execute on function public.kg_group_mute(uuid,uuid,integer) to authenticated;
grant execute on function public.kg_group_invite(uuid,uuid) to authenticated;
