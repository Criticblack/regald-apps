-- Harden the existing Regald Apps blog before the project accepts users from
-- other applications. This migration intentionally changes no application data.

begin;

-- ---------------------------------------------------------------------------
-- Private authorization helpers
-- ---------------------------------------------------------------------------

create schema if not exists regald_private;

revoke all on schema regald_private from public, anon, authenticated;
grant usage on schema regald_private to authenticated;

create or replace function regald_private.is_blog_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.profiles as profile
    where profile.id = (select auth.uid())
      and profile.is_admin is true
  );
$$;

create or replace function regald_private.is_current_blog_user_blocked()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  -- Missing profiles fail closed. The auth trigger normally creates the row.
  select coalesce(
    (
      select profile.is_blocked
      from public.profiles as profile
      where profile.id = (select auth.uid())
    ),
    true
  );
$$;

revoke all on function regald_private.is_blog_admin()
  from public, anon, authenticated, service_role;
revoke all on function regald_private.is_current_blog_user_blocked()
  from public, anon, authenticated, service_role;
grant execute on function regald_private.is_blog_admin()
  to authenticated;
grant execute on function regald_private.is_current_blog_user_blocked()
  to authenticated;

-- ---------------------------------------------------------------------------
-- Remove broad policies and rebuild least-privilege RLS
-- ---------------------------------------------------------------------------

drop policy if exists cat_admin on public.categories;
drop policy if exists cat_select on public.categories;
create policy categories_public_select
  on public.categories for select
  to anon, authenticated
  using (true);
create policy categories_admin_insert
  on public.categories for insert
  to authenticated
  with check ((select regald_private.is_blog_admin()));
create policy categories_admin_update
  on public.categories for update
  to authenticated
  using ((select regald_private.is_blog_admin()))
  with check ((select regald_private.is_blog_admin()));
create policy categories_admin_delete
  on public.categories for delete
  to authenticated
  using ((select regald_private.is_blog_admin()));

drop policy if exists posts_auth_all on public.posts;
drop policy if exists posts_auth_select on public.posts;
drop policy if exists posts_public on public.posts;
create policy posts_anon_select
  on public.posts for select
  to anon
  using (draft is false);
create policy posts_authenticated_select
  on public.posts for select
  to authenticated
  using (
    draft is false
    or (select regald_private.is_blog_admin())
  );
create policy posts_admin_insert
  on public.posts for insert
  to authenticated
  with check ((select regald_private.is_blog_admin()));
create policy posts_admin_update
  on public.posts for update
  to authenticated
  using ((select regald_private.is_blog_admin()))
  with check ((select regald_private.is_blog_admin()));
create policy posts_admin_delete
  on public.posts for delete
  to authenticated
  using ((select regald_private.is_blog_admin()));

drop policy if exists tags_admin on public.tags;
drop policy if exists tags_select on public.tags;
create policy tags_public_select
  on public.tags for select
  to anon, authenticated
  using (true);
create policy tags_admin_insert
  on public.tags for insert
  to authenticated
  with check ((select regald_private.is_blog_admin()));
create policy tags_admin_update
  on public.tags for update
  to authenticated
  using ((select regald_private.is_blog_admin()))
  with check ((select regald_private.is_blog_admin()));
create policy tags_admin_delete
  on public.tags for delete
  to authenticated
  using ((select regald_private.is_blog_admin()));

drop policy if exists profiles_select on public.profiles;
drop policy if exists profiles_update on public.profiles;
drop policy if exists profiles_insert on public.profiles;
create policy profiles_public_identity_select
  on public.profiles for select
  to anon
  using (
    exists (
      select 1
      from public.comments as comment
      where comment.user_id = profiles.id
    )
  );
create policy profiles_authenticated_select
  on public.profiles for select
  to authenticated
  using (
    exists (
      select 1
      from public.comments as comment
      where comment.user_id = profiles.id
    )
    or (select auth.uid()) = id
    or (select regald_private.is_blog_admin())
  );
create policy profiles_self_update
  on public.profiles for update
  to authenticated
  using ((select auth.uid()) = id)
  with check ((select auth.uid()) = id);

drop policy if exists comments_select on public.comments;
drop policy if exists comments_insert on public.comments;
drop policy if exists comments_delete on public.comments;
create policy comments_public_select
  on public.comments for select
  to anon, authenticated
  using (true);
