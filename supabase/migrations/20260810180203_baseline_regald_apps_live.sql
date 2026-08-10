-- Schema-only baseline captured from the live regald-apps project on 2026-08-10.
--
-- This migration intentionally contains no seed/application rows, auth users,
-- credentials, API keys, or other secrets. The INSERT below exists only inside
-- the auth trigger function that creates a profile for a newly registered user.
--
-- This is the pre-hardening state. Always apply the following
-- harden_blog_authorization migration in the same release sequence.

create table if not exists public.categories (
  id uuid default gen_random_uuid() primary key,
  slug text not null unique,
  sort_order integer default 0,
  created_at timestamptz default now(),
  name jsonb,
  description jsonb
);

create table if not exists public.posts (
  id uuid default gen_random_uuid() primary key,
  slug text not null unique,
  type text not null default 'text' check (type in ('text', 'video')),
  youtube_url text,
  duration text,
  tags text[] default '{}',
  category_id uuid references public.categories(id),
  draft boolean default true,
  published_at timestamptz default now(),
  created_at timestamptz default now(),
  updated_at timestamptz default now(),
  title jsonb,
  description jsonb,
  content jsonb
);

create table if not exists public.tags (
  id uuid default gen_random_uuid() primary key,
  name text not null unique,
  slug text not null unique,
  created_at timestamptz default now()
);

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text,
  avatar_url text,
  is_admin boolean default false,
  is_blocked boolean default false,
  blocked_reason text,
  blocked_at timestamptz,
  created_at timestamptz default now()
);

create table if not exists public.comments (
  id uuid default gen_random_uuid() primary key,
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  content text not null check (char_length(content) > 0 and char_length(content) <= 2000),
  created_at timestamptz default now()
);

create table if not exists public.ratings (
  id uuid default gen_random_uuid() primary key,
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  value integer not null check (value >= 1 and value <= 5),
  created_at timestamptz default now(),
  unique (post_id, user_id)
);

create table if not exists public.roadmap_topics (
  id uuid default gen_random_uuid() primary key,
  sort_order integer default 0,
  created_at timestamptz default now(),
  title jsonb,
  description jsonb,
  slug text unique,
  privacy_policy text,
  play_store_url text
);

create table if not exists public.roadmap_items (
  id uuid default gen_random_uuid() primary key,
  topic_id uuid not null references public.roadmap_topics(id) on delete cascade,
  status text not null default 'todo' check (status in ('todo', 'in_progress', 'done')),
  sort_order integer default 0,
  created_at timestamptz default now(),
  title jsonb
);

create index if not exists idx_posts_slug
  on public.posts using btree (slug);
create index if not exists idx_posts_feed
  on public.posts using btree (draft, published_at desc);
create index if not exists idx_comments_post
  on public.comments using btree (post_id, created_at desc);
create index if not exists idx_ratings_post
  on public.ratings using btree (post_id);

alter table public.categories enable row level security;
alter table public.posts enable row level security;
alter table public.tags enable row level security;
alter table public.profiles enable row level security;
alter table public.comments enable row level security;
alter table public.ratings enable row level security;
alter table public.roadmap_topics enable row level security;
alter table public.roadmap_items enable row level security;

drop policy if exists "cat_select" on public.categories;
create policy "cat_select"
  on public.categories
  as permissive
  for select
  to public
  using (true);

drop policy if exists "cat_admin" on public.categories;
create policy "cat_admin"
  on public.categories
  as permissive
  for all
  to authenticated
  using (true)
  with check (true);

drop policy if exists "posts_public" on public.posts;
create policy "posts_public"
  on public.posts
  as permissive
  for select
  to public
  using (draft = false);

drop policy if exists "posts_auth_select" on public.posts;
create policy "posts_auth_select"
  on public.posts
  as permissive
  for select
  to authenticated
  using (true);

drop policy if exists "posts_auth_all" on public.posts;
create policy "posts_auth_all"
  on public.posts
  as permissive
  for all
  to authenticated
  using (true)
  with check (true);

