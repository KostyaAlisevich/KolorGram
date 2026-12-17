-- KolorGram: profiles and personal walls
alter table public.profiles
  add column if not exists avatar_url text,
  add column if not exists cover_url text,
  add column if not exists status text,
  add column if not exists accent_color text default '#a779ff',
  add column if not exists profile_theme text default 'violet';

create table if not exists public.kg_wall_posts (
  id uuid primary key default gen_random_uuid(),
  author_id uuid not null references auth.users(id) on delete cascade,
  body text not null default '',
  image_url text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint kg_wall_posts_content_check check (length(trim(body)) > 0 or image_url is not null)
);

create index if not exists kg_wall_posts_author_created_idx
  on public.kg_wall_posts(author_id, created_at desc);

alter table public.kg_wall_posts enable row level security;

drop policy if exists "Wall posts are visible to everyone" on public.kg_wall_posts;
create policy "Wall posts are visible to everyone"
  on public.kg_wall_posts for select
  to authenticated
  using (true);

drop policy if exists "Users can create their own wall posts" on public.kg_wall_posts;
create policy "Users can create their own wall posts"
  on public.kg_wall_posts for insert
  to authenticated
  with check (author_id = auth.uid());

drop policy if exists "Users can edit their own wall posts" on public.kg_wall_posts;
create policy "Users can edit their own wall posts"
  on public.kg_wall_posts for update
  to authenticated
  using (author_id = auth.uid())
  with check (author_id = auth.uid());

drop policy if exists "Users can delete their own wall posts" on public.kg_wall_posts;
create policy "Users can delete their own wall posts"
  on public.kg_wall_posts for delete
  to authenticated
  using (author_id = auth.uid());

-- Enable realtime updates for wall posts (safe to run repeatedly).
do $$
begin
  alter publication supabase_realtime add table public.kg_wall_posts;
exception when duplicate_object then
  null;
when undefined_object then
  raise notice 'Publication supabase_realtime is not available; enable Realtime for kg_wall_posts in the dashboard.';
end $$;