create policy comments_owner_insert
  on public.comments for insert
  to authenticated
  with check (
    (select auth.uid()) = user_id
    and not (select regald_private.is_current_blog_user_blocked())
  );
create policy comments_owner_or_admin_delete
  on public.comments for delete
  to authenticated
  using (
    (select auth.uid()) = user_id
    or (select regald_private.is_blog_admin())
  );

drop policy if exists ratings_select on public.ratings;
drop policy if exists ratings_insert on public.ratings;
drop policy if exists ratings_update on public.ratings;
create policy ratings_public_select
  on public.ratings for select
  to anon, authenticated
  using (true);
create policy ratings_owner_insert
  on public.ratings for insert
  to authenticated
  with check (
    (select auth.uid()) = user_id
    and not (select regald_private.is_current_blog_user_blocked())
  );
create policy ratings_owner_update
  on public.ratings for update
  to authenticated
  using (
    (select auth.uid()) = user_id
    and not (select regald_private.is_current_blog_user_blocked())
  )
  with check (
    (select auth.uid()) = user_id
    and not (select regald_private.is_current_blog_user_blocked())
  );

drop policy if exists rt_admin on public.roadmap_topics;
drop policy if exists rt_select on public.roadmap_topics;
create policy roadmap_topics_public_select
  on public.roadmap_topics for select
  to anon, authenticated
  using (true);
create policy roadmap_topics_admin_insert
  on public.roadmap_topics for insert
  to authenticated
  with check ((select regald_private.is_blog_admin()));
create policy roadmap_topics_admin_update
  on public.roadmap_topics for update
  to authenticated
  using ((select regald_private.is_blog_admin()))
  with check ((select regald_private.is_blog_admin()));
create policy roadmap_topics_admin_delete
  on public.roadmap_topics for delete
  to authenticated
  using ((select regald_private.is_blog_admin()));

drop policy if exists ri_admin on public.roadmap_items;
drop policy if exists ri_select on public.roadmap_items;
create policy roadmap_items_public_select
  on public.roadmap_items for select
  to anon, authenticated
  using (true);
create policy roadmap_items_admin_insert
  on public.roadmap_items for insert
  to authenticated
  with check ((select regald_private.is_blog_admin()));
create policy roadmap_items_admin_update
  on public.roadmap_items for update
  to authenticated
  using ((select regald_private.is_blog_admin()))
  with check ((select regald_private.is_blog_admin()));
create policy roadmap_items_admin_delete
  on public.roadmap_items for delete
  to authenticated
  using ((select regald_private.is_blog_admin()));

alter table public.categories force row level security;
alter table public.posts force row level security;
alter table public.tags force row level security;
alter table public.profiles force row level security;
alter table public.comments force row level security;
alter table public.ratings force row level security;
alter table public.roadmap_topics force row level security;
alter table public.roadmap_items force row level security;

create index if not exists idx_comments_user_id
  on public.comments (user_id);
create index if not exists idx_ratings_user_id
  on public.ratings (user_id);
create index if not exists idx_posts_category_id
  on public.posts (category_id);
create index if not exists idx_roadmap_items_topic_id
  on public.roadmap_items (topic_id);

-- ---------------------------------------------------------------------------
-- Exact Data API privileges
-- ---------------------------------------------------------------------------

revoke all on table
  public.categories,
  public.posts,
  public.tags,
  public.profiles,
  public.comments,
  public.ratings,
  public.roadmap_topics,
  public.roadmap_items
from public, anon, authenticated;

grant select on table
  public.categories,
  public.posts,
  public.tags,
  public.comments,
  public.ratings,
  public.roadmap_topics,
  public.roadmap_items
to anon, authenticated;

grant insert, update, delete on table
  public.categories,
  public.posts,
  public.tags,
  public.roadmap_topics,
  public.roadmap_items
to authenticated;

grant insert, delete on table public.comments to authenticated;
grant insert on table public.ratings to authenticated;
grant update (value) on table public.ratings to authenticated;

-- Only public identity fields are readable through the profiles table. Admin
-- state is available exclusively through the guarded admin RPC below.
grant select (id, display_name, avatar_url)
  on table public.profiles to anon, authenticated;
grant update (display_name, avatar_url)
  on table public.profiles to authenticated;

