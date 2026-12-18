-- KolorGram media system v2
-- Run in Supabase Dashboard -> SQL Editor.
-- This migration changes bucket limits/types only. It does not delete files or disable RLS.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'profile-media',
  'profile-media',
  true,
  5242880,
  array['image/jpeg','image/png','image/webp','image/gif']
)
on conflict (id) do update set
  public = true,
  file_size_limit = 5242880,
  allowed_mime_types = array['image/jpeg','image/png','image/webp','image/gif'];

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'attachments',
  'attachments',
  false,
  10485760,
  null
)
on conflict (id) do update set
  public = false,
  file_size_limit = 10485760,
  allowed_mime_types = null;

-- Keep the existing storage.objects RLS policies:
-- profile-media: authenticated users can upload only under their own auth.uid() folder.
-- attachments: authenticated chat members can upload/read only inside their chat folder.
-- Do not make the private attachments bucket public.
