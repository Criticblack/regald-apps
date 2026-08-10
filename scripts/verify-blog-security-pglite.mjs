import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { PGlite } from '@electric-sql/pglite';

const ADMIN_ID = '11111111-1111-4111-8111-111111111111';
const USER_ID = '22222222-2222-4222-8222-222222222222';
const CATEGORY_ID = '33333333-3333-4333-8333-333333333333';
const PUBLISHED_POST_ID = '44444444-4444-4444-8444-444444444444';
const DRAFT_POST_ID = '55555555-5555-4555-8555-555555555555';

const baseline = await readFile(
  new URL('../supabase/migrations/20260810180203_baseline_regald_apps_live.sql', import.meta.url),
  'utf8',
);
const hardening = await readFile(
  new URL('../supabase/migrations/20260810180228_harden_blog_authorization.sql', import.meta.url),
  'utf8',
);
const mementoSync = await readFile(
  new URL('../supabase/migrations/20260810180319_memento_sync_v1.sql', import.meta.url),
  'utf8',
);
const mementoIndexes = await readFile(
  new URL('../supabase/migrations/20260810180326_memento_sync_fk_indexes_v1.sql', import.meta.url),
  'utf8',
);

const db = new PGlite();

async function asRole(role, userId, operation) {
  await db.exec(`reset role; set role ${role};`);
  await db.query(`select set_config('request.jwt.claim.sub', $1, false)`, [userId ?? '']);
  try {
    return await operation();
  } finally {
    await db.exec(`reset role; select set_config('request.jwt.claim.sub', '', false);`);
  }
}

async function expectDenied(operation, label) {
  let denied = false;
  try {
    await operation();
  } catch (error) {
    denied = /permission denied|row-level security|administrator privileges required|protected administrator profile/i.test(
      error.message,
    );
    if (!denied) throw error;
  }
  assert.equal(denied, true, `${label} should be denied`);
}