-- Keep future public objects opt-in instead of inheriting the legacy broad
-- privileges captured by the baseline.
alter default privileges for role postgres in schema public
  revoke all on tables from public, anon, authenticated;
alter default privileges for role postgres in schema public
  revoke all on sequences from public, anon, authenticated;
alter default privileges for role postgres in schema public
  revoke execute on functions from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Harden trigger functions
-- ---------------------------------------------------------------------------

create or replace function public.update_updated_at()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  new.updated_at = statement_timestamp();
  return new;
end;
$$;

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, display_name, avatar_url)
  values (
    new.id,
    coalesce(
      nullif(btrim(new.raw_user_meta_data->>'full_name'), ''),
      nullif(btrim(new.raw_user_meta_data->>'name'), ''),
      'Utilizator'
    ),
    new.raw_user_meta_data->>'avatar_url'
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

revoke all on function public.update_updated_at()
  from public, anon, authenticated, service_role;
revoke all on function public.handle_new_user()
  from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Guarded admin operations
-- ---------------------------------------------------------------------------

create or replace function regald_private.blog_admin_list_profiles_internal()
returns table (
  id uuid,
  display_name text,
  avatar_url text,
  is_admin boolean,
  is_blocked boolean,
  blocked_reason text,
  blocked_at timestamptz,
  created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select regald_private.is_blog_admin()) then
    raise exception 'blog administrator privileges required'
      using errcode = '42501';
  end if;

  return query
  select
    profile.id,
    profile.display_name,
    profile.avatar_url,
    profile.is_admin,
    profile.is_blocked,
    profile.blocked_reason,
    profile.blocked_at,
    profile.created_at
  from public.profiles as profile
  order by profile.created_at desc nulls last, profile.id;
end;
$$;

create or replace function regald_private.blog_admin_set_block_internal(
  p_user_id uuid,
  p_blocked boolean,
  p_reason text default null
)
returns boolean
language plpgsql
volatile
security definer
set search_path = ''
as $$
begin
  if not (select regald_private.is_blog_admin()) then
    raise exception 'blog administrator privileges required'
      using errcode = '42501';
  end if;
  if p_user_id is null or p_blocked is null then
    raise exception 'user id and blocked state are required'
      using errcode = '22023';
  end if;
  if p_reason is not null and char_length(p_reason) > 500 then
    raise exception 'block reason is too long'
      using errcode = '22023';
  end if;

  update public.profiles as profile
  set
    is_blocked = p_blocked,
    blocked_reason = case
      when p_blocked then nullif(btrim(p_reason), '')
      else null
    end,
    blocked_at = case when p_blocked then clock_timestamp() else null end
  where profile.id = p_user_id
    and profile.is_admin is not true;

  if not found then
    raise exception 'profile not found or protected administrator profile'
      using errcode = '22023';
  end if;
  return true;
end;
$$;

revoke all on function regald_private.blog_admin_list_profiles_internal()
  from public, anon, authenticated, service_role;
revoke all on function regald_private.blog_admin_set_block_internal(uuid, boolean, text)
  from public, anon, authenticated, service_role;
grant execute on function regald_private.blog_admin_list_profiles_internal()
  to authenticated;
grant execute on function regald_private.blog_admin_set_block_internal(uuid, boolean, text)
  to authenticated;

create or replace function public.blog_admin_list_profiles_v1()
returns table (
  id uuid,
  display_name text,
  avatar_url text,
  is_admin boolean,
  is_blocked boolean,
  blocked_reason text,
  blocked_at timestamptz,
  created_at timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$
  select *
  from regald_private.blog_admin_list_profiles_internal();
$$;

create or replace function public.blog_admin_set_block_v1(
  p_user_id uuid,
  p_blocked boolean,
  p_reason text default null
)
returns boolean
language sql
volatile
security invoker
set search_path = ''
as $$
  select regald_private.blog_admin_set_block_internal(
    p_user_id,
    p_blocked,
    p_reason
  );
$$;

revoke all on function public.blog_admin_list_profiles_v1()
  from public, anon, authenticated, service_role;
revoke all on function public.blog_admin_set_block_v1(uuid, boolean, text)
  from public, anon, authenticated, service_role;
grant execute on function public.blog_admin_list_profiles_v1()
  to authenticated;
grant execute on function public.blog_admin_set_block_v1(uuid, boolean, text)
  to authenticated;

commit;
