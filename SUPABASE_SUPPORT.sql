-- KolorGram support chat security functions
-- Run once in Supabase SQL Editor. No tables are dropped or reset.
-- These SECURITY DEFINER functions validate the signed-in user before writing.

create or replace function public.kg_create_support_ticket(
  p_subject text,
  p_message text
)
returns uuid
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_ticket_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Требуется авторизация';
  end if;
  if length(trim(coalesce(p_message, ''))) = 0 then
    raise exception 'Сообщение не может быть пустым';
  end if;
  if length(p_message) > 4000 or length(coalesce(p_subject, '')) > 120 then
    raise exception 'Превышен допустимый размер обращения';
  end if;

  insert into public.support_tickets(user_id, subject, message, status)
  values (auth.uid(), coalesce(nullif(trim(p_subject), ''), 'Обращение из KolorGram'), trim(p_message), 'open')
  returning id into v_ticket_id;

  return v_ticket_id;
end;
$$;

create or replace function public.kg_reply_support_ticket(
  p_ticket_id uuid,
  p_message text
)
returns uuid
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_owner uuid;
  v_status text;
  v_role text;
  v_reply_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Требуется авторизация';
  end if;
  if length(trim(coalesce(p_message, ''))) = 0 or length(p_message) > 4000 then
    raise exception 'Сообщение пустое или превышает 4000 символов';
  end if;

  select user_id, status into v_owner, v_status
  from public.support_tickets
  where id = p_ticket_id
  for update;

  if not found then
    raise exception 'Обращение не найдено';
  end if;

  select coalesce(role, 'user') into v_role
  from public.profiles
  where id = auth.uid();

  if auth.uid() <> v_owner
     and coalesce(v_role, 'user') not in
       ('creator', 'deputy', 'admin', 'senior_moderator', 'moderator', 'support') then
    raise exception 'Нет доступа к этому обращению';
  end if;

  if coalesce(v_status, 'open') = 'closed' then
    raise exception 'Обращение закрыто';
  end if;

  insert into public.support_replies(ticket_id, sender_id, message)
  values (p_ticket_id, auth.uid(), trim(p_message))
  returning id into v_reply_id;

  return v_reply_id;
end;
$$;

revoke all on function public.kg_create_support_ticket(text, text) from public;
revoke all on function public.kg_reply_support_ticket(uuid, text) from public;
grant execute on function public.kg_create_support_ticket(text, text) to authenticated;
grant execute on function public.kg_reply_support_ticket(uuid, text) to authenticated;
