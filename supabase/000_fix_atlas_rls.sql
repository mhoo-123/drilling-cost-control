-- Lock the 4 atlas tables flagged by the Supabase security advisor. They are only used
-- by postgres-owned functions (the owner bypasses RLS) and anon/authenticated have no grants.
alter table atlas.ask_quota enable row level security;
alter table atlas.work_profiles enable row level security;
alter table atlas.work_jobs enable row level security;
alter table atlas.work_events enable row level security;