try {
  await db.exec(`
    create role anon nologin;
    create role authenticated nologin;
    create role service_role nologin bypassrls;

    create schema auth;
    create table auth.users (
      id uuid primary key,
      email text,
      raw_user_meta_data jsonb not null default '{}'::jsonb
    );

    create function auth.uid()
    returns uuid
    language sql
    stable
    set search_path = ''
    as $$
      select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid;
    $$;

    grant usage on schema auth to anon, authenticated, service_role;
    grant execute on function auth.uid() to public;
  `);

  await db.exec(baseline);
  await db.exec(hardening);
  await db.exec(mementoSync);
  await db.exec(mementoIndexes);

  await db.query(
    `insert into auth.users (id, email, raw_user_meta_data)
     values
       ($1, 'admin@example.test', '{"full_name":"Admin"}'::jsonb),
       ($2, 'private-prefix@example.test', '{}'::jsonb)`,
    [ADMIN_ID, USER_ID],
  );
  await db.query(`update public.profiles set is_admin = true where id = $1`, [ADMIN_ID]);

  const fallback = await db.query(
    `select display_name from public.profiles where id = $1`,
    [USER_ID],
  );
  assert.equal(fallback.rows[0].display_name, 'Utilizator');

  await asRole('authenticated', ADMIN_ID, async () => {
    await db.query(
      `insert into public.categories (id, slug, name)
       values ($1, 'security', '{"ro":"Securitate"}'::jsonb)`,
      [CATEGORY_ID],
    );
    await db.query(
      `insert into public.posts (id, slug, type, category_id, draft, title)
       values
         ($1, 'published-security', 'text', $3, false, '{"ro":"Public"}'::jsonb),
         ($2, 'draft-security', 'text', $3, true, '{"ro":"Draft"}'::jsonb)`,
      [PUBLISHED_POST_ID, DRAFT_POST_ID, CATEGORY_ID],
    );
  });

  await expectDenied(
    () => asRole('authenticated', USER_ID, () => db.query(
      `insert into public.categories (slug, name)
       values ('forbidden', '{"ro":"Interzis"}'::jsonb)`,
    )),
    'non-admin category insert',
  );

  const publishedForAnon = await asRole('anon', null, () => db.query(
    `select id from public.posts order by id`,
  ));
  assert.deepEqual(publishedForAnon.rows.map((row) => row.id), [PUBLISHED_POST_ID]);

  const draftForUser = await asRole('authenticated', USER_ID, () => db.query(
    `select id from public.posts where draft is true`,
  ));
  assert.equal(draftForUser.rows.length, 0);

  const hiddenBeforeComment = await asRole('anon', null, () => db.query(
    `select id, display_name, avatar_url from public.profiles where id = $1`,
    [USER_ID],
  ));
  assert.equal(hiddenBeforeComment.rows.length, 0);

  const ownProfile = await asRole('authenticated', USER_ID, () => db.query(
    `select id, display_name, avatar_url from public.profiles where id = $1`,
    [USER_ID],
  ));
  assert.equal(ownProfile.rows.length, 1);

  await expectDenied(
    () => asRole('authenticated', USER_ID, () => db.query(
      `select is_admin from public.profiles where id = $1`,
      [USER_ID],
    )),
    'sensitive profile select',
  );
  await expectDenied(
    () => asRole('authenticated', USER_ID, () => db.query(
      `update public.profiles set is_admin = true where id = $1`,
      [USER_ID],
    )),
    'self admin escalation',
  );

  await asRole('authenticated', USER_ID, async () => {
    await db.query(
      `update public.profiles set display_name = 'Cititor' where id = $1`,
      [USER_ID],
    );
    await db.query(
      `insert into public.comments (post_id, user_id, content)
       values ($1, $2, 'Comentariu public')`,
      [PUBLISHED_POST_ID, USER_ID],
    );
    await db.query(
      `insert into public.ratings (post_id, user_id, value)
       values ($1, $2, 4)`,
      [PUBLISHED_POST_ID, USER_ID],
    );
  });

  const visibleAfterComment = await asRole('anon', null, () => db.query(
    `select profile.display_name
     from public.comments as comment
     join public.profiles as profile on profile.id = comment.user_id
     where comment.user_id = $1`,
    [USER_ID],
  ));
  assert.equal(visibleAfterComment.rows[0].display_name, 'Cititor');

  await expectDenied(
    () => asRole('authenticated', USER_ID, () => db.query(
      `select * from public.blog_admin_list_profiles_v1()`,
    )),
    'non-admin profile administration',
  );

  const adminProfiles = await asRole('authenticated', ADMIN_ID, () => db.query(
    `select * from public.blog_admin_list_profiles_v1()`,
  ));
  assert.equal(adminProfiles.rows.length, 2);

  await asRole('authenticated', ADMIN_ID, () => db.query(
    `select public.blog_admin_set_block_v1($1, true, 'Test local')`,
    [USER_ID],
  ));

  await expectDenied(
    () => asRole('authenticated', USER_ID, () => db.query(
      `insert into public.comments (post_id, user_id, content)
       values ($1, $2, 'Blocat')`,
      [PUBLISHED_POST_ID, USER_ID],
    )),
    'blocked comment insert',
  );
  const blockedRatingUpdate = await asRole('authenticated', USER_ID, () => db.query(
      `update public.ratings set value = 5
       where post_id = $1 and user_id = $2
       returning value`,
      [PUBLISHED_POST_ID, USER_ID],
    ));
  assert.equal(blockedRatingUpdate.rows.length, 0);
  const unchangedRating = await db.query(
    `select value from public.ratings where post_id = $1 and user_id = $2`,
    [PUBLISHED_POST_ID, USER_ID],
  );
  assert.equal(unchangedRating.rows[0].value, 4);
  await expectDenied(
    () => asRole('authenticated', ADMIN_ID, () => db.query(
      `select public.blog_admin_set_block_v1($1, true, 'Forbidden')`,
      [ADMIN_ID],
    )),
    'administrator profile blocking',
  );

  const acl = await db.query(`
    select
      has_function_privilege('anon', 'public.handle_new_user()', 'execute') as anon_handle,
      has_function_privilege('authenticated', 'public.handle_new_user()', 'execute') as auth_handle,
      has_function_privilege('anon', 'public.update_updated_at()', 'execute') as anon_timestamp,
      has_function_privilege('authenticated', 'public.update_updated_at()', 'execute') as auth_timestamp,
      has_table_privilege('authenticated', 'public.categories', 'truncate') as auth_truncate,
      has_column_privilege('authenticated', 'public.profiles', 'display_name', 'update') as public_profile_update,
      has_column_privilege('authenticated', 'public.profiles', 'is_admin', 'update') as admin_profile_update;
  `);
  assert.deepEqual(acl.rows[0], {
    anon_handle: false,
    auth_handle: false,
    anon_timestamp: false,
    auth_timestamp: false,
    auth_truncate: false,
    public_profile_update: true,
    admin_profile_update: false,
  });

  const broadPolicies = await db.query(`
    select count(*)::integer as count
    from pg_policies
    where schemaname = 'public'
      and cmd = 'ALL'
      and roles::text like '%authenticated%';
  `);
  assert.equal(broadPolicies.rows[0].count, 0);

  const duplicatePermissivePolicies = await db.query(`
    select policy.tablename, policy.cmd, policy_role.role_name, count(*)::integer as count
    from pg_policies as policy
    cross join lateral unnest(policy.roles) as policy_role(role_name)
    where policy.schemaname = 'public'
      and policy.permissive = 'PERMISSIVE'
    group by policy.tablename, policy.cmd, policy_role.role_name
    having count(*) > 1;
  `);
  assert.deepEqual(duplicatePermissivePolicies.rows, []);

  const fkIndexes = await db.query(`
    select indexname
    from pg_indexes
    where schemaname = 'public'
      and indexname = any(array[
        'idx_comments_user_id',
        'idx_ratings_user_id',
        'idx_posts_category_id',
        'idx_roadmap_items_topic_id'
      ])
    order by indexname;
  `);
  assert.deepEqual(fkIndexes.rows.map((row) => row.indexname), [
    'idx_comments_user_id',
    'idx_posts_category_id',
    'idx_ratings_user_id',
    'idx_roadmap_items_topic_id',
  ]);

  console.log('PGlite security verification passed.');
} finally {
  await db.close();
}