drop policy if exists "tags_select" on public.tags;
create policy "tags_select"
  on public.tags
  as permissive
  for select
  to public
  using (true);

drop policy if exists "tags_admin" on public.tags;
create policy "tags_admin"
  on public.tags
  as permissive
  for all
  to authenticated
  using (true)
  with check (true);

drop policy if exists "profiles_select" on public.profiles;
create policy "profiles_select"
  on public.profiles
  as permissive
  for select
  to public
  using (true);

drop policy if exists "profiles_update" on public.profiles;
create policy "profiles_update"
  on public.profiles
  as permissive
  for update
  to public
  using (auth.uid() = id);

drop policy if exists "profiles_insert" on public.profiles;
create policy "profiles_insert"
  on public.profiles
  as permissive
  for insert
  to public
  with check (auth.uid() = id);

drop policy if exists "comments_select" on public.comments;
create policy "comments_select"
  on public.comments
  as permissive
  for select
  to public
  using (true);

drop policy if exists "comments_insert" on public.comments;
create policy "comments_insert"
  on public.comments
  as permissive
  for insert
  to authenticated
  with check (
    auth.uid() = user_id
    and not exists (
      select 1
      from public.profiles
      where id = auth.uid() and is_blocked = true
    )
  );

drop policy if exists "comments_delete" on public.comments;
create policy "comments_delete"
  on public.comments
  as permissive
  for delete
  to authenticated
  using (
    auth.uid() = user_id
    or exists (
      select 1
      from public.profiles
      where id = auth.uid() and is_admin = true
    )
  );

drop policy if exists "ratings_select" on public.ratings;
create policy "ratings_select"
  on public.ratings
  as permissive
  for select
  to public
  using (true);

drop policy if exists "ratings_insert" on public.ratings;
create policy "ratings_insert"
  on public.ratings
  as permissive
  for insert
  to authenticated
  with check (
    auth.uid() = user_id
    and not exists (
      select 1
      from public.profiles
      where id = auth.uid() and is_blocked = true
    )
  );

drop policy if exists "ratings_update" on public.ratings;
create policy "ratings_update"
  on public.ratings
  as permissive
  for update
  to authenticated
  using (auth.uid() = user_id);

drop policy if exists "rt_select" on public.roadmap_topics;
create policy "rt_select"
  on public.roadmap_topics
  as permissive
  for select
  to public
  using (true);

drop policy if exists "rt_admin" on public.roadmap_topics;
create policy "rt_admin"
  on public.roadmap_topics
  as permissive
  for all
  to authenticated
  using (true)
  with check (true);

drop policy if exists "ri_select" on public.roadmap_items;
create policy "ri_select"
  on public.roadmap_items
  as permissive
  for select
  to public
  using (true);

drop policy if exists "ri_admin" on public.roadmap_items;
create policy "ri_admin"
  on public.roadmap_items
  as permissive
  for all
  to authenticated
  using (true)
  with check (true);

create or replace function public.update_updated_at()
returns trigger
language plpgsql
as $function$
begin
  new.updated_at = now();
  return new;
end;
$function$;

drop trigger if exists posts_updated_at on public.posts;
create trigger posts_updated_at
  before update on public.posts
  for each row
  execute function public.update_updated_at();

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
as $function$
begin
  insert into public.profiles (id, display_name, avatar_url)
  values (
    new.id,
    coalesce(
      new.raw_user_meta_data->>'full_name',
      new.raw_user_meta_data->>'name',
      split_part(new.email, '@', 1)
    ),
    coalesce(new.raw_user_meta_data->>'avatar_url', null)
  );
  return new;
end;
$function$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row
  execute function public.handle_new_user();

grant all on table
  public.categories,
  public.posts,
  public.tags,
  public.profiles,
  public.comments,
  public.ratings,
  public.roadmap_topics,
  public.roadmap_items
to anon, authenticated, service_role;

grant execute on function public.update_updated_at()
  to anon, authenticated, service_role;
grant execute on function public.handle_new_user()
  to anon, authenticated, service_role;
