-- ============================================================================
-- Hyrox Periodization Hub — complete database setup, in one file.
--
-- HOW TO USE: open your Supabase project → SQL Editor → New query →
-- paste this entire file → Run. It is safe to run twice (everything is
-- guarded with "if not exists" / "on conflict do nothing").
--
-- Contents: schema, row-level security, the plan-persistence function,
-- engine config, and the seeded workout library + benchmark definitions.
-- Generated from supabase/migrations/*.sql + supabase/seed/*.sql.
-- ============================================================================


-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0001_schema.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Hyrox Periodization Hub — core schema (Implementation Plan §3)
-- ============================================================================
-- Entity map:
--   users (auth) 1:1 athlete_profiles 1:1 athlete_state
--   athlete_profiles 1:n plans 1:n plan_phases 1:n plan_weeks 1:n sessions
--   sessions n:m workout_blocks (via session_blocks)
--   sessions 1:0..1 session_logs
--   athlete_profiles 1:n benchmark_results
--   plans n:1 races
--   plans 1:n plan_adjustments
-- ============================================================================

create extension if not exists "pgcrypto";

-- ── Enums ───────────────────────────────────────────────────────────────────
do $$ begin
  create type division_t as enum ('open', 'pro', 'doubles', 'masters_open', 'masters_pro');
exception when duplicate_object then null; end $$;

do $$ begin
  create type experience_level_t as enum ('beginner', 'intermediate', 'advanced', 'elite', 'world_class');
exception when duplicate_object then null; end $$;

do $$ begin
  create type equipment_access_t as enum ('full_gym', 'home_minimal', 'hybrid');
exception when duplicate_object then null; end $$;

do $$ begin
  create type plan_status_t as enum ('active', 'completed', 'paused', 'abandoned', 'rehab');
exception when duplicate_object then null; end $$;

do $$ begin
  create type phase_type_t as enum ('base', 'build', 'peak', 'taper');
exception when duplicate_object then null; end $$;

do $$ begin
  create type week_status_t as enum ('upcoming', 'current', 'completed', 'rebased');
exception when duplicate_object then null; end $$;

do $$ begin
  create type session_type_t as enum (
    'long_run', 'run_easy', 'run_intervals', 'compromised_run', 'strength',
    'station_work', 'full_sim', 'mobility', 'benchmark', 'race_day', 'rest'
  );
exception when duplicate_object then null; end $$;

do $$ begin
  create type session_status_t as enum ('planned', 'done', 'skipped', 'moved');
exception when duplicate_object then null; end $$;

do $$ begin
  create type block_type_t as enum ('warmup', 'main', 'mobility', 'finisher');
exception when duplicate_object then null; end $$;

do $$ begin
  create type station_t as enum (
    'ski_erg', 'sled_push', 'sled_pull', 'burpee_broad_jump', 'row',
    'farmers_carry', 'sandbag_lunges', 'wall_balls', 'run', 'general'
  );
exception when duplicate_object then null; end $$;

do $$ begin
  create type equipment_variant_t as enum ('gym', 'home');
exception when duplicate_object then null; end $$;

do $$ begin
  create type benchmark_metric_t as enum ('time_sec', 'reps', 'distance_m', 'watts');
exception when duplicate_object then null; end $$;

do $$ begin
  create type phase_context_t as enum ('start', 'mid', 'pre_race');
exception when duplicate_object then null; end $$;

do $$ begin
  create type adjustment_layer_t as enum ('micro', 'macro');
exception when duplicate_object then null; end $$;

do $$ begin
  create type adjustment_trigger_t as enum (
    'session_logged', 'missed_session', 'pause', 'acwr_high', 'acwr_low',
    'rpe_trend', 'manual_move', 'injury_flag', 'benchmark_result',
    'ai_suggestion'
  );
exception when duplicate_object then null; end $$;

-- ── races (scraped event calendar) ──────────────────────────────────────────
create table if not exists races (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  city text,
  country text,
  event_date date not null,
  division_availability jsonb not null default '{}'::jsonb,
  source_url text,
  scraped_at timestamptz not null default now()
);

-- ── athlete_profiles ────────────────────────────────────────────────────────
create table if not exists athlete_profiles (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null unique references auth.users(id) on delete cascade,
  division division_t not null default 'open',
  experience_level experience_level_t not null default 'intermediate',
  five_k_seconds int,
  -- { ski_erg_1000m: sec, wall_balls_max: reps, ... } (optional, low onboarding friction)
  station_estimates jsonb not null default '{}'::jsonb,
  training_days_per_week int not null default 4 check (training_days_per_week between 3 and 6),
  equipment_access equipment_access_t not null default 'full_gym',
  telegram_chat_id text,
  created_at timestamptz not null default now()
);

-- ── athlete_state (the "living" fitness state — written only by the engine) ──
create table if not exists athlete_state (
  profile_id uuid primary key references athlete_profiles(id) on delete cascade,
  acute_load_7d numeric not null default 0,     -- sum sRPE last 7 days
  chronic_load_28d numeric not null default 0,  -- avg weekly load last 28 days
  acwr numeric not null default 1.0,            -- acute / chronic
  -- { easy_sec_km, tempo_sec_km, interval_sec_km, race_sec_km }
  pace_zones jsonb not null default '{}'::jsonb,
  -- per-station tiers 1..3 (individualisation — PP2)
  station_tiers jsonb not null default '{}'::jsonb,
  predicted_race_time_sec int,
  last_recalc_at timestamptz not null default now()
);

-- ── plans ───────────────────────────────────────────────────────────────────
create table if not exists plans (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  race_id uuid references races(id) on delete set null,
  race_date date not null,               -- selectable even without an event
  status plan_status_t not null default 'active',
  total_weeks int not null,
  generated_at timestamptz not null default now(),
  engine_version text not null default 'v1.1',  -- important for rule iteration
  stripe_payment_id text
);
create index if not exists plans_profile_idx on plans(profile_id);

-- ── plan_phases ─────────────────────────────────────────────────────────────
create table if not exists plan_phases (
  id uuid primary key default gen_random_uuid(),
  plan_id uuid not null references plans(id) on delete cascade,
  phase_type phase_type_t not null,
  sort_order int not null,
  start_week int not null,
  end_week int not null,
  focus_description text,
  volume_multiplier numeric not null default 1.0
);
create index if not exists plan_phases_plan_idx on plan_phases(plan_id);

-- ── plan_weeks ──────────────────────────────────────────────────────────────
create table if not exists plan_weeks (
  id uuid primary key default gen_random_uuid(),
  phase_id uuid not null references plan_phases(id) on delete cascade,
  plan_id uuid not null references plans(id) on delete cascade,
  week_number int not null,               -- 1-based, plan-global
  is_deload boolean not null default false,
  is_benchmark_week boolean not null default false,
  weekly_goal text,                       -- the "why this week" explanation (PP1)
  target_sessions int not null default 4,
  status week_status_t not null default 'upcoming'
);
create index if not exists plan_weeks_plan_idx on plan_weeks(plan_id);
create unique index if not exists plan_weeks_plan_week_uidx on plan_weeks(plan_id, week_number);

-- ── sessions ────────────────────────────────────────────────────────────────
create table if not exists sessions (
  id uuid primary key default gen_random_uuid(),
  week_id uuid not null references plan_weeks(id) on delete cascade,
  plan_id uuid not null references plans(id) on delete cascade,
  day_hint int not null default 1 check (day_hint between 1 and 7),  -- movable
  session_type session_type_t not null,
  title text not null,
  planned_duration_min int not null default 45,
  intensity_rpe_target int not null default 6 check (intensity_rpe_target between 1 and 10),
  status session_status_t not null default 'planned',
  sort_order int not null default 0
);
create index if not exists sessions_week_idx on sessions(week_id);
create index if not exists sessions_plan_idx on sessions(plan_id);

-- ── workout_blocks (reusable library — own IP, read-only public) ────────────
create table if not exists workout_blocks (
  id uuid primary key default gen_random_uuid(),
  slug text unique,
  block_type block_type_t not null,
  station station_t,
  -- [{ exercise, sets, reps, load_by_division: {open, pro, ...}, distance_m, rest_sec }]
  content jsonb not null default '[]'::jsonb,
  equipment_variant equipment_variant_t not null default 'gym',
  difficulty_tier int not null default 1 check (difficulty_tier between 1 and 3),
  session_types session_type_t[] not null default '{}',
  tags text[] not null default '{}'
);
create index if not exists workout_blocks_station_idx on workout_blocks(station);

-- ── session_blocks (join) ───────────────────────────────────────────────────
create table if not exists session_blocks (
  session_id uuid not null references sessions(id) on delete cascade,
  block_id uuid not null references workout_blocks(id) on delete cascade,
  sort_order int not null default 0,
  -- engine-rendered, profile-specific overrides of template loads
  -- (incl. tier / pace-zone at generation time)
  load_adjustments jsonb not null default '{}'::jsonb,
  primary key (session_id, block_id, sort_order)
);

-- ── session_logs (1-tap logging — PP5) ──────────────────────────────────────
create table if not exists session_logs (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references sessions(id) on delete cascade,
  completed_at timestamptz not null default now(),
  completed_as_planned boolean not null default true,  -- the 1-tap case
  rpe_actual int check (rpe_actual between 1 and 10),
  duration_actual_min int,
  -- only populated on deviation: [{ block_id, load_actual, reps_actual, pace_actual_sec_km }]
  block_results jsonb,
  notes text
);
create unique index if not exists session_logs_session_uidx on session_logs(session_id);

-- ── benchmarks ──────────────────────────────────────────────────────────────
create table if not exists benchmark_definitions (
  id uuid primary key default gen_random_uuid(),
  slug text unique,
  name text not null,
  metric_type benchmark_metric_t not null,
  protocol text
);

create table if not exists benchmark_results (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  benchmark_id uuid not null references benchmark_definitions(id) on delete cascade,
  plan_id uuid references plans(id) on delete set null,
  phase_context phase_context_t not null default 'start',
  value numeric not null,
  recorded_at timestamptz not null default now()
);
create index if not exists benchmark_results_profile_idx on benchmark_results(profile_id);

-- ── plan_adjustments (audit log of the adaptive engine) ─────────────────────
create table if not exists plan_adjustments (
  id uuid primary key default gen_random_uuid(),
  plan_id uuid not null references plans(id) on delete cascade,
  layer adjustment_layer_t not null,
  trigger adjustment_trigger_t not null,
  -- e.g. { type: "tier_up", station: "wall_balls", from: 1, to: 2 }
  action_taken jsonb not null default '{}'::jsonb,
  reason text,                             -- one-sentence user-facing explanation (PP1)
  created_at timestamptz not null default now()
);
create index if not exists plan_adjustments_plan_idx on plan_adjustments(plan_id);

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0002_rls.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Row Level Security (Implementation Plan §3: "RLS überall, user-scoped;
-- Templates/Bibliothek read-only public")
-- ============================================================================
-- Ownership is anchored on athlete_profiles.user_id = auth.uid().
-- The service-role key (webhooks / engine) bypasses RLS entirely, so
-- athlete_state and plan_adjustments are written server-side.
-- ============================================================================

alter table athlete_profiles   enable row level security;
alter table athlete_state      enable row level security;
alter table plans              enable row level security;
alter table plan_phases        enable row level security;
alter table plan_weeks         enable row level security;
alter table sessions           enable row level security;
alter table session_blocks     enable row level security;
alter table session_logs       enable row level security;
alter table benchmark_results  enable row level security;
alter table plan_adjustments   enable row level security;
alter table races              enable row level security;
alter table workout_blocks     enable row level security;
alter table benchmark_definitions enable row level security;

-- Helper: does the current user own this profile id?
create or replace function owns_profile(p uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from athlete_profiles ap
    where ap.id = p and ap.user_id = auth.uid()
  );
$$;

-- Helper: does the current user own this plan id?
create or replace function owns_plan(p uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from plans pl
    join athlete_profiles ap on ap.id = pl.profile_id
    where pl.id = p and ap.user_id = auth.uid()
  );
$$;

-- ── athlete_profiles ────────────────────────────────────────────────────────
drop policy if exists ap_select on athlete_profiles;
create policy ap_select on athlete_profiles for select using (user_id = auth.uid());
drop policy if exists ap_insert on athlete_profiles;
create policy ap_insert on athlete_profiles for insert with check (user_id = auth.uid());
drop policy if exists ap_update on athlete_profiles;
create policy ap_update on athlete_profiles for update using (user_id = auth.uid());

-- ── athlete_state (read own; writes go through service role) ─────────────────
drop policy if exists as_select on athlete_state;
create policy as_select on athlete_state for select using (owns_profile(profile_id));

-- ── plans ───────────────────────────────────────────────────────────────────
drop policy if exists plans_select on plans;
create policy plans_select on plans for select using (owns_profile(profile_id));
drop policy if exists plans_cud on plans;
create policy plans_cud on plans for all using (owns_profile(profile_id)) with check (owns_profile(profile_id));

-- ── plan_phases / plan_weeks / sessions (scoped via plan) ───────────────────
drop policy if exists phases_all on plan_phases;
create policy phases_all on plan_phases for all using (owns_plan(plan_id)) with check (owns_plan(plan_id));
drop policy if exists weeks_all on plan_weeks;
create policy weeks_all on plan_weeks for all using (owns_plan(plan_id)) with check (owns_plan(plan_id));
drop policy if exists sessions_all on sessions;
create policy sessions_all on sessions for all using (owns_plan(plan_id)) with check (owns_plan(plan_id));

-- ── session_blocks (scoped via its session's plan) ──────────────────────────
drop policy if exists session_blocks_all on session_blocks;
create policy session_blocks_all on session_blocks for all using (
  exists (select 1 from sessions s where s.id = session_id and owns_plan(s.plan_id))
) with check (
  exists (select 1 from sessions s where s.id = session_id and owns_plan(s.plan_id))
);

-- ── session_logs (user logs their own sessions) ─────────────────────────────
drop policy if exists session_logs_all on session_logs;
create policy session_logs_all on session_logs for all using (
  exists (select 1 from sessions s where s.id = session_id and owns_plan(s.plan_id))
) with check (
  exists (select 1 from sessions s where s.id = session_id and owns_plan(s.plan_id))
);

-- ── benchmark_results ───────────────────────────────────────────────────────
drop policy if exists benchmark_results_all on benchmark_results;
create policy benchmark_results_all on benchmark_results for all using (owns_profile(profile_id)) with check (owns_profile(profile_id));

-- ── plan_adjustments (read own; writes go through service role) ─────────────
drop policy if exists plan_adjustments_select on plan_adjustments;
create policy plan_adjustments_select on plan_adjustments for select using (owns_plan(plan_id));

-- ── read-only public reference data ─────────────────────────────────────────
drop policy if exists races_read on races;
create policy races_read on races for select using (true);
drop policy if exists workout_blocks_read on workout_blocks;
create policy workout_blocks_read on workout_blocks for select using (true);
drop policy if exists benchmark_definitions_read on benchmark_definitions;
create policy benchmark_definitions_read on benchmark_definitions for select using (true);

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0003_session_feedback.sql
-- ─────────────────────────────────────────────────────────────────────
-- Post-session training feedback (fulfillment index, IST-SOLL metrics, coach
-- text). Computed by the engine at log time and cached here so the card can be
-- re-shown without recomputation.
alter table session_logs add column if not exists feedback jsonb;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0004_persist_plan_rpc.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- persist_plan RPC (Roadmap A4 + A8, fixes K4 + M7)
-- Writes the full engine-generated plan tree (plan -> phases -> weeks ->
-- sessions -> session_blocks) in ONE transaction: no orphaned partial plans,
-- one network roundtrip instead of ~100 sequential inserts.
-- SECURITY DEFINER bypasses RLS, so ownership is enforced explicitly against
-- auth.uid(). Previous active/paused plans of the profile are abandoned in the
-- same transaction (a re-generate replaces the old race cycle).
-- ============================================================================

create or replace function persist_plan(p jsonb)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_profile uuid := (p->>'profile_id')::uuid;
  v_plan uuid;
  v_phase uuid;
  v_week uuid;
  v_session uuid;
  phase jsonb;
  wk jsonb;
  sess jsonb;
begin
  if not exists (
    select 1 from athlete_profiles ap
    where ap.id = v_profile and ap.user_id = auth.uid()
  ) then
    raise exception 'not_authorized';
  end if;

  -- A8: a fresh generation supersedes older race cycles for this profile.
  update plans set status = 'abandoned'
  where profile_id = v_profile and status in ('active', 'paused');

  insert into plans (profile_id, race_id, race_date, status, total_weeks, engine_version, stripe_payment_id)
  values (
    v_profile,
    nullif(p->>'race_id', '')::uuid,
    (p->>'race_date')::date,
    coalesce(nullif(p->>'status', ''), 'active')::plan_status_t,
    (p->>'total_weeks')::int,
    coalesce(nullif(p->>'engine_version', ''), 'v1.2'),
    nullif(p->>'stripe_payment_id', '')
  )
  returning id into v_plan;

  for phase in select * from jsonb_array_elements(p->'phases') loop
    insert into plan_phases (plan_id, phase_type, sort_order, start_week, end_week, focus_description, volume_multiplier)
    values (
      v_plan,
      (phase->>'phase_type')::phase_type_t,
      (phase->>'sort_order')::int,
      (phase->>'start_week')::int,
      (phase->>'end_week')::int,
      phase->>'focus_description',
      (phase->>'volume_multiplier')::numeric
    )
    returning id into v_phase;

    for wk in select * from jsonb_array_elements(phase->'weeks') loop
      insert into plan_weeks (phase_id, plan_id, week_number, is_deload, is_benchmark_week, weekly_goal, target_sessions, status)
      values (
        v_phase,
        v_plan,
        (wk->>'week_number')::int,
        coalesce((wk->>'is_deload')::bool, false),
        coalesce((wk->>'is_benchmark_week')::bool, false),
        wk->>'weekly_goal',
        coalesce((wk->>'target_sessions')::int, 4),
        case when (wk->>'week_number')::int = 1 then 'current' else 'upcoming' end::week_status_t
      )
      returning id into v_week;

      for sess in select * from jsonb_array_elements(wk->'sessions') loop
        insert into sessions (week_id, plan_id, day_hint, session_type, title, planned_duration_min, intensity_rpe_target, sort_order)
        values (
          v_week,
          v_plan,
          (sess->>'day_hint')::int,
          (sess->>'session_type')::session_type_t,
          sess->>'title',
          (sess->>'planned_duration_min')::int,
          (sess->>'intensity_rpe_target')::int,
          coalesce((sess->>'sort_order')::int, 0)
        )
        returning id into v_session;

        insert into session_blocks (session_id, block_id, sort_order, load_adjustments)
        select
          v_session,
          (b->>'block_id')::uuid,
          coalesce((b->>'sort_order')::int, 0),
          coalesce(b->'load_adjustments', '{}'::jsonb)
        from jsonb_array_elements(coalesce(sess->'blocks', '[]'::jsonb)) b;
      end loop;
    end loop;
  end loop;

  return v_plan;
end;
$$;

revoke all on function persist_plan(jsonb) from public;
grant execute on function persist_plan(jsonb) to authenticated;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0005_athlete_state_v12.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Engine v1.2 state fields (Roadmap A6 + A7, fixes M3 + M4)
-- strength_modifier: persisted +-5%-per-step multiplier the strength
--   calibration actually applies (previously only audited, never applied).
-- pace_zones_ref / pace_ref_at: weekly snapshot of the pace zones so the
--   +-3% cap holds per WEEK (plan §5), not per individual log.
-- ============================================================================

alter table athlete_state
  add column if not exists strength_modifier numeric not null default 1.0,
  add column if not exists pace_zones_ref jsonb not null default '{}'::jsonb,
  add column if not exists pace_ref_at timestamptz;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0006_persist_plan_service_role.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- persist_plan v2 (Roadmap B3): allow the service role to call the function
-- so the nightly macro cron can REBASE — regenerate a plan from today.
-- Ownership is still enforced for authenticated users; a caller without a JWT
-- uid is the service role (anon/public have no execute grant).
-- ============================================================================

create or replace function persist_plan(p jsonb)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_profile uuid := (p->>'profile_id')::uuid;
  v_plan uuid;
  v_phase uuid;
  v_week uuid;
  v_session uuid;
  phase jsonb;
  wk jsonb;
  sess jsonb;
begin
  if auth.uid() is not null and not exists (
    select 1 from athlete_profiles ap
    where ap.id = v_profile and ap.user_id = auth.uid()
  ) then
    raise exception 'not_authorized';
  end if;

  update plans set status = 'abandoned'
  where profile_id = v_profile and status in ('active', 'paused', 'rehab');

  insert into plans (profile_id, race_id, race_date, status, total_weeks, engine_version, stripe_payment_id)
  values (
    v_profile,
    nullif(p->>'race_id', '')::uuid,
    (p->>'race_date')::date,
    coalesce(nullif(p->>'status', ''), 'active')::plan_status_t,
    (p->>'total_weeks')::int,
    coalesce(nullif(p->>'engine_version', ''), 'v1.2'),
    nullif(p->>'stripe_payment_id', '')
  )
  returning id into v_plan;

  for phase in select * from jsonb_array_elements(p->'phases') loop
    insert into plan_phases (plan_id, phase_type, sort_order, start_week, end_week, focus_description, volume_multiplier)
    values (
      v_plan,
      (phase->>'phase_type')::phase_type_t,
      (phase->>'sort_order')::int,
      (phase->>'start_week')::int,
      (phase->>'end_week')::int,
      phase->>'focus_description',
      (phase->>'volume_multiplier')::numeric
    )
    returning id into v_phase;

    for wk in select * from jsonb_array_elements(phase->'weeks') loop
      insert into plan_weeks (phase_id, plan_id, week_number, is_deload, is_benchmark_week, weekly_goal, target_sessions, status)
      values (
        v_phase,
        v_plan,
        (wk->>'week_number')::int,
        coalesce((wk->>'is_deload')::bool, false),
        coalesce((wk->>'is_benchmark_week')::bool, false),
        wk->>'weekly_goal',
        coalesce((wk->>'target_sessions')::int, 4),
        case when (wk->>'week_number')::int = 1 then 'current' else 'upcoming' end::week_status_t
      )
      returning id into v_week;

      for sess in select * from jsonb_array_elements(wk->'sessions') loop
        insert into sessions (week_id, plan_id, day_hint, session_type, title, planned_duration_min, intensity_rpe_target, sort_order)
        values (
          v_week,
          v_plan,
          (sess->>'day_hint')::int,
          (sess->>'session_type')::session_type_t,
          sess->>'title',
          (sess->>'planned_duration_min')::int,
          (sess->>'intensity_rpe_target')::int,
          coalesce((sess->>'sort_order')::int, 0)
        )
        returning id into v_session;

        insert into session_blocks (session_id, block_id, sort_order, load_adjustments)
        select
          v_session,
          (b->>'block_id')::uuid,
          coalesce((b->>'sort_order')::int, 0),
          coalesce(b->'load_adjustments', '{}'::jsonb)
        from jsonb_array_elements(coalesce(sess->'blocks', '[]'::jsonb)) b;
      end loop;
    end loop;
  end loop;

  return v_plan;
end;
$$;

revoke all on function persist_plan(jsonb) from public;
grant execute on function persist_plan(jsonb) to authenticated, service_role;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0007_engine_config_kpis.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Phase D2: engine tuning without deploys + beta KPIs (plan §5/§7)
--
-- engine_config: the calibration constants ("Startwerte aus der Literatur")
-- per engine_version. The server merges this over the compiled defaults, so
-- beta tuning is an UPDATE on this table instead of a code deploy — while the
-- engine itself stays deterministic (same config -> same behavior).
-- Writes go through the service role only; reads are public like the library.
-- ============================================================================

create table if not exists engine_config (
  engine_version text primary key,
  config jsonb not null default '{}'::jsonb,
  notes text,
  updated_at timestamptz not null default now()
);

alter table engine_config enable row level security;
drop policy if exists engine_config_read on engine_config;
create policy engine_config_read on engine_config for select using (true);

-- Seed the current version with the literature defaults (mirrors
-- DEFAULT_TUNING in src/lib/engine/constants.ts).
insert into engine_config (engine_version, config, notes) values (
  'v1.2',
  '{
    "rpe_delta_up_threshold": -2,
    "rpe_delta_down_threshold": 2,
    "pace_step_sec_km": 5,
    "pace_weekly_cap_pct": 0.03,
    "pace_ref_window_days": 7,
    "strength_step": 0.05,
    "strength_modifier_min": 0.8,
    "strength_modifier_max": 1.2,
    "acwr_soft": 1.3,
    "acwr_hard": 1.5,
    "acwr_low": 0.8,
    "acwr_soft_trim": 0.85,
    "rpe_high_14d": 8.5,
    "inactive_rebase_days": 7
  }'::jsonb,
  'Literature starting values — tune during beta with real logs (§7).'
) on conflict (engine_version) do nothing;

-- ============================================================================
-- Beta KPI view (§7): most important metric is the share of logs with REAL
-- RPE input — athletes who 1-tap everything get the macro-only experience.
-- security_invoker: normal users see only their own rows via RLS; the
-- service role (admin route) sees the global numbers.
-- ============================================================================
create or replace view beta_kpis
with (security_invoker = true) as
select
  count(*)::int as logs_total,
  count(*) filter (where not sl.completed_as_planned)::int as logs_with_real_rpe,
  round(
    100.0 * count(*) filter (where not sl.completed_as_planned) / greatest(count(*), 1),
    1
  ) as real_rpe_pct,
  count(distinct s.plan_id)::int as plans_with_logs
from session_logs sl
join sessions s on s.id = sl.session_id;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0008_strava_subscription.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Phase C2 + C4: Strava connection and subscription tier.
-- Strava tokens live on the profile (engine-adjacent, written server-side via
-- service role only — the RLS update policy already limits users to their own
-- row, and tokens are never sent to the browser).
-- ============================================================================

alter table athlete_profiles
  add column if not exists strava_athlete_id bigint,
  add column if not exists strava_access_token text,
  add column if not exists strava_refresh_token text,
  add column if not exists strava_expires_at timestamptz,
  add column if not exists stripe_customer_id text,
  add column if not exists subscription_id text,
  add column if not exists subscription_status text;

create index if not exists athlete_profiles_strava_idx
  on athlete_profiles(strava_athlete_id);

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0009_garmin.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Garmin Connect sync — runs only (user request; extends the C2 pattern).
-- Tokens are server-side only, same handling as the Strava columns.
-- ============================================================================

alter table athlete_profiles
  add column if not exists garmin_user_id text,
  add column if not exists garmin_access_token text,
  add column if not exists garmin_refresh_token text,
  add column if not exists garmin_expires_at timestamptz;

create index if not exists athlete_profiles_garmin_idx
  on athlete_profiles(garmin_user_id);

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0010_session_reset.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Undo a logged day (PP3/PP5 — a mis-tap must not silently reshape the plan)
--
-- Logging a session ("As planned" / "Harder" / "Easier") runs Layer-1
-- micro-calibration, which mutates athlete_state (tiers, pace zones, strength
-- modifier, loads). To take a single day back we need two things:
--
--   session_logs.state_before   snapshot of the engine-owned state fields as
--                               they were BEFORE this log was calibrated in.
--                               Reset restores it, then replays every later
--                               log so the chain stays deterministic.
--   plan_adjustments.session_id which log produced an audit row, so the reset
--                               can drop exactly the rows it rolls back
--                               (manual moves / macro rows keep session_id null).
-- ============================================================================

alter table session_logs
  add column if not exists state_before jsonb;

alter table plan_adjustments
  add column if not exists session_id uuid references sessions(id) on delete cascade;

create index if not exists plan_adjustments_session_idx
  on plan_adjustments(session_id);

-- Audit trigger for the manual reset itself ("Why your plan changed" — PP1).
alter type adjustment_trigger_t add value if not exists 'manual_reset';

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0011_knowledge_pipeline.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Knowledge pipeline: PDFs (studies, articles, training literature) become
-- REVIEWED, structured input for the engine — never raw context at generation
-- time (§7 + "no LLM in the plan core").
--
-- Flow:  upload -> extract (Claude reads the PDF) -> proposals -> operator
--        review -> apply into workout_blocks / engine_config.
--
-- Three proposal kinds, mapped to the two places the engine actually reads:
--   block      -> workout_blocks   (library the fill layer picks from)
--   tuning     -> engine_config    (calibration constants, merged over defaults)
--   principle  -> nothing automatic. Research note for the operator; a
--                 third-party programme may never become a block (§7:
--                 principles are not protectable, concrete plans are).
--
-- Operator-only data: RLS is on and NO policy exists, so anon/authenticated
-- see nothing at all. Every access goes through the service role behind the
-- CRON_SECRET-guarded /api/admin routes.
-- ============================================================================

do $$ begin
  create type knowledge_license_t as enum ('own', 'licensed', 'research_only');
exception when duplicate_object then null; end $$;

do $$ begin
  create type knowledge_doc_status_t as enum ('uploaded', 'extracted', 'failed');
exception when duplicate_object then null; end $$;

do $$ begin
  create type proposal_kind_t as enum ('block', 'tuning', 'principle');
exception when duplicate_object then null; end $$;

do $$ begin
  create type proposal_status_t as enum ('pending', 'approved', 'applied', 'rejected', 'failed');
exception when duplicate_object then null; end $$;

-- ── knowledge_documents ─────────────────────────────────────────────────────
create table if not exists knowledge_documents (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  filename text not null,
  -- Path inside the private `knowledge` storage bucket.
  storage_path text not null,
  -- Dedupe: the same PDF uploaded twice is rejected, not re-extracted.
  sha256 text not null unique,
  bytes int not null default 0,
  -- 'research_only' documents can never produce block proposals (§7).
  license knowledge_license_t not null default 'research_only',
  status knowledge_doc_status_t not null default 'uploaded',
  summary text,
  error text,
  notes text,
  uploaded_at timestamptz not null default now(),
  extracted_at timestamptz
);

-- ── knowledge_proposals ─────────────────────────────────────────────────────
create table if not exists knowledge_proposals (
  id uuid primary key default gen_random_uuid(),
  document_id uuid not null references knowledge_documents(id) on delete cascade,
  kind proposal_kind_t not null,
  status proposal_status_t not null default 'pending',
  -- One-line what-it-is, shown in the review list.
  summary text not null,
  -- Why the document supports it, in the extractor's words.
  rationale text,
  -- Verbatim evidence + where it sits in the PDF, so review is one lookup.
  quote text,
  page int,
  confidence numeric,
  -- The typed change itself (block row / tuning key+value / principle topic).
  payload jsonb not null default '{}'::jsonb,
  -- Audit of the apply step.
  applied_at timestamptz,
  applied_ref jsonb,      -- { table, id } / { engine_version, key }
  applied_before jsonb,   -- previous value, so a tuning change is revertible
  reviewer_note text,
  created_at timestamptz not null default now()
);
create index if not exists knowledge_proposals_doc_idx on knowledge_proposals(document_id);
create index if not exists knowledge_proposals_status_idx on knowledge_proposals(status);

-- Operator-only: RLS on, no policies → service role is the sole reader/writer.
alter table knowledge_documents enable row level security;
alter table knowledge_proposals enable row level security;

-- ── Private storage bucket for the source PDFs ──────────────────────────────
-- Guarded so the file also runs on a database without the storage schema.
do $$ begin
  if to_regclass('storage.buckets') is not null then
    insert into storage.buckets (id, name, public)
    values ('knowledge', 'knowledge', false)
    on conflict (id) do nothing;
  end if;
end $$;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0012_season_periodisation.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Season layer: the annual periodisation above the 4-20 week plan.
--
--   seasons 1:n season_races   (the calendar the athlete gives us)
--   seasons 1:n season_blocks  (the macro/mesocycles the engine derives)
--
-- The blocks are computed by src/lib/engine/season.ts — deterministic, so a
-- season is always reproducible from (start_date, races, weaknesses). They are
-- stored anyway: the plan page, the coach text and later the weekly generator
-- all need to know which block a given week belongs to without recomputing.
-- ============================================================================

do $$ begin
  create type race_priority_t as enum ('A', 'B', 'C');
exception when duplicate_object then null; end $$;

do $$ begin
  create type season_block_kind_t as enum (
    'post_race_recovery', 'base', 'build', 'race_specific', 'bridge', 'taper', 'open_base'
  );
exception when duplicate_object then null; end $$;

-- The athlete's own list of weaknesses ("Sled Push", "Laktattoleranz") — the
-- season planner routes each one to the block that is the right place for it.
alter table athlete_profiles
  add column if not exists weaknesses text[] not null default '{}';

create table if not exists seasons (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  start_date date not null,
  end_date date not null,
  total_weeks int not null,
  horizon_weeks int not null default 52,
  engine_version text not null default 'v1.2',
  -- Coach-facing notes about the decisions the planner had to make (PP1).
  notes jsonb not null default '[]'::jsonb,
  generated_at timestamptz not null default now()
);
create index if not exists seasons_profile_idx on seasons(profile_id);

create table if not exists season_races (
  id uuid primary key default gen_random_uuid(),
  season_id uuid not null references seasons(id) on delete cascade,
  sort_order int not null default 0,
  race_date date not null,
  race_type text not null,
  priority race_priority_t not null default 'A',
  -- Season-global week the race falls in, and whether it anchors a macrocycle
  -- (an A race gets a real taper; a B/C race is a hard training day).
  week_number int not null,
  is_anchor boolean not null default false,
  race_id uuid references races(id) on delete set null,
  plan_id uuid references plans(id) on delete set null
);
create index if not exists season_races_season_idx on season_races(season_id);

create table if not exists season_blocks (
  id uuid primary key default gen_random_uuid(),
  season_id uuid not null references seasons(id) on delete cascade,
  -- Macrocycle = one race cycle (or the open tail); blocks are its mesocycles.
  macrocycle_sort int not null default 0,
  macrocycle_label text not null default '',
  target_race_index int,
  sort_order int not null default 0,
  kind season_block_kind_t not null,
  start_week int not null,
  end_week int not null,
  weeks int not null,
  start_date date not null,
  end_date date not null,
  volume_multiplier numeric not null default 1.0,
  focus text not null default '',
  key_sessions text[] not null default '{}',
  weakness_targets text[] not null default '{}',
  deload_weeks int[] not null default '{}'
);
create index if not exists season_blocks_season_idx on season_blocks(season_id);

-- ── RLS: a season belongs to its athlete, like plans ────────────────────────
alter table seasons enable row level security;
alter table season_races enable row level security;
alter table season_blocks enable row level security;

drop policy if exists seasons_all on seasons;
create policy seasons_all on seasons for all
  using (owns_profile(profile_id)) with check (owns_profile(profile_id));

drop policy if exists season_races_all on season_races;
create policy season_races_all on season_races for all using (
  exists (select 1 from seasons s where s.id = season_id and owns_profile(s.profile_id))
) with check (
  exists (select 1 from seasons s where s.id = season_id and owns_profile(s.profile_id))
);

drop policy if exists season_blocks_all on season_blocks;
create policy season_blocks_all on season_blocks for all using (
  exists (select 1 from seasons s where s.id = season_id and owns_profile(s.profile_id))
) with check (
  exists (select 1 from seasons s where s.id = season_id and owns_profile(s.profile_id))
);

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0013_knowledge_text_sources.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Knowledge sources that are not PDFs.
--
-- Two ways to hand the app information that has ALREADY been read and analysed
-- somewhere else (another AI, a coach's notes, a summary):
--
--   'note'      free text. The extractor structures it into proposals, exactly
--               as it does for a PDF — only the input differs.
--   'proposals' finished proposals in the app's own JSON contract. Nothing is
--               generated: the payload is validated and filed for review, so
--               no model runs and no tokens are spent.
--
-- Both land in the same review queue as a PDF, and the same apply path writes
-- them into workout_blocks / engine_config. Review stays the single gate.
-- ============================================================================

do $$ begin
  create type knowledge_source_t as enum ('pdf', 'note', 'proposals');
exception when duplicate_object then null; end $$;

alter table knowledge_documents
  add column if not exists source_type knowledge_source_t not null default 'pdf',
  -- The pasted text / raw JSON, kept so a reviewer can read the source that
  -- produced a proposal without leaving the app.
  add column if not exists body text;

-- Only a PDF has a file behind it.
alter table knowledge_documents alter column storage_path drop not null;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0014_double_days.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Double days (AM / PM).
--
-- A training day could only ever hold one session: the generator emits exactly
-- `training_days_per_week` sessions and gives each its own day, and nothing in
-- the schema said what "second session of the day" would even mean.
--
--   sessions.day_slot                which half of the day a session sits in
--   athlete_profiles.doubles_per_week how many days may carry a second session
--
-- The unique index is the invariant: one AM and one PM per day, never more.
-- persist_plan is replaced so the generated day_slot survives persistence
-- (older plans default to 'am', which is exactly what they were).
-- ============================================================================

do $$ begin
  create type day_slot_t as enum ('am', 'pm');
exception when duplicate_object then null; end $$;

alter table sessions
  add column if not exists day_slot day_slot_t not null default 'am';

-- 0..3 second sessions per week. Volume lives here, not in a 7th training day.
alter table athlete_profiles
  add column if not exists doubles_per_week int not null default 0
    check (doubles_per_week between 0 and 3);

-- Existing data first: the move API could already put two sessions on one day
-- (nothing enforced otherwise). Give the second one the PM slot, ordered by the
-- plan's own sequence, so the unique index below can be created on live data.
-- Guarded so this file stays re-runnable: once the uniqueness rule exists, the
-- data is already in shape. Re-running it afterwards would rank by sort_order,
-- which a later move (0022) deliberately does NOT swap — it could hand the AM
-- session the PM slot and collide with the PM one that is already there.
do $$
begin
  if not exists (select 1 from pg_class where relname = 'sessions_week_day_slot_uidx')
     and not exists (select 1 from pg_constraint where conname = 'sessions_week_day_slot_uniq')
  then
    update sessions s
    set day_slot = 'pm'
    from (
      select id, row_number() over (partition by week_id, day_hint order by sort_order, id) as rn
      from sessions
    ) ranked
    where ranked.id = s.id and ranked.rn = 2;
  end if;
end $$;

create unique index if not exists sessions_week_day_slot_uidx
  on sessions(week_id, day_hint, day_slot);

create or replace function persist_plan(p jsonb)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_profile uuid := (p->>'profile_id')::uuid;
  v_plan uuid;
  v_phase uuid;
  v_week uuid;
  v_session uuid;
  phase jsonb;
  wk jsonb;
  sess jsonb;
begin
  if auth.uid() is not null and not exists (
    select 1 from athlete_profiles ap
    where ap.id = v_profile and ap.user_id = auth.uid()
  ) then
    raise exception 'not_authorized';
  end if;

  update plans set status = 'abandoned'
  where profile_id = v_profile and status in ('active', 'paused', 'rehab');

  insert into plans (profile_id, race_id, race_date, status, total_weeks, engine_version, stripe_payment_id)
  values (
    v_profile,
    nullif(p->>'race_id', '')::uuid,
    (p->>'race_date')::date,
    coalesce(nullif(p->>'status', ''), 'active')::plan_status_t,
    (p->>'total_weeks')::int,
    coalesce(nullif(p->>'engine_version', ''), 'v1.2'),
    nullif(p->>'stripe_payment_id', '')
  )
  returning id into v_plan;

  for phase in select * from jsonb_array_elements(p->'phases') loop
    insert into plan_phases (plan_id, phase_type, sort_order, start_week, end_week, focus_description, volume_multiplier)
    values (
      v_plan,
      (phase->>'phase_type')::phase_type_t,
      (phase->>'sort_order')::int,
      (phase->>'start_week')::int,
      (phase->>'end_week')::int,
      phase->>'focus_description',
      (phase->>'volume_multiplier')::numeric
    )
    returning id into v_phase;

    for wk in select * from jsonb_array_elements(phase->'weeks') loop
      insert into plan_weeks (phase_id, plan_id, week_number, is_deload, is_benchmark_week, weekly_goal, target_sessions, status)
      values (
        v_phase,
        v_plan,
        (wk->>'week_number')::int,
        coalesce((wk->>'is_deload')::bool, false),
        coalesce((wk->>'is_benchmark_week')::bool, false),
        wk->>'weekly_goal',
        coalesce((wk->>'target_sessions')::int, 4),
        case when (wk->>'week_number')::int = 1 then 'current' else 'upcoming' end::week_status_t
      )
      returning id into v_week;

      for sess in select * from jsonb_array_elements(wk->'sessions') loop
        insert into sessions (week_id, plan_id, day_hint, day_slot, session_type, title, planned_duration_min, intensity_rpe_target, sort_order)
        values (
          v_week,
          v_plan,
          (sess->>'day_hint')::int,
          coalesce(nullif(sess->>'day_slot', ''), 'am')::day_slot_t,
          (sess->>'session_type')::session_type_t,
          sess->>'title',
          (sess->>'planned_duration_min')::int,
          (sess->>'intensity_rpe_target')::int,
          coalesce((sess->>'sort_order')::int, 0)
        )
        returning id into v_session;

        insert into session_blocks (session_id, block_id, sort_order, load_adjustments)
        select
          v_session,
          (b->>'block_id')::uuid,
          coalesce((b->>'sort_order')::int, 0),
          coalesce(b->'load_adjustments', '{}'::jsonb)
        from jsonb_array_elements(coalesce(sess->'blocks', '[]'::jsonb)) b;
      end loop;
    end loop;
  end loop;

  return v_plan;
end;
$$;

revoke all on function persist_plan(jsonb) from public;
grant execute on function persist_plan(jsonb) to authenticated, service_role;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0015_strength_templates.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Personal strength programming.
--
-- The workout_blocks library is shared IP with per-division loads. An athlete's
-- own strength day is the opposite: their exercises, their kilos, their rep
-- ranges. It gets its own tables, owned by the athlete.
--
--   strength_templates   "Tag A: Oberkörper" — one training day
--   strength_exercises   the rows of that day, in order
--   strength_set_logs    what actually happened, set by set
--
-- Progression suggests, it never overwrites: a computed next load lands in
-- suggested_load_kg and only moves into load_kg when the athlete accepts it.
-- ============================================================================

create table if not exists strength_templates (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  name text not null,
  -- Rotation order when several days exist (A, B, C …).
  sort_order int not null default 0,
  notes text,
  created_at timestamptz not null default now()
);
create index if not exists strength_templates_profile_idx on strength_templates(profile_id);

create table if not exists strength_exercises (
  id uuid primary key default gen_random_uuid(),
  template_id uuid not null references strength_templates(id) on delete cascade,
  position int not null default 0,
  name text not null,
  sets int not null default 3 check (sets between 1 and 12),
  -- Rep range: "6 - 8" -> 6/8. Equal values for a fixed rep count.
  rep_min int check (rep_min > 0),
  rep_max int check (rep_max > 0),
  -- null = bodyweight (the Dips row of a typical sheet).
  load_kg numeric check (load_kg >= 0),
  -- Exercises sharing a group are done back to back (superset).
  superset_group text,
  notes text,
  -- An open progression suggestion, waiting for the athlete's decision.
  suggested_load_kg numeric check (suggested_load_kg >= 0),
  suggested_reason text,
  suggested_at timestamptz
);
create index if not exists strength_exercises_template_idx on strength_exercises(template_id);

create table if not exists strength_set_logs (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references sessions(id) on delete cascade,
  -- Kept even when the template row is edited or deleted later: the log is
  -- the record of what happened, not a pointer into a moving target.
  exercise_id uuid references strength_exercises(id) on delete set null,
  exercise_name text not null,
  set_number int not null check (set_number between 1 and 12),
  reps int check (reps >= 0),
  load_kg numeric check (load_kg >= 0),
  logged_at timestamptz not null default now()
);
create unique index if not exists strength_set_logs_uidx
  on strength_set_logs(session_id, exercise_name, set_number);
create index if not exists strength_set_logs_exercise_idx on strength_set_logs(exercise_id);

-- ── RLS: everything belongs to one athlete ─────────────────────────────────
alter table strength_templates enable row level security;
alter table strength_exercises enable row level security;
alter table strength_set_logs enable row level security;

drop policy if exists strength_templates_all on strength_templates;
create policy strength_templates_all on strength_templates for all
  using (owns_profile(profile_id)) with check (owns_profile(profile_id));

drop policy if exists strength_exercises_all on strength_exercises;
create policy strength_exercises_all on strength_exercises for all using (
  exists (select 1 from strength_templates t where t.id = template_id and owns_profile(t.profile_id))
) with check (
  exists (select 1 from strength_templates t where t.id = template_id and owns_profile(t.profile_id))
);

drop policy if exists strength_set_logs_all on strength_set_logs;
create policy strength_set_logs_all on strength_set_logs for all using (
  exists (select 1 from sessions s where s.id = session_id and owns_plan(s.plan_id))
) with check (
  exists (select 1 from sessions s where s.id = session_id and owns_plan(s.plan_id))
);

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0016_long_run.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- The long run.
--
-- Running is 50-60% of a Hyrox and the Zone-2 long run is the session that
-- carries it — 60-90 minutes at conversational pace, for mitochondrial density
-- and tendon economy. The plan had no session type for it: "run_easy" covered
-- recovery running and nothing covered the long one.
--
-- Note for an EXISTING database: this adds the enum value. A fresh install
-- gets it from 0001 (the create-type there lists it), which is what keeps
-- setup.sql runnable as a single transaction — a new enum value may not be
-- USED in the transaction that adds it. Nothing here uses it: the library
-- block below is tagged, not typed (see src/lib/engine/fill.ts).
-- ============================================================================

alter type session_type_t add value if not exists 'long_run';

-- The long-run block. It stays a `run_easy` block by type and is picked for a
-- long run by its "long" tag, so this file never has to reference the new enum
-- value it just created.
insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags)
values (
  'run_long_z2',
  'main',
  'run',
  '[{"exercise":"Continuous Zone-2 run — conversational the whole way, 60-90 s/km slower than 5k pace","rest_sec":0}]'::jsonb,
  'gym',
  1,
  '{run_easy}',
  '{aerobic,running,long}'
)
on conflict (slug) do nothing;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0017_running_volume.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Running volume the athlete sets, instead of one the engine assumes.
--
--   weekly_km_peak   the highest weekly running volume of the cycle. Every
--                    other week is derived from it by the phase curve, so one
--                    number describes the whole build (a cycle average would
--                    hide exactly the week that decides whether it is doable).
--   runs_per_week    how many of the week's sessions are runs.
--
-- Both nullable: unset means the engine keeps deriving volume from the session
-- prescriptions in src/lib/engine/running.ts, which is what every existing
-- plan does today.
-- ============================================================================

alter table athlete_profiles
  add column if not exists weekly_km_peak numeric
    check (weekly_km_peak is null or weekly_km_peak between 15 and 150),
  add column if not exists runs_per_week int
    check (runs_per_week is null or runs_per_week between 2 and 6);

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0018_run_variants.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Variants of the four core run sessions.
--
-- One shape per core session made a twelve-week plan repeat itself. These are
-- the alternatives the engine rotates through (src/lib/engine/runVariants.ts
-- decides which one a given week gets, and why).
--
-- Long-run variants are typed `run_easy` and carry the `long` tag: the same
-- convention migration 0016 established, so this file never has to reference
-- the `long_run` enum value and setup.sql stays runnable in one transaction.
-- ============================================================================

insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values

-- ── 1. Zone 2 long run ──────────────────────────────────────────────────────
('lr_flat_steady', 'main', 'run',
 '[{"exercise":"Continuous Zone-2 run on flat terrain — conversational, heart rate strictly in Z2","rest_sec":0}]'::jsonb,
 'gym', 1, '{run_easy}', '{aerobic,running,long,flat}'),
('lr_rolling_hills', 'main', 'run',
 '[{"exercise":"Rolling-hills run: drop the pace (or walk) on every climb to hold Zone 2","rest_sec":0},{"exercise":"Let the descents stay relaxed — no braking, no surging"}]'::jsonb,
 'gym', 2, '{run_easy}', '{aerobic,running,long,hills}'),
('lr_progression', 'main', 'run',
 '[{"exercise":"Strict Zone 2 for the first two thirds","rest_sec":0},{"exercise":"Final third: lift progressively to the top of Zone 3 (sub-threshold)","rest_sec":0}]'::jsonb,
 'gym', 3, '{run_easy}', '{aerobic,running,long,progression}'),

-- ── 2. Easy / recovery run ──────────────────────────────────────────────────
('er_shakeout_strides', 'main', 'run',
 '[{"exercise":"Very easy jog, Zone 1 to low Zone 2","rest_sec":0},{"exercise":"Strides, relaxed and fast — not a sprint","distance_m":80,"sets":5,"rest_sec":60}]'::jsonb,
 'gym', 1, '{run_easy}', '{recovery,running,strides}'),
('er_soft_surface', 'main', 'run',
 '[{"exercise":"Recovery run on grass or forest floor at RPE 1-3 — soft surface, short stride, no watch-watching","rest_sec":0}]'::jsonb,
 'gym', 1, '{run_easy}', '{recovery,running,soft_surface}'),
('er_cross_combo', 'main', 'run',
 '[{"exercise":"Easy running, Zone 1","rest_sec":0},{"exercise":"SkiErg, RowErg or bike in Zone 1 — same aerobic time, half the impact","rest_sec":0}]'::jsonb,
 'gym', 1, '{run_easy}', '{recovery,running,cross_training,erg}'),

-- ── 3. Threshold & VO₂max intervals ─────────────────────────────────────────
('iv_vo2_1k', 'main', 'run',
 '[{"exercise":"1000 m at 3k-5k race pace","distance_m":1000,"sets":6,"rest_sec":135}]'::jsonb,
 'gym', 2, '{run_intervals}', '{vo2,running,intervals}'),
('iv_cruise_2k', 'main', 'run',
 '[{"exercise":"2000 m at 10k / half-marathon pace","distance_m":2000,"sets":4,"rest_sec":75}]'::jsonb,
 'gym', 2, '{run_intervals}', '{threshold,running,intervals}'),
('iv_pyramid', 'main', 'run',
 '[{"exercise":"400 m at 3k pace","distance_m":400,"rest_sec":75},{"exercise":"800 m at 5k pace","distance_m":800,"rest_sec":150},{"exercise":"1200 m at 5k-10k pace","distance_m":1200,"rest_sec":225},{"exercise":"1600 m at 10k pace","distance_m":1600,"rest_sec":300},{"exercise":"1200 m at 5k-10k pace","distance_m":1200,"rest_sec":225},{"exercise":"800 m at 5k pace","distance_m":800,"rest_sec":150},{"exercise":"400 m at 3k pace","distance_m":400,"rest_sec":75}]'::jsonb,
 'gym', 3, '{run_intervals}', '{vo2,threshold,running,intervals,pyramid}'),
('iv_30_30', 'main', 'run',
 '[{"exercise":"10-minute block: 30 s hard (Zone 5) / 30 s jog (Zone 1-2)","sets":3,"rest_sec":180}]'::jsonb,
 'gym', 2, '{run_intervals}', '{vo2,anaerobic,running,intervals,short_reps}'),

-- ── 4. Compromised running / bricks ─────────────────────────────────────────
('cr_sled_brick', 'main', 'sled_push',
 '[{"exercise":"Heavy sled push","distance_m":50,"load_by_division":{"open":"152 kg total","pro":"202 kg total"},"sets":5,"rest_sec":0},{"exercise":"800 m run at Hyrox target pace, straight off the sled","distance_m":800,"sets":5,"rest_sec":180}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,hyrox,sled,legs}'),
('cr_lactate_flush', 'main', 'row',
 '[{"exercise":"1000 m RowErg or SkiErg at hard race pace","distance_m":1000,"sets":4,"rest_sec":0},{"exercise":"1000 m run at controlled threshold pace (Zone 4)","distance_m":1000,"sets":4,"rest_sec":180}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,hyrox,erg,upper_body}'),
('cr_heavy_legs', 'main', 'sandbag_lunges',
 '[{"exercise":"Walking lunges","distance_m":100,"load_by_division":{"open":"10 kg sandbag","pro":"20 kg sandbag"},"sets":3,"rest_sec":0},{"exercise":"1200 m run — first 400 m buffered, last 800 m at race pace","distance_m":1200,"sets":3,"rest_sec":240}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,hyrox,lunges,legs}'),
('cr_micro_sim', 'main', 'general',
 '[{"exercise":"Round 1: Sled pull, then 1000 m at goal race pace","distance_m":1000,"rest_sec":120},{"exercise":"Round 2: Burpee broad jumps, then 1000 m at goal race pace","distance_m":1000,"rest_sec":120},{"exercise":"Round 3: Farmers carry, then 1000 m at goal race pace","distance_m":1000,"rest_sec":120},{"exercise":"Round 4: Wall balls, then 1000 m at goal race pace","distance_m":1000,"rest_sec":0}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,hyrox,simulation,pacing}')

on conflict (slug) do nothing;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0019_station_variants.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Variants of the Hyrox station session, phase by phase.
--
-- Base builds absolute force and capacity, the build block chases strength
-- endurance and lactate tolerance, the specificity block rehearses race pace
-- and transitions, and the taper primes without emptying anything.
-- src/lib/engine/stationVariants.ts decides which one a week gets.
--
-- Loads are written against the competition weights the library already uses
-- (sled push 125/175 kg, sled pull 78/128 kg, farmers 2×24/2×32 kg,
-- sandbag 20/30 kg, wall balls 6/9 kg — open/pro).
-- ============================================================================

insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values

-- ── 1. Base: overload, maximal strength, base capacity ──────────────────────
('sv_overload_sled_grip', 'main', 'sled_push',
 '[{"exercise":"Sled push at 125% of race weight","distance_m":25,"load_by_division":{"open":"155 kg total","pro":"220 kg total"},"sets":5,"rest_sec":0},{"exercise":"Heavy farmers carry (+20% of race weight), straight off the sled","distance_m":100,"load_by_division":{"open":"2x28 kg","pro":"2x38 kg"},"sets":5,"rest_sec":150}]'::jsonb,
 'gym', 3, '{station_work,strength}', '{sled,grip,overload,base}'),
('sv_aerobic_erg_capacity', 'main', 'ski_erg',
 '[{"exercise":"SkiErg at Z2 / low Z3 (about 2:05-2:10 per 500 m)","sets":5,"rest_sec":0},{"exercise":"RowErg at the same effort, straight over — no pause between the ergs","sets":5,"rest_sec":0}]'::jsonb,
 'gym', 1, '{station_work}', '{ski,row,erg,aerobic,base}'),
('sv_wallball_lunge_volume', 'main', 'wall_balls',
 '[{"exercise":"Wall balls, unbroken","reps":25,"load_by_division":{"open":"6-7 kg / 3.0 m target","pro":"9-10 kg / 3.0 m target"},"sets":5,"rest_sec":0},{"exercise":"Walking lunges, kettlebells in the front rack","reps":20,"load_by_division":{"open":"2x16 kg","pro":"2x24 kg"},"sets":5,"rest_sec":90}]'::jsonb,
 'gym', 2, '{station_work,strength}', '{wallball,lunges,volume,base}'),

-- ── 2. Build: strength endurance, cadence, lactate tolerance ────────────────
('sv_erg_threshold', 'main', 'row',
 '[{"exercise":"1000 m SkiErg or RowErg at race pace minus 3-5 s per 500 m (about 1:48-1:52), stroke rate 26-30","distance_m":1000,"sets":5,"rest_sec":90}]'::jsonb,
 'gym', 3, '{station_work}', '{erg,threshold,build}'),
('sv_density_emom', 'main', 'general',
 '[{"exercise":"Minute 1: wall balls, unbroken","reps":15,"load_by_division":{"open":"6 kg / 3.0 m","pro":"9 kg / 3.0 m"},"sets":6},{"exercise":"Minute 2: burpee broad jumps, smooth rhythm","reps":12,"sets":6},{"exercise":"Minute 3: farmers carry at race weight","distance_m":50,"load_by_division":{"open":"2x24 kg","pro":"2x32 kg"},"sets":6},{"exercise":"Minute 4: SkiErg at sub-max pace","distance_m":250,"sets":6},{"exercise":"Minute 5: rest","sets":6}]'::jsonb,
 'gym', 2, '{station_work}', '{emom,density,build}'),
('sv_push_pull_circuit', 'main', 'sled_pull',
 '[{"exercise":"Sled push at race weight","distance_m":50,"load_by_division":{"open":"152 kg total","pro":"202 kg total"},"sets":4,"rest_sec":0},{"exercise":"Sled pull at race weight, straight over","distance_m":50,"load_by_division":{"open":"103 kg total","pro":"153 kg total"},"sets":4,"rest_sec":0},{"exercise":"Dumbbell thrusters","reps":20,"load_by_division":{"open":"2x15 kg","pro":"2x22.5 kg"},"sets":4,"rest_sec":180}]'::jsonb,
 'gym', 3, '{station_work,strength}', '{sled,legs,lactate,build}'),

-- ── 3. Specificity: race pace, transitions, rhythm ──────────────────────────
('sv_engine_gauntlet', 'main', 'general',
 '[{"exercise":"SkiErg","distance_m":1000},{"exercise":"Sled push at race weight","distance_m":50,"load_by_division":{"open":"152 kg total","pro":"202 kg total"}},{"exercise":"Sled pull at race weight","distance_m":50,"load_by_division":{"open":"103 kg total","pro":"153 kg total"}},{"exercise":"Burpee broad jumps","distance_m":80},{"exercise":"RowErg","distance_m":1000},{"exercise":"Farmers carry at race weight","distance_m":200,"load_by_division":{"open":"2x24 kg","pro":"2x32 kg"}},{"exercise":"Sandbag lunges at race weight","distance_m":100,"load_by_division":{"open":"20 kg","pro":"30 kg"}},{"exercise":"Wall balls","reps":100,"load_by_division":{"open":"6 kg / 3.0 m","pro":"9 kg / 3.0 m"}}]'::jsonb,
 'gym', 3, '{station_work}', '{chipper,race_pace,specificity}'),
('sv_station_intervals_3x3', 'main', 'general',
 '[{"exercise":"RowErg at race pace","distance_m":500,"sets":3},{"exercise":"Sled push","distance_m":25,"load_by_division":{"open":"152 kg total","pro":"202 kg total"},"sets":3},{"exercise":"Burpee broad jumps","reps":30,"sets":3},{"exercise":"Sandbag lunges","distance_m":50,"load_by_division":{"open":"20 kg","pro":"30 kg"},"sets":3},{"exercise":"Wall balls","reps":30,"load_by_division":{"open":"6 kg / 3.0 m","pro":"9 kg / 3.0 m"},"sets":3,"rest_sec":180}]'::jsonb,
 'gym', 3, '{station_work}', '{simulation,transitions,specificity}'),
('sv_race_finish_finisher', 'main', 'wall_balls',
 '[{"exercise":"Sandbag walking lunges at race weight","distance_m":25,"load_by_division":{"open":"20 kg","pro":"30 kg"},"sets":4,"rest_sec":0},{"exercise":"Wall balls, unbroken","reps":25,"load_by_division":{"open":"6 kg / 3.0 m","pro":"9 kg / 3.0 m"},"sets":4,"rest_sec":60}]'::jsonb,
 'gym', 3, '{station_work}', '{wallball,lunges,finisher,specificity}'),

-- ── 4. Taper & race week: reactivity, freshness, precision ──────────────────
('sv_neural_priming', 'main', 'general',
 '[{"exercise":"SkiErg at exact race pace","distance_m":250,"sets":3},{"exercise":"Sled push at race weight — fast and explosive, not heavy","distance_m":12.5,"load_by_division":{"open":"152 kg total","pro":"202 kg total"},"sets":3},{"exercise":"Burpee broad jumps for maximum distance, soft landings","reps":5,"sets":3},{"exercise":"Wall balls at race weight","reps":10,"load_by_division":{"open":"6 kg / 3.0 m","pro":"9 kg / 3.0 m"},"sets":3,"rest_sec":120}]'::jsonb,
 'gym', 1, '{station_work}', '{priming,taper,race_week}'),
('sv_movement_primer', 'main', 'row',
 '[{"exercise":"Easy Zone-1 warm-up","rest_sec":0},{"exercise":"250 m RowErg or SkiErg with 30 s at race pace inside each","distance_m":250,"sets":4,"rest_sec":90},{"exercise":"Mobility for shoulder girdle and hip flexors","rest_sec":0}]'::jsonb,
 'gym', 1, '{station_work}', '{priming,mobility,taper,race_week}')

on conflict (slug) do nothing;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0020_plyo_and_max_strength.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Two must-dos the library could not deliver.
--
-- Plyometrics: tendon stiffness and running economy are trained by jumping in
-- a FRESH state. The library only had burpee broad jumps as a station — that is
-- the same movement under fatigue, which trains something else entirely.
--
-- Maximal strength: the strength blocks sat at 4-6 reps and above. Hyrox
-- strength is built on heavy compound lifts in the low single digits; this adds
-- the 3-rep block that was missing.
--
-- Both are finishers/mains attached to STRENGTH sessions (fill.ts), which is
-- where the athlete is rested enough for them to do their job.
-- ============================================================================

insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values

-- Plyometrics, in a rested state — before the fatiguing part of the session.
('fin_plyo_tendon', 'finisher', 'burpee_broad_jump',
 '[{"exercise":"Standing broad jumps — maximum distance, soft landing, full reset between reps","reps":3,"sets":5,"rest_sec":90},{"exercise":"Pogo jumps — stiff ankles, minimal ground contact, no deep knee bend","reps":20,"sets":3,"rest_sec":60}]'::jsonb,
 'gym', 2, '{strength}', '{plyometrics,tendon,economy,fresh}'),

-- Grip, isolated: the station that quietly ends sleds, carries and lunges.
('fin_grip_dedicated', 'finisher', 'farmers_carry',
 '[{"exercise":"Dead hang — full grip, shoulders active","reps":45,"sets":3,"rest_sec":60},{"exercise":"Farmers hold at race weight","reps":45,"load_by_division":{"open":"2x24 kg","pro":"2x32 kg"},"sets":3,"rest_sec":60},{"exercise":"Farmers walk, heavy","distance_m":40,"load_by_division":{"open":"2x28 kg","pro":"2x38 kg"},"sets":3,"rest_sec":90}]'::jsonb,
 'gym', 2, '{strength}', '{grip,carry,finisher}'),

-- Maximal strength: heavy compound lifts in the low single digits.
('str_max_strength', 'main', 'general',
 '[{"exercise":"Back squat","sets":4,"reps":3,"load_by_division":{"open":"85% 1RM","pro":"88% 1RM"},"rest_sec":210},{"exercise":"Deadlift","sets":3,"reps":3,"load_by_division":{"open":"85% 1RM","pro":"88% 1RM"},"rest_sec":210},{"exercise":"Bulgarian split squat","sets":3,"reps":6,"load_by_division":{"open":"2x20 kg","pro":"2x28 kg"},"rest_sec":120}]'::jsonb,
 'gym', 3, '{strength}', '{max_strength,compound,lower}'),
('str_power_primer', 'main', 'general',
 '[{"exercise":"Trap-bar deadlift, fast concentric","sets":4,"reps":2,"load_by_division":{"open":"70% 1RM","pro":"75% 1RM"},"rest_sec":180},{"exercise":"Box jumps, step down","reps":4,"sets":4,"rest_sec":120}]'::jsonb,
 'gym', 1, '{strength}', '{power,priming,taper}')

on conflict (slug) do nothing;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/seed/0001_benchmark_definitions.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Benchmark protocol (Implementation Plan §2 Must-Have)
-- Start / Mid / Pre-Race testing — proves progress, feeds pace zones + prognosis.
-- ============================================================================
insert into benchmark_definitions (slug, name, metric_type, protocol) values
  ('run_1k',      '1 km Time Trial',      'time_sec',   'All-out 1 km run from standstill. Fuels running pace zones.'),
  ('row_1000',    '1000 m Row',           'time_sec',   'All-out 1000 m on a Concept2 rower, damper 5–6.'),
  ('ski_1000',    '1000 m SkiErg',        'time_sec',   'All-out 1000 m on the SkiErg.'),
  ('wall_balls',  'Max Wall Balls (2 min)','reps',      'Max wall balls in 2 minutes at division weight/target height.'),
  ('burpee_bj_4', 'Burpee Broad Jumps 40 m','time_sec', 'Time for 40 m of burpee broad jumps — hinge-station proxy.'),
  ('run_5k',      '5 km Time Trial',      'time_sec',   'Baseline aerobic test captured at onboarding; refreshes at mid.')
on conflict (slug) do nothing;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/seed/0002_workout_blocks.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- workout_blocks library (Implementation Plan §3 — own IP, §7 copyright note)
-- Every block is originally authored. Loads are ALWAYS explicit per division
-- (open/pro) — the literal App-Store cancellation reason (PP2).
-- difficulty_tier 1..3 is what the engine scales via athlete_state.station_tiers.
-- ============================================================================

-- ── WARM-UPS (general) ──────────────────────────────────────────────────────
insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('wu_general_raise', 'warmup', 'general',
 '[{"exercise":"Row or bike easy","distance_m":500,"rest_sec":0},{"exercise":"Leg swings + world''s greatest stretch","reps":8,"rest_sec":0},{"exercise":"Air squats","reps":15,"rest_sec":0}]'::jsonb,
 'gym', 1, '{strength,station_work,run_intervals,compromised_run,full_sim,benchmark}', '{warmup,activation}'),
('wu_run_drills', 'warmup', 'run',
 '[{"exercise":"Easy jog","distance_m":800,"rest_sec":0},{"exercise":"A-skips / high knees","distance_m":20,"sets":3,"rest_sec":30},{"exercise":"Strides","distance_m":60,"sets":4,"rest_sec":60}]'::jsonb,
 'gym', 1, '{run_easy,run_intervals,compromised_run}', '{warmup,running}'),
('wu_home_mobility', 'warmup', 'general',
 '[{"exercise":"Jumping jacks","reps":40,"rest_sec":0},{"exercise":"Inchworm to push-up","reps":8,"rest_sec":0},{"exercise":"Reverse lunge + reach","reps":10,"rest_sec":0}]'::jsonb,
 'home', 1, '{strength,station_work}', '{warmup,home}')
on conflict (slug) do nothing;

-- ── RUN (easy / intervals) ──────────────────────────────────────────────────
insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('run_easy_z2', 'main', 'run',
 '[{"exercise":"Zone-2 continuous run at easy pace zone","distance_m":6000,"rest_sec":0}]'::jsonb,
 'gym', 1, '{run_easy}', '{aerobic,running}'),
('run_intervals_400', 'main', 'run',
 '[{"exercise":"400 m at interval pace","sets":6,"distance_m":400,"rest_sec":90}]'::jsonb,
 'gym', 1, '{run_intervals}', '{vo2,running}'),
('run_intervals_800', 'main', 'run',
 '[{"exercise":"800 m at interval pace","sets":5,"distance_m":800,"rest_sec":120}]'::jsonb,
 'gym', 2, '{run_intervals}', '{threshold,running}'),
('run_intervals_1k', 'main', 'run',
 '[{"exercise":"1000 m at tempo pace","sets":5,"distance_m":1000,"rest_sec":150}]'::jsonb,
 'gym', 3, '{run_intervals}', '{threshold,running}')
on conflict (slug) do nothing;

-- ── COMPROMISED RUNNING (run + station under fatigue) ───────────────────────
insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('cr_run_wallball', 'main', 'general',
 '[{"exercise":"1000 m run at race pace","distance_m":1000,"sets":4,"rest_sec":0},{"exercise":"Wall balls immediately after each run","reps":25,"load_by_division":{"open":"6 kg","pro":"9 kg"},"sets":4,"rest_sec":120}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,hyrox}'),
('cr_run_sled', 'main', 'general',
 '[{"exercise":"800 m run at race pace","distance_m":800,"sets":4,"rest_sec":0},{"exercise":"Sled push 15 m after each run","distance_m":15,"load_by_division":{"open":"152 kg total","pro":"202 kg total"},"sets":4,"rest_sec":150}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,hyrox,legs}'),
('cr_run_lunge', 'main', 'general',
 '[{"exercise":"1000 m run at race pace","distance_m":1000,"sets":3,"rest_sec":0},{"exercise":"Sandbag walking lunges 25 m","distance_m":25,"load_by_division":{"open":"20 kg","pro":"30 kg"},"sets":3,"rest_sec":120}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,hyrox,legs}')
on conflict (slug) do nothing;

-- ── STATION WORK (per-station, tiered) ──────────────────────────────────────
insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('st_ski_intervals', 'main', 'ski_erg',
 '[{"exercise":"SkiErg intervals","distance_m":250,"sets":6,"rest_sec":60}]'::jsonb,
 'gym', 1, '{station_work}', '{ski,upper}'),
('st_ski_race', 'main', 'ski_erg',
 '[{"exercise":"SkiErg race-pace holds","distance_m":500,"sets":4,"rest_sec":90}]'::jsonb,
 'gym', 2, '{station_work}', '{ski,upper}'),
('st_row_intervals', 'main', 'row',
 '[{"exercise":"Row intervals","distance_m":250,"sets":6,"rest_sec":60}]'::jsonb,
 'gym', 1, '{station_work}', '{row,pull}'),
('st_row_race', 'main', 'row',
 '[{"exercise":"Row race-pace holds","distance_m":500,"sets":4,"rest_sec":90}]'::jsonb,
 'gym', 2, '{station_work}', '{row,pull}'),
('st_sled_push', 'main', 'sled_push',
 '[{"exercise":"Sled push","distance_m":12.5,"load_by_division":{"open":"152 kg total","pro":"202 kg total"},"sets":6,"rest_sec":90}]'::jsonb,
 'gym', 2, '{station_work,strength}', '{sled,legs}'),
('st_sled_pull', 'main', 'sled_pull',
 '[{"exercise":"Sled pull (rope, hand-over-hand)","distance_m":12.5,"load_by_division":{"open":"103 kg total","pro":"153 kg total"},"sets":6,"rest_sec":90}]'::jsonb,
 'gym', 2, '{station_work,strength}', '{sled,pull}'),
('st_burpee_bj', 'main', 'burpee_broad_jump',
 '[{"exercise":"Burpee broad jumps","distance_m":20,"sets":4,"rest_sec":75}]'::jsonb,
 'gym', 1, '{station_work}', '{burpee,engine}'),
('st_farmers', 'main', 'farmers_carry',
 '[{"exercise":"Farmers carry","distance_m":100,"load_by_division":{"open":"2x24 kg","pro":"2x32 kg"},"sets":4,"rest_sec":90}]'::jsonb,
 'gym', 2, '{station_work,strength}', '{grip,carry}'),
('st_lunges', 'main', 'sandbag_lunges',
 '[{"exercise":"Sandbag walking lunges","distance_m":50,"load_by_division":{"open":"20 kg","pro":"30 kg"},"sets":4,"rest_sec":90}]'::jsonb,
 'gym', 2, '{station_work,strength}', '{legs,lunges}'),
('st_wallballs', 'main', 'wall_balls',
 '[{"exercise":"Wall balls (unbroken sets)","reps":25,"load_by_division":{"open":"6 kg / 3.0 m target","pro":"9 kg / 3.0 m target"},"sets":4,"rest_sec":75}]'::jsonb,
 'gym', 1, '{station_work}', '{wallball,legs}')
on conflict (slug) do nothing;

-- ── STRENGTH ────────────────────────────────────────────────────────────────
insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('str_lower_squat', 'main', 'general',
 '[{"exercise":"Back squat","sets":4,"reps":6,"load_by_division":{"open":"70% 1RM","pro":"78% 1RM"},"rest_sec":150},{"exercise":"Romanian deadlift","sets":3,"reps":8,"load_by_division":{"open":"moderate","pro":"heavy"},"rest_sec":120}]'::jsonb,
 'gym', 2, '{strength}', '{lower,strength}'),
('str_push_pull', 'main', 'general',
 '[{"exercise":"Push press","sets":4,"reps":6,"load_by_division":{"open":"moderate","pro":"heavy"},"rest_sec":120},{"exercise":"Pull-ups","sets":4,"reps":8,"rest_sec":90}]'::jsonb,
 'gym', 2, '{strength}', '{upper,strength}'),
('str_posterior', 'main', 'general',
 '[{"exercise":"Deadlift","sets":5,"reps":5,"load_by_division":{"open":"75% 1RM","pro":"82% 1RM"},"rest_sec":180},{"exercise":"Weighted step-ups","sets":3,"reps":10,"load_by_division":{"open":"2x16 kg","pro":"2x24 kg"},"rest_sec":90}]'::jsonb,
 'gym', 3, '{strength}', '{lower,strength}'),
('str_home_unilateral', 'main', 'general',
 '[{"exercise":"Bulgarian split squat","sets":4,"reps":12,"load_by_division":{"open":"2x12 kg","pro":"2x20 kg"},"rest_sec":90},{"exercise":"Backpack RDL","sets":3,"reps":12,"rest_sec":60},{"exercise":"Push-ups","sets":3,"reps":20,"rest_sec":60}]'::jsonb,
 'home', 1, '{strength}', '{home,lower}')
on conflict (slug) do nothing;

-- ── FULL SIMULATION (Peak) ──────────────────────────────────────────────────
insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('sim_half_hyrox', 'main', 'general',
 '[{"exercise":"4 rounds: 1000 m run + one station","distance_m":1000,"sets":4,"rest_sec":0,"load_by_division":{"open":"station @ open weights","pro":"station @ pro weights"}}]'::jsonb,
 'gym', 2, '{full_sim}', '{simulation,hyrox}'),
('sim_full_hyrox', 'main', 'general',
 '[{"exercise":"Full Hyrox simulation: 8x(1000 m run + station in order)","distance_m":8000,"sets":1,"rest_sec":0,"load_by_division":{"open":"all stations @ open weights","pro":"all stations @ pro weights"}}]'::jsonb,
 'gym', 3, '{full_sim,benchmark}', '{simulation,hyrox,race}')
on conflict (slug) do nothing;

-- ── FINISHERS ───────────────────────────────────────────────────────────────
insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('fin_core', 'finisher', 'general',
 '[{"exercise":"Plank","reps":45,"sets":3,"rest_sec":30},{"exercise":"Hollow hold","reps":30,"sets":3,"rest_sec":30}]'::jsonb,
 'gym', 1, '{strength,station_work}', '{core,finisher}'),
('fin_grip', 'finisher', 'farmers_carry',
 '[{"exercise":"Dead hang","reps":40,"sets":3,"rest_sec":45},{"exercise":"Farmers hold","reps":40,"load_by_division":{"open":"2x24 kg","pro":"2x32 kg"},"sets":3,"rest_sec":60}]'::jsonb,
 'gym', 1, '{strength,station_work}', '{grip,finisher}')
on conflict (slug) do nothing;

-- ── MOBILITY / RECOVERY ─────────────────────────────────────────────────────
insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('mob_lower', 'mobility', 'general',
 '[{"exercise":"Couch stretch","reps":60,"sets":2,"rest_sec":0},{"exercise":"90/90 hip switches","reps":10,"sets":2,"rest_sec":0},{"exercise":"Ankle rocks","reps":12,"sets":2,"rest_sec":0}]'::jsonb,
 'gym', 1, '{mobility,strength,station_work,compromised_run,run_intervals,full_sim}', '{mobility,recovery}'),
('mob_full', 'mobility', 'general',
 '[{"exercise":"Thoracic openers","reps":10,"sets":2,"rest_sec":0},{"exercise":"Pigeon stretch","reps":45,"sets":2,"rest_sec":0},{"exercise":"Downward dog to cobra flow","reps":8,"sets":2,"rest_sec":0}]'::jsonb,
 'gym', 1, '{mobility}', '{mobility,recovery}'),
('mob_lowimpact', 'main', 'general',
 '[{"exercise":"Easy bike or swim","planned_duration_min":30,"rest_sec":0},{"exercise":"Full-body mobility flow","reps":10,"sets":3,"rest_sec":0}]'::jsonb,
 'gym', 1, '{mobility,rest}', '{rehab,lowimpact}')
on conflict (slug) do nothing;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/seed/0003_workout_blocks_home.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- Home / minimal-equipment library (Phase C5, §2 Should-Have).
-- Originally authored alternatives per station so home_minimal athletes get
-- purpose-built blocks instead of the gym fallback. Loads assume dumbbells or
-- a loaded backpack — always explicit (PP2).
-- ============================================================================

insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('st_home_ski', 'main', 'ski_erg',
 '[{"exercise":"Band lat pull-downs (anchored high)","reps":20,"sets":5,"rest_sec":45},{"exercise":"Burpees","reps":10,"sets":5,"rest_sec":45}]'::jsonb,
 'home', 1, '{station_work}', '{home,ski,upper}'),
('st_home_row', 'main', 'row',
 '[{"exercise":"Bent-over rows","reps":15,"load_by_division":{"open":"2x12 kg","pro":"2x20 kg"},"sets":5,"rest_sec":60},{"exercise":"Jump squats","reps":12,"sets":5,"rest_sec":45}]'::jsonb,
 'home', 1, '{station_work}', '{home,row,pull}'),
('st_home_sled_push', 'main', 'sled_push',
 '[{"exercise":"Bear crawl","distance_m":15,"sets":6,"rest_sec":60},{"exercise":"Loaded step-ups (backpack)","reps":12,"load_by_division":{"open":"15 kg","pro":"25 kg"},"sets":4,"rest_sec":75}]'::jsonb,
 'home', 1, '{station_work,strength}', '{home,sled,legs}'),
('st_home_sled_pull', 'main', 'sled_pull',
 '[{"exercise":"Towel rows (partner/anchor) or heavy band pulls","reps":15,"sets":5,"rest_sec":60},{"exercise":"Reverse lunges","reps":16,"load_by_division":{"open":"2x10 kg","pro":"2x16 kg"},"sets":4,"rest_sec":60}]'::jsonb,
 'home', 1, '{station_work,strength}', '{home,sled,pull}'),
('st_home_wallballs', 'main', 'wall_balls',
 '[{"exercise":"Dumbbell thrusters","reps":20,"load_by_division":{"open":"2x7,5 kg","pro":"2x10 kg"},"sets":4,"rest_sec":75}]'::jsonb,
 'home', 1, '{station_work}', '{home,wallball,legs}'),
('st_home_farmers', 'main', 'farmers_carry',
 '[{"exercise":"Farmers carry (dumbbells or canisters)","distance_m":80,"load_by_division":{"open":"2x16 kg","pro":"2x24 kg"},"sets":4,"rest_sec":90},{"exercise":"Dead hang or towel hang","reps":40,"sets":3,"rest_sec":60}]'::jsonb,
 'home', 1, '{station_work,strength}', '{home,grip,carry}'),
('st_home_lunges', 'main', 'sandbag_lunges',
 '[{"exercise":"Walking lunges (loaded backpack)","distance_m":40,"load_by_division":{"open":"15 kg","pro":"25 kg"},"sets":4,"rest_sec":90}]'::jsonb,
 'home', 1, '{station_work,strength}', '{home,legs,lunges}'),
('cr_home_run_lunge', 'main', 'general',
 '[{"exercise":"1000 m run at race pace","distance_m":1000,"sets":3,"rest_sec":0},{"exercise":"Backpack walking lunges 25 m after each run","distance_m":25,"load_by_division":{"open":"15 kg","pro":"25 kg"},"sets":3,"rest_sec":120}]'::jsonb,
 'home', 1, '{compromised_run}', '{home,compromised}'),
('cr_home_run_thruster', 'main', 'general',
 '[{"exercise":"800 m run at race pace","distance_m":800,"sets":4,"rest_sec":0},{"exercise":"Dumbbell thrusters after each run","reps":15,"load_by_division":{"open":"2x7,5 kg","pro":"2x10 kg"},"sets":4,"rest_sec":120}]'::jsonb,
 'home', 2, '{compromised_run}', '{home,compromised}'),
('sim_home_hyrox', 'main', 'general',
 '[{"exercise":"4 rounds: 1000 m run + home station circuit (thrusters, lunges, rows, burpees)","distance_m":1000,"sets":4,"rest_sec":0,"load_by_division":{"open":"dumbbells 2x7,5 kg / backpack 15 kg","pro":"2x10 kg / 25 kg"}}]'::jsonb,
 'home', 2, '{full_sim}', '{home,simulation}')
on conflict (slug) do nothing;
-- ============================================================================
-- 0021 — race days in the training plan.
--
-- The season layer (0012) already stores the athlete's race calendar and marks
-- which races anchor a macrocycle. What was missing is the other half: the
-- weekly plan never knew about any race except the one it was generated for,
-- so a B or C race in the calendar changed exactly nothing in the training
-- days around it.
--
-- src/lib/engine/raceCalendar.ts now resolves the calendar onto the plan grid
-- and writes a real session on the race day. That needs a session type of its
-- own — a race is neither a simulation nor a benchmark.
--
-- Note for an EXISTING database: this adds the enum value. A fresh install
-- gets it from 0001 (the create-type there lists it), which is what keeps
-- setup.sql runnable as a single transaction — a new enum value may not be
-- USED in the transaction that adds it. Nothing here uses it: a race day
-- carries no workout_blocks at all (fill.ts returns no blocks for it), so no
-- library row has to reference the value this file just created.
-- ============================================================================

alter type session_type_t add value if not exists 'race_day';
-- ============================================================================
-- 0022 — moving a session, including the swap.
--
-- The move endpoint existed since the first release but had no control in the
-- UI, and two things stood in the way of giving it one:
--
--   1. One AM and one PM per day is a unique index, so in a five- or six-day
--      week almost every target is already occupied. "That slot is taken" is a
--      dead end, not an answer: what an athlete actually wants is to TRADE two
--      days. A swap needs both rows to change at once, which a non-deferrable
--      unique index forbids — so the index becomes a DEFERRABLE constraint and
--      the function defers it for the length of its own transaction.
--   2. The endpoint set status = 'moved' unconditionally, which quietly threw
--      away a 'done' or 'skipped' log. Only a still-planned session changes
--      status now.
--
-- Ownership is checked explicitly against auth.uid(), because a security
-- definer function bypasses the RLS policy that normally does it.
-- ============================================================================

-- A unique *index* cannot be deferred; a unique *constraint* can. Same columns,
-- same invariant — one AM and one PM per day, never more.
drop index if exists sessions_week_day_slot_uidx;

do $$ begin
  alter table sessions
    add constraint sessions_week_day_slot_uniq unique (week_id, day_hint, day_slot)
    deferrable initially immediate;
exception when duplicate_table or duplicate_object then null; end $$;

create or replace function move_session(p_session uuid, p_day int, p_slot day_slot_t)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v sessions%rowtype;
  v_other sessions%rowtype;
begin
  if p_day < 1 or p_day > 7 then
    raise exception 'invalid_day';
  end if;

  select * into v from sessions where id = p_session;
  if not found then
    raise exception 'not_found';
  end if;

  if not exists (
    select 1
    from plans p
    join athlete_profiles ap on ap.id = p.profile_id
    where p.id = v.plan_id and ap.user_id = auth.uid()
  ) then
    raise exception 'not_authorized';
  end if;

  if v.day_hint = p_day and v.day_slot = p_slot then
    return jsonb_build_object('moved', false, 'swapped_with', null);
  end if;

  select * into v_other
  from sessions
  where week_id = v.week_id and day_hint = p_day and day_slot = p_slot;

  -- Both rows move in the same transaction; without the deferral the first
  -- update would collide with the row the second one is about to vacate.
  set constraints sessions_week_day_slot_uniq deferred;

  if found then
    update sessions
    set day_hint = v.day_hint,
        day_slot = v.day_slot,
        status = case when status = 'planned' then 'moved' else status end
    where id = v_other.id;
  end if;

  update sessions
  set day_hint = p_day,
      day_slot = p_slot,
      status = case when status = 'planned' then 'moved' else status end
  where id = v.id;

  return jsonb_build_object(
    'moved', true,
    'from_day', v.day_hint,
    'from_slot', v.day_slot,
    'swapped_with', case when v_other.id is null then null else to_jsonb(v_other.title) end
  );
end;
$$;

revoke all on function move_session(uuid, int, day_slot_t) from public;
grant execute on function move_session(uuid, int, day_slot_t) to authenticated;
-- ============================================================================
-- 0023 — five experience levels instead of three.
--
-- The coaching reference splits athletes by target time, and the training
-- frequency table needs the top of the field: an Elite athlete (sub-70)
-- trains 6-8 sessions over 5-6 days with occasional doubles, a World-Class
-- athlete (sub-60) 7-9 sessions over 6 days with AM/PM as the norm — neither
-- fits into "advanced".
--
-- Note for an EXISTING database: this adds the enum values. A fresh install
-- gets them from 0001 (the create-type there lists them), which is what keeps
-- setup.sql runnable as a single transaction — a new enum value may not be
-- USED in the transaction that adds it. Nothing here uses them: the frequency
-- table and station tiers live in application code.
-- ============================================================================

alter type experience_level_t add value if not exists 'elite';
alter type experience_level_t add value if not exists 'world_class';
-- ============================================================================
-- 0024 — the athlete's own week shape.
--
-- Which weekday the long run sits on, which days carry strength, and which
-- days are rest are not training decisions the engine should be making alone:
-- they are gym opening hours, a free Sunday, a standing appointment. The
-- engine keeps deciding WHAT each week contains; the athlete may now decide
-- WHEN some of it happens.
--
-- Hard pin, soft warn: a pinned day is honoured even when it collides with the
-- recovery rules (no two hard endurance days back to back, no strength the day
-- after a hard day). The collision is reported, not silently resolved — see
-- assessWeekPreferences() in src/lib/engine/micro.ts.
--
-- 1 = Monday … 7 = Sunday, the same grid sessions.day_hint uses.
-- ============================================================================

alter table athlete_profiles
  add column if not exists preferred_long_run_day int
    check (preferred_long_run_day between 1 and 7),
  add column if not exists preferred_strength_days int[] not null default '{}',
  add column if not exists preferred_rest_days int[] not null default '{}';
-- ============================================================================
-- 0025 — manual moves survive a rebase.
--
-- Moving a session wrote the new day straight onto the row, and a rebase
-- regenerates every remaining week from scratch: change your running volume
-- after arranging a week by hand and the arrangement was gone. The move was
-- audited in plan_adjustments, but that row keys on the OLD plan's session id,
-- which no longer exists after the rebase — nothing could replay it.
--
-- An override is therefore stored against the CALENDAR week, not the plan:
-- plan week numbering shifts when a plan is rebuilt from today, but the Monday
-- a week starts on does not. Plan week W of a plan generated on G starts at
-- monday(G) + (W-1)*7 — that is the anchor generation already uses for the
-- race calendar (raceCalendar.ts).
--
-- Keyed by session type: "the compromised run of that week moved to Thursday".
-- A swap writes two rows, one per type, which is exactly what a swap is. A
-- week holding two sessions of the same type applies the override to the
-- first — rare, and better than guessing.
-- ============================================================================

create table if not exists session_day_overrides (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  -- Monday of the calendar week this override belongs to.
  week_start date not null,
  session_type session_type_t not null,
  day_hint int not null check (day_hint between 1 and 7),
  day_slot day_slot_t not null default 'am',
  created_at timestamptz not null default now(),
  unique (profile_id, week_start, session_type)
);
create index if not exists session_day_overrides_profile_idx
  on session_day_overrides(profile_id, week_start);

alter table session_day_overrides enable row level security;

drop policy if exists sdo_all on session_day_overrides;
create policy sdo_all on session_day_overrides for all
  using (owns_profile(profile_id))
  with check (owns_profile(profile_id));

-- ============================================================================
-- 0026 — move_session also reports WHAT it swapped with.
--
-- A swap moves two sessions, and 0025 stores manual moves keyed by session
-- type so a rebase can replay them. The function returned only the other
-- session's title, which is a display string — the second half of a swap could
-- not be recorded, so a rebase would put one side back and leave the other.
-- ============================================================================

create or replace function move_session(p_session uuid, p_day int, p_slot day_slot_t)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v sessions%rowtype;
  v_other sessions%rowtype;
begin
  if p_day < 1 or p_day > 7 then
    raise exception 'invalid_day';
  end if;

  select * into v from sessions where id = p_session;
  if not found then
    raise exception 'not_found';
  end if;

  if not exists (
    select 1
    from plans p
    join athlete_profiles ap on ap.id = p.profile_id
    where p.id = v.plan_id and ap.user_id = auth.uid()
  ) then
    raise exception 'not_authorized';
  end if;

  if v.day_hint = p_day and v.day_slot = p_slot then
    return jsonb_build_object('moved', false, 'swapped_with', null);
  end if;

  select * into v_other
  from sessions
  where week_id = v.week_id and day_hint = p_day and day_slot = p_slot;

  -- Both rows move in the same transaction; without the deferral the first
  -- update would collide with the row the second one is about to vacate.
  set constraints sessions_week_day_slot_uniq deferred;

  if found then
    update sessions
    set day_hint = v.day_hint,
        day_slot = v.day_slot,
        status = case when status = 'planned' then 'moved' else status end
    where id = v_other.id;
  end if;

  update sessions
  set day_hint = p_day,
      day_slot = p_slot,
      status = case when status = 'planned' then 'moved' else status end
  where id = v.id;

  return jsonb_build_object(
    'moved', true,
    'from_day', v.day_hint,
    'from_slot', v.day_slot,
    'swapped_with', case when v_other.id is null then null else to_jsonb(v_other.title) end,
    -- The type as well as the title: a swap is two decisions to remember, and
    -- session_day_overrides is keyed by type, not by a display string.
    'swapped_with_type', case when v_other.id is null then null else to_jsonb(v_other.session_type) end
  );
end;
$$;


-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0027_watts_metric.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- 0027 — benchmarks can be scored in watts.
--
-- The AT-PT trial (0028) scores the average power held at a fixed heart rate.
-- None of time, reps or metres says that.
--
-- Note for an EXISTING database: this only adds the enum value, on its own,
-- because a new enum value may not be USED in the transaction that adds it —
-- 0028 is the first to use it. A fresh install gets the value from 0001.
-- ============================================================================

alter type benchmark_metric_t add value if not exists 'watts';

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0028_erg_ladder_and_at_pt.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- 0028 — an erg ladder into a hundred wall balls, and the AT-PT trial.
--
-- Erg ladder: the build block had erg threshold intervals and wall balls under
-- fatigue, but never the two together — a long erg piece, paced faster every
-- kilometre, straight into the race's full hundred wall balls. Selection lives
-- in src/lib/engine/stationVariants.ts.
--
-- AT-PT: five minutes on the erg held inside a heart-rate band near threshold.
-- Two numbers come out of it — the average watts, and how long the heart takes
-- to fall back afterwards. The band is worked out from the athlete's own max
-- heart rate, which therefore gets a column (src/lib/atpt.ts has the maths).
-- ============================================================================

alter table athlete_profiles
  add column if not exists hr_max int check (hr_max between 120 and 230);

insert into benchmark_definitions (slug, name, metric_type, protocol) values
  ('atpt_watts',    'AT-PT · watts at threshold HR', 'watts',
   'Average watts over 5 min on the erg, held inside the heart-rate band from your max HR (about 87 %). Same machine every time.'),
  ('atpt_recovery', 'AT-PT · recovery time',          'time_sec',
   'Time from the end of the 5-min hold until your heart rate is down to two thirds of your max.')
on conflict (slug) do nothing;

insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('sv_erg_ladder_wallballs', 'main', 'wall_balls',
 '[{"exercise":"SkiErg or RowErg, 5 × 1000 m straight through — first kilometre at race pace + 10 s / 500 m, then 3-5 s / 500 m faster every kilometre; the last one at or under race pace","distance_m":1000,"sets":5,"rest_sec":0},{"exercise":"Wall balls straight off the erg — planned sets (e.g. 25-25-20-15-15), never more than 10 s between them","reps":100,"load_by_division":{"open":"6 kg / 3.0 m","pro":"9 kg / 3.0 m"},"rest_sec":0}]'::jsonb,
 'gym', 3, '{station_work}', '{erg,pacing,wallball,build}')
on conflict (slug) do nothing;

-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- 0029 — race results with splits, a target time, and AI coach suggestions.
--
-- The table is called athlete_race_results, not race_results: a Supabase
-- project shared with another app may already have a race_results of its
-- own, and that one must be left alone.
--
-- Race results: a real race or a full simulation, stored with its sixteen
-- segments (8 runs, 8 stations) plus the roxzone. One of them can be the
-- athlete's baseline — the race the target is measured from. Every race
-- analysis (gap per station, pace loss after the burpee broad jumps, readiness)
-- is computed from these rows by src/lib/engine/raceAnalysis.ts; nothing
-- derived is stored.
--
-- Target time: the finish time the athlete is training for. It lives on the
-- profile, not on a season race, so it works without a season calendar.
--
-- AI suggestions: a language model reviews the last weeks and proposes a few
-- changes to upcoming sessions. It proposes only — every item is validated by
-- the engine (src/lib/engine/suggestions.ts) and changes the plan only when
-- the athlete taps "Apply". Rows are written by the server (service role);
-- the athlete can read their own.
--
-- Note for an EXISTING database: this adds the enum value 'ai_suggestion'. A
-- fresh install gets it from 0001, which keeps setup.sql runnable in one
-- transaction — a new enum value may not be used in the transaction that adds
-- it, and nothing here uses it.
-- ============================================================================

-- Guard: a table of the same name from another app must not be altered.
-- If one exists without this migration's columns, stop before changing anything.
do $$
begin
  if to_regclass('public.athlete_race_results') is not null and not exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'athlete_race_results' and column_name = 'held_on'
  ) then
    raise exception 'Table public.athlete_race_results already exists with a different structure (no column held_on). It is not HyroxApp''s — rename or remove it, or run HyroxApp in its own Supabase project.';
  end if;
  if to_regclass('public.ai_suggestions') is not null and not exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'ai_suggestions' and column_name = 'review'
  ) then
    raise exception 'Table public.ai_suggestions already exists with a different structure (no column review). It is not HyroxApp''s — rename or remove it, or run HyroxApp in its own Supabase project.';
  end if;
end $$;

alter type adjustment_trigger_t add value if not exists 'ai_suggestion';

alter table athlete_profiles
  add column if not exists target_time_sec int check (target_time_sec between 2400 and 14400);

create table if not exists athlete_race_results (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  kind text not null check (kind in ('race', 'simulation')),
  held_on date not null,
  label text check (char_length(label) <= 80),
  is_baseline boolean not null default false,
  total_sec int not null check (total_sec between 600 and 21600),
  -- Run 1..8 and station 1..8 in race order (SkiErg, Sled Push, Sled Pull,
  -- BBJ, Row, Farmers Carry, Sandbag Lunges, Wall Balls). Null = not timed.
  runs_sec int[] check (runs_sec is null or array_length(runs_sec, 1) = 8),
  stations_sec int[] check (stations_sec is null or array_length(stations_sec, 1) = 8),
  roxzone_sec int check (roxzone_sec is null or roxzone_sec >= 0),
  created_at timestamptz not null default now()
);
create index if not exists athlete_race_results_profile_idx on athlete_race_results(profile_id, held_on);
create unique index if not exists athlete_race_results_one_baseline_uidx
  on athlete_race_results(profile_id) where is_baseline;

alter table athlete_race_results enable row level security;

drop policy if exists rr_all on athlete_race_results;
create policy rr_all on athlete_race_results for all
  using (owns_profile(profile_id))
  with check (owns_profile(profile_id));

create table if not exists ai_suggestions (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  plan_id uuid not null references plans(id) on delete cascade,
  created_at timestamptz not null default now(),
  model text not null,
  -- The model's review of the last weeks, plain text.
  review text not null,
  -- [{ id, action, session_id, title, day_hint?, day_slot?, reason,
  --    status: open|applied|dismissed, undo? }] — only items the engine accepted.
  items jsonb not null default '[]'::jsonb,
  -- Proposals the engine refused, with the rule that refused them.
  rejected jsonb not null default '[]'::jsonb
);
create index if not exists ai_suggestions_profile_idx on ai_suggestions(profile_id, created_at desc);

alter table ai_suggestions enable row level security;

drop policy if exists ais_select on ai_suggestions;
create policy ais_select on ai_suggestions for select
  using (owns_profile(profile_id));

-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- 0030 — engine-rendered blocks persist, the Verona workout collection, and
-- the import from the single-file HyroxTraining tracker.
--
-- 1. persist_plan cast every block_id to uuid. The level-specific compromised
--    sessions (compromisedSessions.ts) are rendered by the engine and carry
--    their slug as block_id, so any plan containing one failed to save. The
--    workout collection below renders the same way. resolve_plan_block()
--    passes a library uuid through and stores an engine-rendered block as a
--    workout_blocks row keyed by its slug (tag 'inline', no session_types, so
--    the generic block picker never selects it). Readers are unchanged: the
--    content comes back through the usual session_blocks → workout_blocks join.
--
-- 2. athlete_profiles.workout_collection: 'standard' (the library) or
--    'verona' (the sessions of the Verona plan, veronaWorkouts.ts). With
--    'verona' the pickers take the collection's session for that slot and
--    phase whenever it has one, and fall back to the library otherwise.
--
-- 3. Import: imported_workouts holds finished sessions from the old tracker
--    as history. Simulations become athlete_race_results, station records become
--    benchmark_results; both get (source, source_id) so a re-import adds only
--    what is new. Eight full-distance station benchmarks join the list.
-- ============================================================================

-- Guard: a table of the same name from another app must not be altered.
-- If one exists without this migration's columns, stop before changing anything.
do $$
begin
  if to_regclass('public.imported_workouts') is not null and not exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'imported_workouts' and column_name = 'done_on'
  ) then
    raise exception 'Table public.imported_workouts already exists with a different structure (no column done_on). It is not HyroxApp''s — rename or remove it, or run HyroxApp in its own Supabase project.';
  end if;
end $$;

create or replace function resolve_plan_block(b jsonb, p_session_type text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_raw text := b->>'block_id';
  v_slug text;
  v_id uuid;
begin
  if v_raw ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    return v_raw::uuid;
  end if;
  v_slug := coalesce(nullif(b->>'slug', ''), v_raw);
  if v_slug is null then
    raise exception 'block_without_id_or_slug';
  end if;

  -- An inline row follows the engine's current content; a real library row
  -- with the same slug is never overwritten.
  insert into workout_blocks (slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags)
  values (
    v_slug,
    coalesce(nullif(b->>'block_type', ''), 'main')::block_type_t,
    nullif(b->>'station', '')::station_t,
    coalesce(b->'content', '[]'::jsonb),
    'gym',
    2,
    '{}',
    array['inline', coalesce(p_session_type, '')]
  )
  on conflict (slug) do update
    set content = excluded.content,
        block_type = excluded.block_type,
        station = excluded.station
    where 'inline' = any(workout_blocks.tags);

  select id into v_id from workout_blocks where slug = v_slug;
  return v_id;
end;
$$;

revoke all on function resolve_plan_block(jsonb, text) from public;
grant execute on function resolve_plan_block(jsonb, text) to authenticated, service_role;

create or replace function persist_plan(p jsonb)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_profile uuid := (p->>'profile_id')::uuid;
  v_plan uuid;
  v_phase uuid;
  v_week uuid;
  v_session uuid;
  phase jsonb;
  wk jsonb;
  sess jsonb;
begin
  if auth.uid() is not null and not exists (
    select 1 from athlete_profiles ap
    where ap.id = v_profile and ap.user_id = auth.uid()
  ) then
    raise exception 'not_authorized';
  end if;

  update plans set status = 'abandoned'
  where profile_id = v_profile and status in ('active', 'paused', 'rehab');

  insert into plans (profile_id, race_id, race_date, status, total_weeks, engine_version, stripe_payment_id)
  values (
    v_profile,
    nullif(p->>'race_id', '')::uuid,
    (p->>'race_date')::date,
    coalesce(nullif(p->>'status', ''), 'active')::plan_status_t,
    (p->>'total_weeks')::int,
    coalesce(nullif(p->>'engine_version', ''), 'v1.2'),
    nullif(p->>'stripe_payment_id', '')
  )
  returning id into v_plan;

  for phase in select * from jsonb_array_elements(p->'phases') loop
    insert into plan_phases (plan_id, phase_type, sort_order, start_week, end_week, focus_description, volume_multiplier)
    values (
      v_plan,
      (phase->>'phase_type')::phase_type_t,
      (phase->>'sort_order')::int,
      (phase->>'start_week')::int,
      (phase->>'end_week')::int,
      phase->>'focus_description',
      (phase->>'volume_multiplier')::numeric
    )
    returning id into v_phase;

    for wk in select * from jsonb_array_elements(phase->'weeks') loop
      insert into plan_weeks (phase_id, plan_id, week_number, is_deload, is_benchmark_week, weekly_goal, target_sessions, status)
      values (
        v_phase,
        v_plan,
        (wk->>'week_number')::int,
        coalesce((wk->>'is_deload')::bool, false),
        coalesce((wk->>'is_benchmark_week')::bool, false),
        wk->>'weekly_goal',
        coalesce((wk->>'target_sessions')::int, 4),
        case when (wk->>'week_number')::int = 1 then 'current' else 'upcoming' end::week_status_t
      )
      returning id into v_week;

      for sess in select * from jsonb_array_elements(wk->'sessions') loop
        insert into sessions (week_id, plan_id, day_hint, day_slot, session_type, title, planned_duration_min, intensity_rpe_target, sort_order)
        values (
          v_week,
          v_plan,
          (sess->>'day_hint')::int,
          coalesce(nullif(sess->>'day_slot', ''), 'am')::day_slot_t,
          (sess->>'session_type')::session_type_t,
          sess->>'title',
          (sess->>'planned_duration_min')::int,
          (sess->>'intensity_rpe_target')::int,
          coalesce((sess->>'sort_order')::int, 0)
        )
        returning id into v_session;

        -- resolve_plan_block: a library uuid passes through; an engine-rendered
        -- block (compromised session, workout collection) is stored by slug.
        insert into session_blocks (session_id, block_id, sort_order, load_adjustments)
        select
          v_session,
          resolve_plan_block(b, sess->>'session_type'),
          coalesce((b->>'sort_order')::int, 0),
          coalesce(b->'load_adjustments', '{}'::jsonb)
        from jsonb_array_elements(coalesce(sess->'blocks', '[]'::jsonb)) b;
      end loop;
    end loop;
  end loop;

  return v_plan;
end;
$$;

revoke all on function persist_plan(jsonb) from public;
grant execute on function persist_plan(jsonb) to authenticated, service_role;

alter table athlete_profiles
  add column if not exists workout_collection text not null default 'standard'
  check (workout_collection in ('standard', 'verona'));

-- ── import bookkeeping ─────────────────────────────────────────────────────
alter table athlete_race_results add column if not exists source text;
alter table athlete_race_results add column if not exists source_id text;
create unique index if not exists athlete_race_results_source_uidx
  on athlete_race_results(profile_id, source, source_id);

alter table benchmark_results add column if not exists source text;
alter table benchmark_results add column if not exists source_id text;
create unique index if not exists benchmark_results_source_uidx
  on benchmark_results(profile_id, source, source_id);

create table if not exists imported_workouts (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  source text not null,
  source_id text not null,
  done_on date not null,
  kind text not null check (char_length(kind) <= 40),
  title text check (char_length(title) <= 200),
  duration_min int check (duration_min between 0 and 600),
  rpe numeric check (rpe between 0 and 10),
  distance_km numeric check (distance_km between 0 and 200),
  notes text check (char_length(notes) <= 2000),
  imported_at timestamptz not null default now(),
  unique (profile_id, source, source_id)
);
create index if not exists imported_workouts_profile_idx on imported_workouts(profile_id, done_on);

alter table imported_workouts enable row level security;

drop policy if exists iw_all on imported_workouts;
create policy iw_all on imported_workouts for all
  using (owns_profile(profile_id))
  with check (owns_profile(profile_id));

-- ── full-distance station benchmarks ───────────────────────────────────────
insert into benchmark_definitions (slug, name, metric_type, protocol) values
  ('station_ski_1000',     'SkiErg 1000 m',            'time_sec', 'Race distance, fresh or after a warm-up. Same erg and damper every time.'),
  ('station_push_50',      'Sled Push 50 m',           'time_sec', 'Race distance at race weight. Note the surface — carpet and rubber are not the same test.'),
  ('station_pull_50',      'Sled Pull 50 m',           'time_sec', 'Race distance at race weight, staying behind the line like in the race.'),
  ('station_bbj_80',       'Burpee Broad Jumps 80 m',  'time_sec', 'Race distance, unbroken if you can.'),
  ('station_row_1000',     'Row 1000 m',               'time_sec', 'Race distance. Same rower and damper every time.'),
  ('station_farmers_200',  'Farmers Carry 200 m',      'time_sec', 'Race distance at race weight.'),
  ('station_lunges_100',   'Sandbag Lunges 100 m',     'time_sec', 'Race distance at race weight.'),
  ('station_wallballs_100','Wall Balls 100 reps',      'time_sec', 'All hundred reps for time, after a run or a station block — the race never gives you fresh legs for them.')
on conflict (slug) do nothing;

-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- 0031 — two strength days a week, and a fixed game day.
--
-- strength_per_week: 1 (the default, unchanged) or 2. With 2, the week's
-- lightest slot (mobility, else the recovery run) becomes a second strength
-- day — never a hard session, the long run or the station day; the taper
-- keeps one. micro.ts → addStrengthDays().
--
-- preferred_game_day: the weekday the week's simulation, or else its first
-- compromised run, is pinned to — like preferred_long_run_day. A hard pin;
-- a collision comes back as a warning on the settings page.
-- ============================================================================

alter table athlete_profiles
  add column if not exists strength_per_week int not null default 1
  check (strength_per_week between 1 and 2);

alter table athlete_profiles
  add column if not exists preferred_game_day int
  check (preferred_game_day between 1 and 7);

-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- 0032 — vacations, entered ahead of time.
--
-- mode 'maintain': easy runs, one optional quality run, bodyweight — no
-- stations, sled or game days. mode 'off': nothing planned. The race date
-- stays fixed; the simulation and the benchmark weeks move out of the
-- vacation, and the week the athlete comes back in is a lighter re-entry
-- week (src/lib/engine/vacation.ts). Vacation days do not count towards the
-- nightly "days without a session" rebase.
-- ============================================================================

-- Guard: a table of the same name from another app must not be altered.
-- If one exists without this migration's columns, stop before changing anything.
do $$
begin
  if to_regclass('public.vacations') is not null and not exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'vacations' and column_name = 'starts_on'
  ) then
    raise exception 'Table public.vacations already exists with a different structure (no column starts_on). It is not HyroxApp''s — rename or remove it, or run HyroxApp in its own Supabase project.';
  end if;
end $$;

create table if not exists vacations (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  starts_on date not null,
  ends_on date not null,
  mode text not null default 'maintain' check (mode in ('maintain', 'off')),
  note text check (char_length(note) <= 80),
  created_at timestamptz not null default now(),
  check (ends_on >= starts_on),
  check (ends_on - starts_on <= 60)
);
create index if not exists vacations_profile_idx on vacations(profile_id, starts_on);

alter table vacations enable row level security;

drop policy if exists vac_all on vacations;
create policy vac_all on vacations for all
  using (owns_profile(profile_id))
  with check (owns_profile(profile_id));

-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- 0033 — the training branch that ran beside main (late August), brought in.
--
-- These columns came with that work. A database that already ran its
-- migrations has them; "if not exists" keeps this harmless there.
--
--   athlete_profiles.preferred_double_days   the athlete pins the PM days
--   plans.starts_on                           the Monday week 1 begins on
--   plans.kind                                race cycle or transition block
--   athlete_state.measured_station_seconds    station splits from the last race
--   athlete_profiles.station_substitutions    standing swaps when a station is busy
--
-- Goal time: that work stored it as athlete_profiles.goal_race_time_sec; main
-- calls it target_time_sec (0029). One goal, one column: a value from the old
-- column is copied over where target_time_sec is still empty, and nothing
-- reads goal_race_time_sec any more. The old column is left in place.
--
-- Race results: that work had its own race_results table. Race results now
-- live in athlete_race_results (0029); race_results is left untouched.
--
-- resolve_plan_block() learns the branch's pinned catalogue ids: a uuid that
-- names an existing block passes through; one that does not (the catalogue
-- seed has not run yet) is stored by slug under that id. persist_plan gains
-- starts_on and kind.
-- ============================================================================

alter table athlete_profiles
  add column if not exists preferred_double_days int[] not null default '{}';

alter table plans add column if not exists starts_on date;
update plans
set starts_on = ((generated_at at time zone 'UTC')::date
  - ((extract(isodow from (generated_at at time zone 'UTC'))::int - 1) || ' days')::interval)::date
where starts_on is null;
alter table plans
  alter column starts_on set not null,
  alter column starts_on set default (
    current_date - ((extract(isodow from current_date)::int - 1) || ' days')::interval
  )::date;

alter table plans
  add column if not exists kind text not null default 'race';
do $$ begin
  alter table plans add constraint plans_kind_check check (kind in ('race', 'transition'));
exception when duplicate_object then null; end $$;

alter table athlete_state
  add column if not exists measured_station_seconds jsonb not null default '{}'::jsonb;

alter table athlete_profiles
  add column if not exists station_substitutions jsonb not null default '{}'::jsonb;

-- One goal time.
do $$ begin
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'athlete_profiles' and column_name = 'goal_race_time_sec'
  ) then
    execute 'update athlete_profiles set target_time_sec = goal_race_time_sec
             where target_time_sec is null and goal_race_time_sec between 2400 and 14400';
  end if;
end $$;

create or replace function resolve_plan_block(b jsonb, p_session_type text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_raw text := b->>'block_id';
  v_is_uuid boolean := coalesce(v_raw ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', false);
  v_slug text;
  v_id uuid;
begin
  if v_is_uuid then
    select id into v_id from workout_blocks where id = v_raw::uuid;
    if found then return v_id; end if;
  end if;
  v_slug := coalesce(nullif(b->>'slug', ''), case when v_is_uuid then null else v_raw end);
  if v_slug is null then
    raise exception 'block_without_id_or_slug';
  end if;

  -- An inline row follows the engine's current content; a real library row
  -- with the same slug is never overwritten.
  insert into workout_blocks (id, slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags)
  values (
    case when v_is_uuid then v_raw::uuid else gen_random_uuid() end,
    v_slug,
    coalesce(nullif(b->>'block_type', ''), 'main')::block_type_t,
    nullif(b->>'station', '')::station_t,
    coalesce(b->'content', '[]'::jsonb),
    'gym',
    2,
    '{}',
    array['inline', coalesce(p_session_type, '')]
  )
  on conflict (slug) do update
    set content = excluded.content,
        block_type = excluded.block_type,
        station = excluded.station
    where 'inline' = any(workout_blocks.tags);

  select id into v_id from workout_blocks where slug = v_slug;
  return v_id;
end;
$$;

revoke all on function resolve_plan_block(jsonb, text) from public;
grant execute on function resolve_plan_block(jsonb, text) to authenticated, service_role;

create or replace function persist_plan(p jsonb)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_profile uuid := (p->>'profile_id')::uuid;
  v_plan uuid;
  v_phase uuid;
  v_week uuid;
  v_session uuid;
  phase jsonb;
  wk jsonb;
  sess jsonb;
begin
  if auth.uid() is not null and not exists (
    select 1 from athlete_profiles ap
    where ap.id = v_profile and ap.user_id = auth.uid()
  ) then
    raise exception 'not_authorized';
  end if;

  update plans set status = 'abandoned'
  where profile_id = v_profile and status in ('active', 'paused', 'rehab');

  insert into plans (profile_id, race_id, race_date, starts_on, kind, status, total_weeks, engine_version, stripe_payment_id)
  values (
    v_profile,
    nullif(p->>'race_id', '')::uuid,
    (p->>'race_date')::date,
    -- The Monday the plan's week 1 begins on. Sent by the caller so the
    -- athlete can start next Monday rather than mid-week; absent, the current
    -- week's Monday, which is what generated_at used to imply.
    coalesce(
      nullif(p->>'starts_on', '')::date,
      (current_date - ((extract(isodow from current_date)::int - 1) || ' days')::interval)::date
    ),
    coalesce(nullif(p->>'kind', ''), 'race'),
    coalesce(nullif(p->>'status', ''), 'active')::plan_status_t,
    (p->>'total_weeks')::int,
    coalesce(nullif(p->>'engine_version', ''), 'v1.2'),
    nullif(p->>'stripe_payment_id', '')
  )
  returning id into v_plan;

  for phase in select * from jsonb_array_elements(p->'phases') loop
    insert into plan_phases (plan_id, phase_type, sort_order, start_week, end_week, focus_description, volume_multiplier)
    values (
      v_plan,
      (phase->>'phase_type')::phase_type_t,
      (phase->>'sort_order')::int,
      (phase->>'start_week')::int,
      (phase->>'end_week')::int,
      phase->>'focus_description',
      (phase->>'volume_multiplier')::numeric
    )
    returning id into v_phase;

    for wk in select * from jsonb_array_elements(phase->'weeks') loop
      insert into plan_weeks (phase_id, plan_id, week_number, is_deload, is_benchmark_week, weekly_goal, target_sessions, status)
      values (
        v_phase,
        v_plan,
        (wk->>'week_number')::int,
        coalesce((wk->>'is_deload')::bool, false),
        coalesce((wk->>'is_benchmark_week')::bool, false),
        wk->>'weekly_goal',
        coalesce((wk->>'target_sessions')::int, 4),
        case when (wk->>'week_number')::int = 1 then 'current' else 'upcoming' end::week_status_t
      )
      returning id into v_week;

      for sess in select * from jsonb_array_elements(wk->'sessions') loop
        insert into sessions (week_id, plan_id, day_hint, day_slot, session_type, title, planned_duration_min, intensity_rpe_target, sort_order)
        values (
          v_week,
          v_plan,
          (sess->>'day_hint')::int,
          coalesce(nullif(sess->>'day_slot', ''), 'am')::day_slot_t,
          (sess->>'session_type')::session_type_t,
          sess->>'title',
          (sess->>'planned_duration_min')::int,
          (sess->>'intensity_rpe_target')::int,
          coalesce((sess->>'sort_order')::int, 0)
        )
        returning id into v_session;

        insert into session_blocks (session_id, block_id, sort_order, load_adjustments)
        select
          v_session,
          resolve_plan_block(b, sess->>'session_type'),
          coalesce((b->>'sort_order')::int, 0),
          coalesce(b->'load_adjustments', '{}'::jsonb)
        from jsonb_array_elements(coalesce(sess->'blocks', '[]'::jsonb)) b;
      end loop;
    end loop;
  end loop;

  return v_plan;
end;
$$;

revoke all on function persist_plan(jsonb) from public;
grant execute on function persist_plan(jsonb) to authenticated, service_role;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0034_macro_idempotency.sql
-- ─────────────────────────────────────────────────────────────────────
-- One macro directive may change a given week once. The claim and the session
-- updates share this transaction, so cron retries cannot compound durations.

create table if not exists macro_directive_applications (
  id uuid primary key default gen_random_uuid(),
  plan_id uuid not null references plans(id) on delete cascade,
  week_id uuid not null references plan_weeks(id) on delete cascade,
  directive text not null check (directive in ('auto_deload', 'trim_week', 'ramp_up')),
  multiplier numeric not null check (multiplier > 0 and multiplier <= 1),
  applied_at timestamptz not null default now(),
  unique (plan_id, week_id, directive)
);

alter table macro_directive_applications enable row level security;

create or replace function apply_macro_scale(
  p_plan uuid,
  p_week uuid,
  p_directive text,
  p_multiplier numeric,
  p_mark_deload boolean default false
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_claim uuid;
begin
  if p_directive not in ('auto_deload', 'trim_week', 'ramp_up') then
    raise exception 'invalid_directive';
  end if;
  if p_multiplier <= 0 or p_multiplier > 1 then
    raise exception 'invalid_multiplier';
  end if;
  if not exists (select 1 from plan_weeks where id = p_week and plan_id = p_plan) then
    raise exception 'week_not_in_plan';
  end if;

  insert into macro_directive_applications(plan_id, week_id, directive, multiplier)
  values (p_plan, p_week, p_directive, p_multiplier)
  on conflict (plan_id, week_id, directive) do nothing
  returning id into v_claim;

  if v_claim is null then return false; end if;

  update sessions
  set planned_duration_min = greatest(15, round(planned_duration_min * p_multiplier)::int)
  where week_id = p_week and status in ('planned', 'moved');

  if p_mark_deload then
    update plan_weeks set is_deload = true where id = p_week;
  end if;
  return true;
end;
$$;

revoke all on function apply_macro_scale(uuid, uuid, text, numeric, boolean) from public, anon, authenticated;
grant execute on function apply_macro_scale(uuid, uuid, text, numeric, boolean) to service_role;

-- Serialize a rebase of the same source plan and commit its audit atomically.
create or replace function rebase_plan_once(p_old uuid, p_payload jsonb, p_reason text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_profile uuid;
  v_status text;
  v_new uuid;
begin
  select profile_id, status::text into v_profile, v_status from plans where id = p_old for update;
  if not found then raise exception 'plan_not_found'; end if;
  if (p_payload->>'profile_id')::uuid is distinct from v_profile then
    raise exception 'profile_mismatch';
  end if;
  select plan_id into v_new from plan_adjustments
  where action_taken->>'type' = 'rebase' and action_taken->>'from_plan' = p_old::text
  order by created_at desc limit 1;
  if v_new is not null then return v_new; end if;
  if v_status not in ('active', 'paused', 'rehab') then raise exception 'stale_plan'; end if;
  v_new := persist_plan(p_payload);
  insert into plan_adjustments(plan_id, layer, trigger, action_taken, reason)
  values (v_new, 'macro', 'pause', jsonb_build_object('type', 'rebase', 'from_plan', p_old), p_reason);
  return v_new;
end;
$$;
revoke all on function rebase_plan_once(uuid, jsonb, text) from public, anon, authenticated;
grant execute on function rebase_plan_once(uuid, jsonb, text) to service_role;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0035_transactional_session_logging.sql
-- ─────────────────────────────────────────────────────────────────────
-- Log, strength sets and status commit together; duplicate deliveries are no-ops.
create or replace function record_session_completion(
  p_session uuid,
  p_completed_as_planned boolean,
  p_rpe int,
  p_duration int,
  p_block_results jsonb,
  p_notes text,
  p_strength_sets jsonb default '[]'::jsonb,
  p_completed_at timestamptz default now()
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_log uuid;
  v_profile uuid;
  v_sets int := 0;
begin
  if p_rpe is null or p_rpe not between 1 and 10 or p_duration is null or p_duration <= 0 then
    raise exception 'invalid_session_values';
  end if;
  select p.profile_id into v_profile
  from sessions s join plans p on p.id = s.plan_id
  join athlete_profiles ap on ap.id = p.profile_id
  where s.id = p_session and (ap.user_id = auth.uid() or auth.role() = 'service_role')
  for update of s;
  if not found then raise exception 'not_authorized'; end if;

  if jsonb_typeof(coalesce(p_strength_sets, '[]'::jsonb)) <> 'array'
    or jsonb_array_length(coalesce(p_strength_sets, '[]'::jsonb)) > 60 then
    raise exception 'invalid_strength_sets';
  end if;
  -- SECURITY DEFINER must also validate the referenced exercise owner.
  if exists (
    select 1 from jsonb_to_recordset(coalesce(p_strength_sets, '[]'::jsonb)) as x(exercise_id uuid)
    where x.exercise_id is not null and not exists (
      select 1 from strength_exercises e join strength_templates t on t.id = e.template_id
      where e.id = x.exercise_id and t.profile_id = v_profile
    )
  ) then raise exception 'exercise_not_owned'; end if;

  insert into session_logs(
    session_id, completed_as_planned, rpe_actual, duration_actual_min,
    block_results, notes, completed_at
  ) values (
    p_session, p_completed_as_planned, p_rpe, p_duration,
    p_block_results, p_notes, coalesce(p_completed_at, now())
  )
  on conflict (session_id) do nothing returning id into v_log;
  if v_log is null then return jsonb_build_object('created', false, 'strength_sets', 0); end if;

  insert into strength_set_logs(
    session_id, exercise_id, exercise_name, set_number, reps, load_kg, logged_at
  )
  select p_session, x.exercise_id, trim(x.exercise_name), x.set_number,
    x.reps, x.load_kg, coalesce(p_completed_at, now())
  from jsonb_to_recordset(coalesce(p_strength_sets, '[]'::jsonb)) as x(
    exercise_id uuid, exercise_name text, set_number int, reps int, load_kg numeric
  )
  where trim(coalesce(x.exercise_name, '')) <> '' and (x.reps is not null or x.load_kg is not null);
  get diagnostics v_sets = row_count;

  update sessions set status = 'done' where id = p_session;
  return jsonb_build_object('created', true, 'strength_sets', v_sets);
end;
$$;
revoke all on function record_session_completion(uuid, boolean, int, int, jsonb, text, jsonb, timestamptz)
  from public, anon;
grant execute on function record_session_completion(uuid, boolean, int, int, jsonb, text, jsonb, timestamptz)
  to authenticated, service_role;

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0036_garmin_runs.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- 0036 — Garmin running history for the /progress/running dashboard.
--
-- Filled by POST /api/garmin/import (secret-guarded, service role). This is
-- history for display: nothing here touches the plan or the engine's state.
-- start_local is the watch's local wall time, so weeks bucket on the day the
-- athlete actually ran, whatever the server's time zone.
-- ============================================================================

create table if not exists garmin_runs (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  activity_id bigint not null,
  name text check (char_length(name) <= 200),
  activity_type text not null check (char_length(activity_type) <= 60),
  event_type text check (char_length(event_type) <= 40),
  start_local timestamp not null,
  distance_m numeric not null check (distance_m between 0 and 400000),
  duration_s numeric not null check (duration_s between 0 and 172800),
  avg_hr int check (avg_hr between 20 and 250),
  max_hr int check (max_hr between 20 and 250),
  elevation_gain_m numeric check (elevation_gain_m between 0 and 20000),
  calories int check (calories between 0 and 20000),
  imported_at timestamptz not null default now(),
  unique (profile_id, activity_id)
);

create index if not exists garmin_runs_profile_idx on garmin_runs(profile_id, start_local);

-- One row per day: Garmin's VO2max estimate and its race predictions.
create table if not exists garmin_fitness (
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  on_date date not null,
  vo2max numeric check (vo2max between 10 and 100),
  pred_5k_sec int check (pred_5k_sec between 600 and 7200),
  pred_10k_sec int check (pred_10k_sec between 1200 and 14400),
  pred_half_sec int check (pred_half_sec between 2400 and 36000),
  pred_marathon_sec int check (pred_marathon_sec between 4800 and 72000),
  updated_at timestamptz not null default now(),
  primary key (profile_id, on_date)
);

alter table garmin_runs enable row level security;
alter table garmin_fitness enable row level security;

-- Read your own; writes come only from the import route's service role.
drop policy if exists garmin_runs_read on garmin_runs;
create policy garmin_runs_read on garmin_runs for select
  using (profile_id in (select id from athlete_profiles where user_id = auth.uid()));

drop policy if exists garmin_fitness_read on garmin_fitness;
create policy garmin_fitness_read on garmin_fitness for select
  using (profile_id in (select id from athlete_profiles where user_id = auth.uid()));

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0037_garmin_run_session.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- 0037 — which planned session a Garmin run was logged against.
--
-- Set by /api/garmin/import when a run is matched to a planned run session of
-- the current week. A run with a session is already in the load through its
-- log; a run without one enters the load as an unplanned run.
-- ============================================================================

alter table garmin_runs
  add column if not exists session_id uuid references sessions(id) on delete set null;

create index if not exists garmin_runs_session_idx on garmin_runs(session_id);

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0038_hub_strength_links.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- 0038 — MyHealthHub strength workouts and the session each one ticked off.
--
-- Written by POST /api/hub/strength (service role). Keyed by the hub's own
-- workout id, so a redelivered workout logs once, an edited one is undone and
-- logged again, and a deleted one is undone.
-- ============================================================================

create table if not exists hub_strength_links (
  profile_id uuid not null references athlete_profiles(id) on delete cascade,
  hub_workout_id text not null check (char_length(hub_workout_id) <= 100),
  session_id uuid references sessions(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (profile_id, hub_workout_id)
);
create index if not exists hub_strength_links_session_idx on hub_strength_links(session_id);

alter table hub_strength_links enable row level security;

drop policy if exists hub_strength_links_read on hub_strength_links;
create policy hub_strength_links_read on hub_strength_links for select
  using (profile_id in (select id from athlete_profiles where user_id = auth.uid()));

-- ─────────────────────────────────────────────────────────────────────
-- supabase/migrations/0039_sled_race_weights.sql
-- ─────────────────────────────────────────────────────────────────────
-- ============================================================================
-- 0039 — Sled weights as in the rulebook, sled included.
--
-- Some library sessions and the Verona collection carried 125/175 kg (push) and
-- 78/128 kg (pull) as race weight. The rulebook says 152/202 and 103/153. The
-- "20-30 % over race weight" loads were derived from the wrong base.
--
-- Only the listed library rows and the stored Verona sessions change; heavier
-- or lighter sleds that are meant that way (cr_a1_double_sled,
-- sw_b2_emom_stations) stay. Running it twice changes nothing.
-- ============================================================================
update workout_blocks b
set content = fixed.content
from (
  select id,
    regexp_replace(regexp_replace(regexp_replace(regexp_replace(
    regexp_replace(regexp_replace(regexp_replace(regexp_replace(
      content::text,
      '"125 kg( total)?"', '"152 kg\1"', 'g'),
      '"175 kg( total)?"', '"202 kg\1"', 'g'),
      '"78 kg( total)?"', '"103 kg\1"', 'g'),
      '"128 kg( total)?"', '"153 kg\1"', 'g'),
      '"150-160 kg"', '"180-200 kg"', 'g'),
      '"210-225 kg"', '"240-265 kg"', 'g'),
      '"95-100 kg"', '"125-135 kg"', 'g'),
      '"155-165 kg"', '"185-200 kg"', 'g')::jsonb as content
  from workout_blocks
  where slug in (
    'cr_run_sled', 'cr_sled_brick', 'st_sled_push', 'st_sled_pull',
    'sv_push_pull_circuit', 'sv_engine_gauntlet', 'sv_station_intervals_3x3', 'sv_neural_priming'
  ) or (slug like 'vr\_%' and 'inline' = any(tags))
) fixed
where b.id = fixed.id and b.content is distinct from fixed.content;

-- >>> generated: compromised running
-- ============================================================================
-- Compromised running: 60 sessions, five levels x four phases x three.
--
-- GENERATED from src/lib/engine/compromisedSessions.ts — do not edit by hand.
--   WRITE_SEED=1 npx vitest run librarySeed
--
-- The ids are pinned in the catalogue, because the engine names them while
-- building a plan: session_blocks.block_id points straight at these rows.
-- ============================================================================

insert into workout_blocks (id, slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('9f3f6a03-0910-50fa-9426-471bce36f344', 'cr_b1_squat_sandwich', 'main', null,
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Zone 2 run","distance_m":400,"is_run":true},{"exercise":"Goblet squats, light","reps":15},{"exercise":"Zone 2 run","distance_m":400,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,base}'),
('b6c3d7c1-839e-542f-9764-1c11fe73c6c1', 'cr_b1_ski_to_run', 'main', 'ski_erg',
 '[{"exercise":"4 rounds"},{"exercise":"SkiErg, aerobic — steady, not a sprint","distance_m":250},{"exercise":"Zone 2 run, straight off the erg","distance_m":500,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,base,ski_erg}'),
('b08d6e5a-c82e-51ad-bcd8-2cf993da64d1', 'cr_b1_light_sled', 'main', 'sled_push',
 '[{"exercise":"3 rounds"},{"exercise":"Sled push, light","distance_m":20,"load_by_division":{"open":"50 kg","pro":"75 kg"}},{"exercise":"Easy jog — let the legs come back","distance_m":600,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,base,sled_push}'),
('2fc1f3aa-ae02-5b1c-924b-f019459ea528', 'cr_b2_deadlift_burpee', 'main', null,
 '[{"exercise":"4 rounds — 90 s between rounds","rest_sec":90},{"exercise":"Run, Zone 3-4","distance_m":500,"is_run":true},{"exercise":"Kettlebell deadlifts","reps":12,"load_by_division":{"open":"24 kg","pro":"32 kg"}},{"exercise":"Burpees","reps":10}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,build}'),
('2fd63911-d5bd-5ba1-98d8-2a3bf9680627', 'cr_b2_lunge_to_pace', 'main', 'sandbag_lunges',
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Sandbag lunges, light","distance_m":40,"load_by_division":{"open":"10 kg","pro":"20 kg"}},{"exercise":"Run at race pace, immediately","distance_m":800,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,build,sandbag_lunges}'),
('e7e90191-e94e-5484-b9b8-cb1626c245d6', 'cr_b2_row_lunge_run', 'main', 'row',
 '[{"exercise":"4 rounds"},{"exercise":"Row","distance_m":250},{"exercise":"Walking lunges","distance_m":20},{"exercise":"Run","distance_m":500,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,build,row}'),
('2fddd0ea-787c-5939-9e54-83e6a9b2d10b', 'cr_b3_mini_sim', 'main', 'wall_balls',
 '[{"exercise":"2 rounds"},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"SkiErg","distance_m":500},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"Wall balls","reps":20,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,peak,wall_balls}'),
('c92797c9-eaff-5c11-bb58-947dc99ddd0b', 'cr_b3_carry_jump_run', 'main', 'burpee_broad_jump',
 '[{"exercise":"3 rounds"},{"exercise":"Farmers carry","distance_m":50,"load_by_division":{"open":"2×16 kg","pro":"2×24 kg"}},{"exercise":"Burpee broad jumps","reps":15},{"exercise":"Run at race pace, no walk-in","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,peak,burpee_broad_jump}'),
('34f64495-a5bc-5902-aa46-2df26494ec9a', 'cr_b3_half_sim', 'main', null,
 '[{"exercise":"Four runs, each broken by the next station in race order"},{"exercise":"Run 1 → SkiErg 1000 m","distance_m":1000,"is_run":true},{"exercise":"Run 2 → Sled push 50 m","distance_m":1000,"is_run":true},{"exercise":"Run 3 → Sled pull 50 m","distance_m":1000,"is_run":true},{"exercise":"Run 4 → Burpee broad jumps 80 m","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,peak}'),
('e0a4ba47-01aa-5657-a18c-ba4435bbb990', 'cr_b4_short_sharp', 'main', 'wall_balls',
 '[{"exercise":"2 rounds"},{"exercise":"Run at race pace","distance_m":400,"is_run":true},{"exercise":"Wall balls","reps":10,"load_by_division":{"open":"6 kg","pro":"9 kg"}},{"exercise":"Run at easy","distance_m":400,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,taper,wall_balls}'),
('caf7ab13-a6e1-509e-a14f-7231511edc85', 'cr_b4_transition_drill', 'main', 'ski_erg',
 '[{"exercise":"3 rounds"},{"exercise":"SkiErg","distance_m":200},{"exercise":"Run at race pace — focus on how fast you get moving","distance_m":500,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,taper,ski_erg}'),
('e73ee23e-b18b-5322-ad29-32242cc85e77', 'cr_b4_single_rehearsal', 'main', 'sled_push',
 '[{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"Sled push, light","distance_m":20,"load_by_division":{"open":"50 kg","pro":"75 kg"}},{"exercise":"Cool-down run","distance_m":500,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,beginner,taper,sled_push}'),
('bf4524d0-9fec-5afb-94ba-b4648529bebd', 'cr_i1_squat_row', 'main', 'row',
 '[{"exercise":"4 rounds"},{"exercise":"Zone 2 run","distance_m":800,"is_run":true},{"exercise":"Air squats","reps":20},{"exercise":"Row, aerobic","distance_m":200}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,base,row}'),
('ea04c866-a724-5818-9df3-63ac7d353fdc', 'cr_i1_ski_sled_run', 'main', 'sled_push',
 '[{"exercise":"3 rounds"},{"exercise":"SkiErg","distance_m":500},{"exercise":"Sled push at 60% of race weight","distance_m":30,"load_by_division":{"open":"90 kg","pro":"120 kg"}},{"exercise":"Zone 2 run","distance_m":800,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,base,sled_push}'),
('24123a24-d994-5ce1-a5ef-89e9db5dcbcd', 'cr_i1_carry_kilometre', 'main', 'farmers_carry',
 '[{"exercise":"4 rounds"},{"exercise":"Run at zone 2 to low Zone 3","distance_m":1000,"is_run":true},{"exercise":"Farmers walk, moderate","distance_m":40,"load_by_division":{"open":"2×20 kg","pro":"2×28 kg"}}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,base,farmers_carry}'),
('7a3bba7a-941b-5e7d-b258-83f13328f509', 'cr_i2_sled_threshold', 'main', 'sled_push',
 '[{"exercise":"4 rounds"},{"exercise":"Sled push at race weight","distance_m":30,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Run at threshold, Zone 4 — straight off the sled","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,build,sled_push}'),
('b7e82c71-83d7-54c1-b36d-22c3ca50a3c2', 'cr_i2_row_bbj_5k', 'main', 'burpee_broad_jump',
 '[{"exercise":"3 rounds — 90 s between rounds","rest_sec":90},{"exercise":"Row","distance_m":500},{"exercise":"Burpee broad jumps","reps":20},{"exercise":"Run at 5k pace","distance_m":800,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,build,burpee_broad_jump}'),
('2b7257c5-a6de-5e9d-a79d-00b59d23a8b0', 'cr_i2_lunge_race_pace', 'main', 'sandbag_lunges',
 '[{"exercise":"4 rounds"},{"exercise":"Sandbag lunges at race weight","distance_m":50,"load_by_division":{"open":"20 kg","pro":"30 kg"}},{"exercise":"Run at race pace","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,build,sandbag_lunges}'),
('f91b83a1-cdfd-5d4d-bcb4-9382f24ae499', 'cr_i3_sled_sandwich', 'main', 'wall_balls',
 '[{"exercise":"3 rounds"},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"Sled push","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"Wall balls","reps":25,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,peak,wall_balls}'),
('35031523-055a-50f0-b078-e1632cbfd74d', 'cr_i3_ski_carry_chain', 'main', 'farmers_carry',
 '[{"exercise":"4 rounds"},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"SkiErg","distance_m":500},{"exercise":"Farmers carry","distance_m":100,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,peak,farmers_carry}'),
('710d912c-2a16-5bb0-866d-defbefc5af46', 'cr_i3_brick_density', 'main', 'burpee_broad_jump',
 '[{"exercise":"5 rounds"},{"exercise":"Run at above race pace","distance_m":600,"is_run":true},{"exercise":"Burpee broad jumps","reps":15},{"exercise":"Wall balls","reps":15,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,peak,burpee_broad_jump}'),
('073d2d29-9596-50ba-93fe-0ef81ec70e6e', 'cr_i4_row_sandwich', 'main', 'row',
 '[{"exercise":"3 rounds"},{"exercise":"Run at race pace","distance_m":500,"is_run":true},{"exercise":"Row","distance_m":250},{"exercise":"Run at zone 2","distance_m":500,"is_run":true}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,taper,row}'),
('0571705b-3b10-5cb0-9981-14aa87755545', 'cr_i4_sharpening_sled', 'main', 'sled_push',
 '[{"exercise":"2 rounds"},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"Sled push — sharpening, never to failure","distance_m":20,"load_by_division":{"open":"152 kg","pro":"202 kg"}}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,taper,sled_push}'),
('05ef976e-b100-5209-95ef-3f22e8fb74d5', 'cr_i4_over_pace_touch', 'main', 'wall_balls',
 '[{"exercise":"Three efforts, full recovery between"},{"exercise":"Run at above race pace","distance_m":400,"is_run":true},{"exercise":"Wall balls between efforts","reps":10,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 1, '{compromised_run}', '{compromised,intermediate,taper,wall_balls}'),
('9324bc34-4403-5811-80b1-8c184d5d4b36', 'cr_a1_ski_carry_volume', 'main', 'farmers_carry',
 '[{"exercise":"5 rounds"},{"exercise":"Zone 2 run","distance_m":1000,"is_run":true},{"exercise":"SkiErg, aerobic","distance_m":500},{"exercise":"Heavy kettlebell carry","distance_m":40,"load_by_division":{"open":"2×28 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,base,farmers_carry}'),
('1df8d898-bfe3-51b5-b215-1f0b6bcd497a', 'cr_a1_double_sled', 'main', 'sled_pull',
 '[{"exercise":"4 rounds"},{"exercise":"Run","distance_m":800,"is_run":true},{"exercise":"Heavy sled push","distance_m":30,"load_by_division":{"open":"175 kg","pro":"225 kg"}},{"exercise":"Heavy sled pull","distance_m":30,"load_by_division":{"open":"125 kg","pro":"175 kg"}}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,base,sled_pull}'),
('cc041fcf-9847-5db8-bca1-5341fa91d00b', 'cr_a1_long_z2_brick', 'main', 'row',
 '[{"exercise":"3 rounds"},{"exercise":"Zone 2 run","distance_m":1500,"is_run":true},{"exercise":"Goblet squats","reps":30,"load_by_division":{"open":"24 kg","pro":"32 kg"}},{"exercise":"Row","distance_m":500}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,base,row}'),
('1436392a-8bc4-5c62-a061-14c488810303', 'cr_a2_sled_pace_discipline', 'main', 'sled_push',
 '[{"exercise":"4 rounds"},{"exercise":"Sled push at competition weight","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Run at threshold — hold 4:45-5:00 min/km, no faster off the sled","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,build,sled_push}'),
('cc8b0e21-2fdf-554d-9b68-e9e3a324e212', 'cr_a2_row_lunge_race', 'main', 'sandbag_lunges',
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Row at race pace","distance_m":500},{"exercise":"Sandbag lunges","distance_m":60,"load_by_division":{"open":"20 kg","pro":"30 kg"}},{"exercise":"Run at race pace","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,build,sandbag_lunges}'),
('66fe6ee5-a914-51da-b625-2d87532749e5', 'cr_a2_jumps_walls_5k', 'main', 'burpee_broad_jump',
 '[{"exercise":"4 rounds"},{"exercise":"Burpee broad jumps","reps":20},{"exercise":"Wall balls","reps":25,"load_by_division":{"open":"6 kg","pro":"9 kg"}},{"exercise":"Run at 5k pace","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,build,burpee_broad_jump}'),
('20cc220c-3d30-5091-8480-2736e5d84fe2', 'cr_a3_split_consistency', 'main', 'sled_pull',
 '[{"exercise":"4 rounds"},{"exercise":"Run at race pace — note the split","distance_m":1000,"is_run":true},{"exercise":"Sled push","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Run at race pace — within 5 s of the first","distance_m":1000,"is_run":true},{"exercise":"Sled pull","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"}}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,peak,sled_pull}'),
('3da94aa0-999c-5428-8be3-8658004e0149', 'cr_a3_race_intensity_chain', 'main', 'wall_balls',
 '[{"exercise":"3 rounds"},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"SkiErg","distance_m":500},{"exercise":"Farmers carry","distance_m":100,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}},{"exercise":"Wall balls at race intensity","reps":50,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,peak,wall_balls}'),
('c6810fd0-4c00-5003-9db1-ecdcb3a95993', 'cr_a3_pacing_stress', 'main', 'sandbag_lunges',
 '[{"exercise":"Six efforts, alternating the station between them"},{"exercise":"Run 5-10 s/km faster than race pace","distance_m":800,"is_run":true},{"exercise":"Lunges (odd rounds)","distance_m":40,"load_by_division":{"open":"20 kg","pro":"30 kg"}},{"exercise":"Burpee broad jumps (even rounds)","reps":20}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,peak,sandbag_lunges}'),
('8f68273c-af1c-5eb8-976a-63cc345c2aa3', 'cr_a4_ski_sandwich', 'main', 'ski_erg',
 '[{"exercise":"3 rounds"},{"exercise":"Run at race pace","distance_m":600,"is_run":true},{"exercise":"SkiErg","distance_m":250},{"exercise":"Run at zone 2","distance_m":400,"is_run":true}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,taper,ski_erg}'),
('15a76eec-83e8-586a-aefb-af26e45db07c', 'cr_a4_kilometre_touch', 'main', 'sled_push',
 '[{"exercise":"2 rounds"},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"Sled push, short","distance_m":25,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Wall balls","reps":15,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,taper,sled_push}'),
('c18b695b-dc1d-56c6-a217-51413c89fb81', 'cr_a4_roxzone_drills', 'main', null,
 '[{"exercise":"Four accelerations with a full transition rehearsal after each"},{"exercise":"Run: accelerate to race pace and beyond","distance_m":300,"is_run":true},{"exercise":"Transition drill — into and out of the station area, fast"}]'::jsonb,
 'gym', 2, '{compromised_run}', '{compromised,advanced,taper}'),
('cc1394cb-130c-5627-ae61-2bcd46264d16', 'cr_e1_ski_drag_volume', 'main', 'ski_erg',
 '[{"exercise":"5 rounds"},{"exercise":"Zone 2 run","distance_m":1200,"is_run":true},{"exercise":"SkiErg, aerobic","distance_m":500},{"exercise":"Sled drag","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"}}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,base,ski_erg}'),
('5894ccfe-fe02-5bd5-855f-e56865dcc9cc', 'cr_e1_heavy_double_sled', 'main', 'sled_push',
 '[{"exercise":"4 rounds"},{"exercise":"Run","distance_m":1000,"is_run":true},{"exercise":"Heavy sled push","distance_m":40,"load_by_division":{"open":"120+ kg","pro":"180+ kg"}},{"exercise":"Heavy sled pull","distance_m":40,"load_by_division":{"open":"120 kg","pro":"160 kg"}}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,base,sled_push}'),
('48f71c48-800a-5eb2-825d-4b4621dbe421', 'cr_e1_long_aerobic_chain', 'main', 'farmers_carry',
 '[{"exercise":"3 rounds"},{"exercise":"Zone 2 run","distance_m":2000,"is_run":true},{"exercise":"Row","distance_m":1000},{"exercise":"Farmers carry","distance_m":100,"load_by_division":{"open":"2×32 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,base,farmers_carry}'),
('02077719-5b5b-56cf-bf4f-aad5b8c9828d', 'cr_e2_lactate_accumulation', 'main', 'sled_push',
 '[{"exercise":"4 rounds"},{"exercise":"Sled push, maximum pressure","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Run at 4:15-4:25 min/km — no transition, straight into it","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,build,sled_push}'),
('28b0603c-8908-5890-830e-b6c899963e55', 'cr_e2_row_bbj_subthreshold', 'main', 'burpee_broad_jump',
 '[{"exercise":"4 rounds — 3 min between rounds","rest_sec":180},{"exercise":"Row at race pace","distance_m":500},{"exercise":"Burpee broad jumps","reps":25},{"exercise":"Run at sub-threshold","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,build,burpee_broad_jump}'),
('dd93d730-85f1-5fbb-b28f-31a08f41f927', 'cr_e2_lunge_split_drift', 'main', 'sandbag_lunges',
 '[{"exercise":"4 rounds"},{"exercise":"Sandbag lunges","distance_m":80,"load_by_division":{"open":"20 kg","pro":"30 kg"}},{"exercise":"Run — splits may drift by 5 s across the session, no more","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,build,sandbag_lunges}'),
('0b69458f-1739-5194-a356-baeedae5d51d', 'cr_e3_race_density', 'main', 'sled_pull',
 '[{"exercise":"3 rounds"},{"exercise":"Row","distance_m":500},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"Sled push","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"Sled pull","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"}},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"Burpee broad jumps","reps":25},{"exercise":"Run at race pace","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,peak,sled_pull}'),
('369fe786-8848-5aea-bd6f-4c91db65e918', 'cr_e3_lactate_washout', 'main', 'wall_balls',
 '[{"exercise":"5 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Run at 4:05 min/km","distance_m":1000,"is_run":true},{"exercise":"Wall balls, unbroken","reps":30,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,peak,wall_balls}'),
('320d444b-a26e-5076-817e-4a0ca1e91eb5', 'cr_e3_high_velocity_brick', 'main', 'farmers_carry',
 '[{"exercise":"Six efforts, the station rotates between them"},{"exercise":"Run at under 3:20","distance_m":800,"is_run":true},{"exercise":"Farmers carry (round 1, 4)","distance_m":200,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}},{"exercise":"Lunges (round 2, 5)","distance_m":50,"load_by_division":{"open":"20 kg","pro":"30 kg"}},{"exercise":"SkiErg (round 3, 6)","distance_m":500}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,peak,farmers_carry}'),
('d612d12f-31ab-591e-ad07-2a98e50051fd', 'cr_e4_race_pace_ski', 'main', 'ski_erg',
 '[{"exercise":"3 rounds"},{"exercise":"Run at race pace, 4:15 min/km","distance_m":800,"is_run":true},{"exercise":"SkiErg","distance_m":250},{"exercise":"Wall balls","reps":10,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,taper,ski_erg}'),
('1d98c844-90c7-519e-a052-cd752a7d5e59', 'cr_e4_neuromuscular_sled', 'main', 'sled_push',
 '[{"exercise":"2 rounds"},{"exercise":"Run at race pace","distance_m":1000,"is_run":true},{"exercise":"Sled push at 80% — activation, not fatigue","distance_m":25,"load_by_division":{"open":"122 kg","pro":"162 kg"}}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,taper,sled_push}'),
('4982d9ca-e7e3-563f-bfc5-290cc62d6dc5', 'cr_e4_explosive_touch', 'main', 'burpee_broad_jump',
 '[{"exercise":"Four efforts, full recovery between"},{"exercise":"Run at race pace","distance_m":400,"is_run":true},{"exercise":"Burpee broad jumps, explosive","reps":5}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,elite,taper,burpee_broad_jump}'),
('d9b88256-114f-53c7-b742-798678464608', 'cr_w1_ski_carry_volume', 'main', 'ski_erg',
 '[{"exercise":"6 rounds"},{"exercise":"Zone 2 run","distance_m":1200,"is_run":true},{"exercise":"SkiErg, aerobic","distance_m":1000},{"exercise":"Heavy carry","distance_m":60,"load_by_division":{"open":"2×32 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,base,ski_erg}'),
('a678349f-53cb-5c1c-8094-e30c77a4de95', 'cr_w1_overload_sled', 'main', 'sled_push',
 '[{"exercise":"5 rounds"},{"exercise":"Run at aerobic threshold","distance_m":1000,"is_run":true},{"exercise":"Heavy overload sled push","distance_m":50,"load_by_division":{"open":"150+ kg","pro":"200+ kg"}}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,base,sled_push}'),
('9b1a6fa2-415c-5236-a524-0130f683cd83', 'cr_w1_lt1_row_squat', 'main', 'row',
 '[{"exercise":"4 rounds"},{"exercise":"Run","distance_m":1500,"is_run":true},{"exercise":"Row at LT1","distance_m":1000},{"exercise":"Back squats, heavy","reps":30}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,base,row}'),
('625db2ec-b925-5784-84d9-e8600f72408d', 'cr_w2_glycolytic_stress', 'main', 'sled_push',
 '[{"exercise":"5 rounds"},{"exercise":"Sled push at Pro weight","distance_m":50,"load_by_division":{"open":"202 kg","pro":"202 kg"}},{"exercise":"Transition — under 5 seconds"},{"exercise":"Run at 3:45-3:55 min/km","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,build,sled_push}'),
('1420db8a-26a7-5d18-9060-70f2d1bc208f', 'cr_w2_lunge_split_precision', 'main', 'sandbag_lunges',
 '[{"exercise":"4 rounds"},{"exercise":"Sandbag lunges","distance_m":100,"load_by_division":{"open":"30 kg","pro":"30 kg"}},{"exercise":"Run at 3:50 min/km — split variance under 3 s","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,build,sandbag_lunges}'),
('a8b55089-828a-55d6-b37f-17adac2fc1bb', 'cr_w2_ski_bbj_vo2', 'main', 'burpee_broad_jump',
 '[{"exercise":"5 rounds"},{"exercise":"SkiErg — under 1:40 / 500 m","distance_m":500},{"exercise":"Burpee broad jumps","reps":30},{"exercise":"Run at VO₂max pace","distance_m":1000,"is_run":true}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,build,burpee_broad_jump}'),
('2c0c9deb-e1b4-5f7e-9b9f-e105b4884f0e', 'cr_w3_roxzone_precision', 'main', null,
 '[{"exercise":"Six efforts, a different station after each — race order, race conditions"},{"exercise":"Run at sub-3:50 min/km","distance_m":1000,"is_run":true},{"exercise":"Station after each run: Ski, Sled Push, Sled Pull, Row, Lunges, Wall Balls"}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,peak}'),
('dfced421-fb61-5923-a42d-b8387899dda2', 'cr_w3_lactate_buffer', 'main', 'wall_balls',
 '[{"exercise":"4 rounds"},{"exercise":"Run at 3:40 min/km","distance_m":1000,"is_run":true},{"exercise":"Wall balls, unbroken","reps":50,"load_by_division":{"open":"6 kg","pro":"9 kg"}},{"exercise":"Farmers carry","distance_m":100,"load_by_division":{"open":"2×32 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,peak,wall_balls}'),
('48a269ed-c932-5a62-98f0-fe89d425b542', 'cr_w3_dynamic_integration', 'main', 'sled_pull',
 '[{"exercise":"Eight efforts, station rotates, rest minimised to zero"},{"exercise":"Run at 3:30 min/km","distance_m":600,"is_run":true},{"exercise":"Sled drag (rounds 1, 4, 7)","distance_m":30,"load_by_division":{"open":"103 kg","pro":"153 kg"}},{"exercise":"Burpee broad jumps (rounds 2, 5, 8)","reps":15},{"exercise":"SkiErg (rounds 3, 6)","distance_m":250}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,peak,sled_pull}'),
('964c9dbe-dfde-5f13-a898-ec1eeee00bc9', 'cr_w4_cadence_focus', 'main', 'row',
 '[{"exercise":"3 rounds"},{"exercise":"Run at race pace, 3:45 min/km — cadence and breathing","distance_m":600,"is_run":true},{"exercise":"Row","distance_m":250},{"exercise":"Wall balls","reps":10,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,taper,row}'),
('893102c6-00e1-55d1-90e1-6cf71d3ff3ec', 'cr_w4_short_sharp_stimuli', 'main', 'sled_push',
 '[{"exercise":"2 rounds"},{"exercise":"Run at race pace","distance_m":800,"is_run":true},{"exercise":"Sled push, short","distance_m":20,"load_by_division":{"open":"202 kg","pro":"202 kg"}},{"exercise":"Carry","distance_m":100,"load_by_division":{"open":"2×32 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,taper,sled_push}'),
('5407b926-4932-574f-9288-e8196a3f5791', 'cr_w4_cns_activation', 'main', 'burpee_broad_jump',
 '[{"exercise":"Three efforts, full recovery between"},{"exercise":"Run at competition tempo","distance_m":400,"is_run":true},{"exercise":"Dynamic box or broad jumps","reps":5}]'::jsonb,
 'gym', 3, '{compromised_run}', '{compromised,world_class,taper,burpee_broad_jump}')
on conflict (slug) do update set
  content = excluded.content,
  station = excluded.station,
  difficulty_tier = excluded.difficulty_tier,
  session_types = excluded.session_types,
  tags = excluded.tags;
-- <<< generated: compromised running

-- >>> generated: station work
-- ============================================================================
-- Isolated station work: 60 sessions, five levels x four phases x three.
--
-- GENERATED from src/lib/engine/stationSessions.ts — do not edit by hand.
--   WRITE_SEED=1 npx vitest run librarySeed
--
-- The ids are pinned in the catalogue, because the engine names them while
-- building a plan: session_blocks.block_id points straight at these rows.
-- ============================================================================

insert into workout_blocks (id, slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('5fa7f714-965e-5c22-bca1-2fe7a0d9143f', 'sw_b1_erg_basics', 'main', 'ski_erg',
 '[{"exercise":"4 rounds"},{"exercise":"SkiErg — hold one pace, do not chase it","distance_m":250,"rest_sec":90},{"exercise":"RowErg — legs, hips, arms, in that order","distance_m":250,"rest_sec":90}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,base,ski_erg}'),
('2ce816c1-0c6e-5726-aeeb-01147740a769', 'sw_b1_sled_mechanics', 'main', 'sled_push',
 '[{"exercise":"4 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Sled push, light — low centre of gravity, small fast steps","distance_m":20,"load_by_division":{"open":"75 kg","pro":"100 kg"}},{"exercise":"Sled pull, hand over hand — stay seated back, do not stand up","distance_m":20,"load_by_division":{"open":"50 kg","pro":"75 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,base,sled_push}'),
('ce6bd7f4-5089-5ede-b5fe-865fb600524b', 'sw_b1_squat_carry_base', 'main', 'farmers_carry',
 '[{"exercise":"3 rounds — 90 s between rounds","rest_sec":90},{"exercise":"Goblet squats — full depth, chest up","reps":12},{"exercise":"Farmers carry, light","distance_m":40,"load_by_division":{"open":"2×16 kg","pro":"2×20 kg"}},{"exercise":"Walking lunges, bodyweight","reps":10}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,base,farmers_carry}'),
('85404794-ddef-5e07-9bf0-9b269369bdd8', 'sw_b2_ski_wallball', 'main', 'wall_balls',
 '[{"exercise":"4 rounds — 1 min between rounds","rest_sec":60},{"exercise":"SkiErg","distance_m":500},{"exercise":"Wall balls, light — hip crease below the knee every rep","reps":15,"load_by_division":{"open":"4 kg","pro":"6 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,build,wall_balls}'),
('a601a2f0-78fb-5548-a380-8ddd19659ec2', 'sw_b2_emom_stations', 'main', 'sled_push',
 '[{"exercise":"4 rounds"},{"exercise":"Minute 1 — sled push, moderate","distance_m":15,"load_by_division":{"open":"100 kg","pro":"125 kg"}},{"exercise":"Minute 2 — farmers carry","distance_m":30,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}},{"exercise":"Minute 3 — burpee broad jumps","reps":8},{"exercise":"Minute 4 — rest","rest_sec":60}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,build,sled_push}'),
('fb6db75c-bf8b-5875-8144-49f825ccae35', 'sw_b2_row_lunge_ball', 'main', 'row',
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"RowErg","distance_m":500},{"exercise":"Walking lunges, light","distance_m":20},{"exercise":"Wall balls","reps":12,"load_by_division":{"open":"4 kg","pro":"6 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,build,row}'),
('e1057bc1-5369-5927-805d-f18cc2807793', 'sw_b3_circuit_a', 'main', 'sled_push',
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"SkiErg","distance_m":500},{"exercise":"Sled push at race weight","distance_m":25,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Sled pull at race weight","distance_m":25,"load_by_division":{"open":"103 kg","pro":"153 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,peak,sled_push}'),
('cdf74a54-6c23-530f-bb45-baf554289d6d', 'sw_b3_circuit_b', 'main', 'wall_balls',
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"RowErg","distance_m":500},{"exercise":"Farmers carry","distance_m":50,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}},{"exercise":"Burpee broad jumps","reps":15},{"exercise":"Wall balls","reps":25,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,peak,wall_balls}'),
('37c720b8-7516-52f7-9f44-d88df27740b4', 'sw_b3_half_sim', 'main', 'burpee_broad_jump',
 '[{"exercise":"SkiErg","distance_m":1000,"rest_sec":120},{"exercise":"Sled push at race weight","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"},"rest_sec":120},{"exercise":"Sled pull at race weight","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"},"rest_sec":120},{"exercise":"Burpee broad jumps","distance_m":80}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,peak,burpee_broad_jump}'),
('9f6fa682-f7a8-5694-ac8c-461b55bb1b6a', 'sw_b4_race_pace_touch', 'main', 'ski_erg',
 '[{"exercise":"2 rounds — 90 s between rounds","rest_sec":90},{"exercise":"SkiErg at race pace","distance_m":250},{"exercise":"Wall balls","reps":10,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,taper,ski_erg}'),
('838306bc-6d4f-5837-8760-a4e00ec28d01', 'sw_b4_sled_primer', 'main', 'sled_push',
 '[{"exercise":"3 rounds"},{"exercise":"Sled push at race weight","distance_m":12.5,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Farmers carry","distance_m":25,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}},{"exercise":"Full recovery before the next set","rest_sec":180}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,taper,sled_push}'),
('1c068c95-b901-5924-9f61-9decc3fb17fa', 'sw_b4_row_jumps', 'main', 'burpee_broad_jump',
 '[{"exercise":"2 rounds"},{"exercise":"RowErg, controlled","distance_m":250},{"exercise":"Burpee broad jumps — clean chest-to-floor, full jump","reps":5}]'::jsonb,
 'gym', 1, '{station_work}', '{station,beginner,taper,burpee_broad_jump}'),
('dac5d3ea-fa22-554a-9a0f-c6c0d63ee4d5', 'sw_i1_erg_aerobic_power', 'main', 'row',
 '[{"exercise":"5 rounds — 90 s between rounds","rest_sec":90},{"exercise":"500 m at threshold pace — alternate RowErg and SkiErg each round","distance_m":500}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,base,row}'),
('2a07f711-5eb7-56d7-8c33-b477148880ff', 'sw_i1_heavy_sled_foundations', 'main', 'sled_push',
 '[{"exercise":"5 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Sled push, +20% over race weight","distance_m":25,"load_by_division":{"open":"182 kg","pro":"242 kg"}},{"exercise":"Sled pull, heavy","distance_m":25,"load_by_division":{"open":"123 kg","pro":"183 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,base,sled_push}'),
('bbac570a-e0a1-529a-8eed-b58da57e9c4e', 'sw_i1_volume_accumulation', 'main', 'sandbag_lunges',
 '[{"exercise":"4 rounds — 90 s between rounds","rest_sec":90},{"exercise":"Sandbag lunges","distance_m":40,"load_by_division":{"open":"10 kg","pro":"20 kg"}},{"exercise":"Farmers carry","distance_m":60,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}},{"exercise":"Burpee broad jumps","reps":15}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,base,sandbag_lunges}'),
('64eb2196-979a-5bab-9ea4-b4429c2e8dc5', 'sw_i2_ski_push_wallball', 'main', 'wall_balls',
 '[{"exercise":"4 rounds — 90 s between rounds","rest_sec":90},{"exercise":"SkiErg under 2:00 / 500 m","distance_m":500},{"exercise":"Sled push at race weight","distance_m":25,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Wall balls, unbroken","reps":20,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,build,wall_balls}'),
('8e5afd3b-61a8-5e94-8fd6-3f5391ad0117', 'sw_i2_row_pull_carry', 'main', 'sled_pull',
 '[{"exercise":"4 rounds — 90 s between rounds","rest_sec":90},{"exercise":"RowErg","distance_m":500},{"exercise":"Sled pull at race weight","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"}},{"exercise":"Farmers carry","distance_m":50,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,build,sled_pull}'),
('abb01c23-f88f-5048-9853-66d80bbf369e', 'sw_i2_lactate_tolerance', 'main', 'burpee_broad_jump',
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Burpee broad jumps","reps":30},{"exercise":"Wall balls at open weight","reps":30,"load_by_division":{"open":"6 kg","pro":"6 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,build,burpee_broad_jump}'),
('2f7ecc5a-d586-5291-97e1-0c86a33cfaec', 'sw_i3_upper_pull_chain', 'main', 'sled_pull',
 '[{"exercise":"3 rounds — 150 s between rounds","rest_sec":150},{"exercise":"SkiErg","distance_m":1000},{"exercise":"Sled pull at race weight","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"}},{"exercise":"RowErg","distance_m":1000}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,peak,sled_pull}'),
('7c11346b-d362-5f7a-af2c-d2fd8cc88e74', 'sw_i3_lower_push_chain', 'main', 'sled_push',
 '[{"exercise":"3 rounds — 150 s between rounds","rest_sec":150},{"exercise":"Sled push at race weight","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Sandbag lunges","distance_m":50,"load_by_division":{"open":"20 kg","pro":"30 kg"}},{"exercise":"Wall balls","reps":50,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,peak,sled_push}'),
('d692e099-2a13-53d1-b0cf-37bf9a6529aa', 'sw_i3_station_sim', 'main', null,
 '[{"exercise":"SkiErg","distance_m":500,"rest_sec":60},{"exercise":"Sled push at race weight","distance_m":25,"load_by_division":{"open":"152 kg","pro":"202 kg"},"rest_sec":60},{"exercise":"Sled pull at race weight","distance_m":25,"load_by_division":{"open":"103 kg","pro":"153 kg"},"rest_sec":60},{"exercise":"Burpee broad jumps","distance_m":40,"rest_sec":60},{"exercise":"RowErg","distance_m":500,"rest_sec":60},{"exercise":"Farmers carry","distance_m":100,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"},"rest_sec":60},{"exercise":"Sandbag lunges","distance_m":50,"load_by_division":{"open":"20 kg","pro":"30 kg"},"rest_sec":60},{"exercise":"Wall balls","reps":50,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,peak}'),
('d4c4c3d5-f6ea-552c-a0eb-8865c4ca5208', 'sw_i4_ski_explosive_push', 'main', 'ski_erg',
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"SkiErg at race pace","distance_m":250},{"exercise":"Sled push, explosive — accelerate, do not grind","distance_m":10,"load_by_division":{"open":"152 kg","pro":"202 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,taper,ski_erg}'),
('d10405ef-0ee0-52bf-b96a-3cb6d45eb9cf', 'sw_i4_row_unbroken_balls', 'main', 'wall_balls',
 '[{"exercise":"2 rounds"},{"exercise":"RowErg","distance_m":200},{"exercise":"Wall balls, unbroken","reps":15,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,taper,wall_balls}'),
('daafa156-c974-5a6a-a7df-832b6af8d7e1', 'sw_i4_carry_jump_touch', 'main', 'farmers_carry',
 '[{"exercise":"3 rounds"},{"exercise":"Farmers carry, brisk","distance_m":20,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}},{"exercise":"Burpee broad jumps — maximum distance per jump","reps":4}]'::jsonb,
 'gym', 1, '{station_work}', '{station,intermediate,taper,farmers_carry}'),
('2bda770b-7238-5a08-a150-2dab202c5940', 'sw_a1_erg_threshold', 'main', 'ski_erg',
 '[{"exercise":"6 rounds — 1 min between rounds","rest_sec":60},{"exercise":"SkiErg, sub 1:55 / 500 m","distance_m":500}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,base,ski_erg}'),
('14cbdef0-5dbd-56d7-a1f6-f577bc3c7f1f', 'sw_a1_overload_sled_grip', 'main', 'sled_push',
 '[{"exercise":"5 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Sled push, race weight +30 kg","distance_m":25,"load_by_division":{"open":"182 kg","pro":"232 kg"}},{"exercise":"Sled pull, heavy","distance_m":25,"load_by_division":{"open":"123 kg","pro":"173 kg"}},{"exercise":"Farmers carry, heavy","distance_m":60,"load_by_division":{"open":"2×28 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,base,sled_push}'),
('b4f8299c-432c-58d1-b807-91d62ada541e', 'sw_a1_metcon_row_jumps', 'main', 'row',
 '[{"exercise":"4 rounds — 2 min between rounds","rest_sec":120},{"exercise":"RowErg","distance_m":500},{"exercise":"Burpee broad jumps — hold the distance per jump","reps":20},{"exercise":"Goblet squats, heavy","reps":20,"load_by_division":{"open":"24 kg","pro":"32 kg"}}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,base,row}'),
('703043ea-96ab-5636-8094-fd68fc631d01', 'sw_a2_push_wallball_interference', 'main', 'wall_balls',
 '[{"exercise":"4 rounds — 90 s between rounds","rest_sec":90},{"exercise":"Sled push at race weight","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Wall balls, unbroken","reps":30,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,build,wall_balls}'),
('558c80de-8e18-53eb-b20f-836e7a1506de', 'sw_a2_pull_grip_complex', 'main', 'sled_pull',
 '[{"exercise":"4 rounds — 90 s between rounds","rest_sec":90},{"exercise":"RowErg, sub 1:45 / 500 m","distance_m":500},{"exercise":"Sled pull at race weight","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"}},{"exercise":"Farmers carry","distance_m":100,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,build,sled_pull}'),
('e6627339-32a5-580f-9033-418a5b8cbbee', 'sw_a2_locomotor_stamina', 'main', 'sandbag_lunges',
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Sandbag lunges","distance_m":60,"load_by_division":{"open":"20 kg","pro":"30 kg"}},{"exercise":"Burpee broad jumps","reps":25}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,build,sandbag_lunges}'),
('7b02d46d-7ac2-512b-839a-17d9a554d63c', 'sw_a3_cardio_race_pace', 'main', 'row',
 '[{"exercise":"3 rounds — 3 min between rounds","rest_sec":180},{"exercise":"SkiErg at 3:45–3:55 / 1000 m","distance_m":1000},{"exercise":"RowErg at 3:45–3:55 / 1000 m","distance_m":1000}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,peak,row}'),
('005f27a0-c281-58f7-a9e9-f7a911c5cc3e', 'sw_a3_resistance_triad', 'main', 'sled_push',
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Sled push at race weight","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Sled pull at race weight","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"}},{"exercise":"Sandbag lunges at race weight","distance_m":100,"load_by_division":{"open":"20 kg","pro":"30 kg"}}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,peak,sled_push}'),
('9668f3bc-962b-5b22-9a00-fcc0bad6eef3', 'sw_a3_burnout_finisher', 'main', 'wall_balls',
 '[{"exercise":"4 rounds — 90 s between rounds","rest_sec":90},{"exercise":"Burpee broad jumps","reps":25},{"exercise":"Wall balls at race weight, unbroken","reps":35,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,peak,wall_balls}'),
('e95418bd-2f8c-5e88-b35e-92b273bb7450', 'sw_a4_pace_precision', 'main', 'ski_erg',
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"SkiErg at race pace","distance_m":250},{"exercise":"Sled push at race weight","distance_m":12.5,"load_by_division":{"open":"152 kg","pro":"202 kg"}}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,taper,ski_erg}'),
('18a1d02c-7250-5aee-982b-9a098a15be8e', 'sw_a4_match_speed_balls', 'main', 'wall_balls',
 '[{"exercise":"2 rounds"},{"exercise":"RowErg","distance_m":250},{"exercise":"Wall balls at match speed","reps":15,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,taper,wall_balls}'),
('74ad923b-7b68-5562-9c26-96c386136b88', 'sw_a4_jump_carry_activation', 'main', 'burpee_broad_jump',
 '[{"exercise":"3 rounds"},{"exercise":"Burpee broad jumps, explosive","reps":4},{"exercise":"Farmers carry","distance_m":20,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 2, '{station_work}', '{station,advanced,taper,burpee_broad_jump}'),
('e185bf56-34d9-5e9f-9ad0-e238917bada3', 'sw_e1_aerobic_engine', 'main', 'ski_erg',
 '[{"exercise":"SkiErg, strictly below LT1 — 10 min"},{"exercise":"RowErg, strictly below LT1 — 10 min"},{"exercise":"Echo bike or equivalent, strictly below LT1 — 10 min"},{"exercise":"SkiErg, strictly below LT1 — 10 min"}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,base,ski_erg}'),
('8d6edd34-f1a9-5967-87fb-1d74e10ecc78', 'sw_e1_heavy_resistance_overload', 'main', 'sled_push',
 '[{"exercise":"6 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Sled push, race weight +30 kg","distance_m":25,"load_by_division":{"open":"182 kg","pro":"232 kg"}},{"exercise":"Sled pull, race weight +20 kg","distance_m":25,"load_by_division":{"open":"123 kg","pro":"173 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,base,sled_push}'),
('f23b46e3-d43e-54e2-81e1-f60cc63836fd', 'sw_e1_grip_posterior_endurance', 'main', 'farmers_carry',
 '[{"exercise":"5 rounds — 90 s between rounds","rest_sec":90},{"exercise":"Farmers carry, heavy","distance_m":100,"load_by_division":{"open":"2×32 kg","pro":"2×32 kg"}},{"exercise":"Sandbag lunges","distance_m":40,"load_by_division":{"open":"30 kg","pro":"30 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,base,farmers_carry}'),
('412bb939-db65-524f-8a01-d60222fa3936', 'sw_e2_station_cluster_one', 'main', 'sled_push',
 '[{"exercise":"4 rounds — 90 s between rounds","rest_sec":90},{"exercise":"SkiErg, sub 1:48 / 500 m","distance_m":500},{"exercise":"Sled push at race weight — 25 m out, 25 m back","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Sled pull at race weight, hand over hand","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"}},{"exercise":"Sandbag lunges","distance_m":40,"load_by_division":{"open":"20 kg","pro":"30 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,build,sled_push}'),
('9d033fc0-e85e-50da-bc19-eb976fc97bc1', 'sw_e2_station_cluster_two', 'main', 'wall_balls',
 '[{"exercise":"4 rounds — 90 s between rounds","rest_sec":90},{"exercise":"RowErg, sub 1:45 / 500 m","distance_m":500},{"exercise":"Burpee broad jumps — keep one rhythm","reps":25},{"exercise":"Farmers carry","distance_m":100,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}},{"exercise":"Wall balls","reps":30,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,build,wall_balls}'),
('d7d84c15-6432-5493-ae6c-e15800412efb', 'sw_e2_lactate_sled_erg', 'main', 'sled_pull',
 '[{"exercise":"5 rounds — 2 min between rounds","rest_sec":120},{"exercise":"SkiErg, all out","distance_m":250},{"exercise":"Sled push at race pace","distance_m":25,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"RowErg, all out — straight on","distance_m":250},{"exercise":"Sled pull at race weight","distance_m":25,"load_by_division":{"open":"103 kg","pro":"153 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,build,sled_pull}'),
('caa6ac22-a8ee-5e86-a513-5295de3d2793', 'sw_e3_erg_wallball_density', 'main', 'wall_balls',
 '[{"exercise":"3 rounds — 2 min between rounds","rest_sec":120},{"exercise":"SkiErg at race pace, 3:45–3:55 / 1000 m","distance_m":1000},{"exercise":"RowErg at race pace, 3:45–3:55 / 1000 m","distance_m":1000},{"exercise":"Wall balls, unbroken","reps":40,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,peak,wall_balls}'),
('897603b6-08fe-590d-82fe-8821dadb8533', 'sw_e3_resistance_gauntlet', 'main', 'sled_pull',
 '[{"exercise":"2 rounds — 3 min between rounds","rest_sec":180},{"exercise":"Sled push at race weight","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"},"rest_sec":15},{"exercise":"Sled pull at race weight","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"},"rest_sec":15},{"exercise":"Sandbag lunges","distance_m":100,"load_by_division":{"open":"20 kg","pro":"30 kg"},"rest_sec":15},{"exercise":"Farmers carry","distance_m":200,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,peak,sled_pull}'),
('4a4327b5-a728-55c5-8224-9cde919a61f2', 'sw_e3_burpee_wallball_climax', 'main', 'burpee_broad_jump',
 '[{"exercise":"3 rounds — 3 min between rounds","rest_sec":180},{"exercise":"Burpee broad jumps","distance_m":80},{"exercise":"Wall balls at race weight, unbroken","reps":50,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,peak,burpee_broad_jump}'),
('fe6d57ff-8dce-5e7c-a62e-2544042df695', 'sw_e4_sharpening_ski_push', 'main', 'ski_erg',
 '[{"exercise":"3 rounds — 90 s between rounds","rest_sec":90},{"exercise":"SkiErg at race pace","distance_m":250},{"exercise":"Sled push at race weight","distance_m":12.5,"load_by_division":{"open":"152 kg","pro":"202 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,taper,ski_erg}'),
('4b251fb0-8782-5951-9b83-e15159a65f28', 'sw_e4_breathing_rhythm', 'main', 'wall_balls',
 '[{"exercise":"2 rounds"},{"exercise":"RowErg, smooth","distance_m":250},{"exercise":"Wall balls, unbroken — breathe on the catch","reps":20,"load_by_division":{"open":"6 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,taper,wall_balls}'),
('48ee54ea-2c37-5b57-9cfa-54351075b733', 'sw_e4_explosive_activation', 'main', 'burpee_broad_jump',
 '[{"exercise":"4 rounds"},{"exercise":"Broad jumps, explosive — no burpee, full recovery","reps":3},{"exercise":"Farmers walk, fast","distance_m":20,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,elite,taper,burpee_broad_jump}'),
('4fa121e2-9fd0-516e-bec3-8e3ba173a4ba', 'sw_w1_erg_threshold_volume', 'main', 'ski_erg',
 '[{"exercise":"8 rounds — 45 s between rounds","rest_sec":45},{"exercise":"SkiErg, sub 1:42 / 500 m — active rest between","distance_m":500}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,base,ski_erg}'),
('f98452d2-101b-5fa1-ad7f-ca3e34bc4dfa', 'sw_w1_extreme_sled_overload', 'main', 'sled_push',
 '[{"exercise":"6 rounds — 150 s between rounds","rest_sec":150},{"exercise":"Sled push, at or above pro race weight","distance_m":20,"load_by_division":{"open":"202 kg","pro":"252 kg"}},{"exercise":"Heavy rope pull — maximum tension, hand over hand","distance_m":20,"load_by_division":{"open":"133 kg","pro":"183 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,base,sled_push}'),
('46579852-bf22-5af7-a44d-7c1f5792fc6d', 'sw_w1_fatigue_buffer', 'main', 'sandbag_lunges',
 '[{"exercise":"5 rounds — 90 s between rounds","rest_sec":90},{"exercise":"Sandbag lunges","distance_m":60,"load_by_division":{"open":"30 kg","pro":"30 kg"}},{"exercise":"Farmers carry, heavy","distance_m":100,"load_by_division":{"open":"2×36 kg","pro":"2×36 kg"}},{"exercise":"Weighted squats","reps":30,"load_by_division":{"open":"32 kg","pro":"40 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,base,sandbag_lunges}'),
('33cf657f-6d81-56da-bd16-430018ffcfc1', 'sw_w2_maximal_split_resistance', 'main', 'sled_push',
 '[{"exercise":"5 rounds — 1 min between rounds","rest_sec":60},{"exercise":"Sled push at pro weight, sub 1:15","distance_m":50,"load_by_division":{"open":"202 kg","pro":"202 kg"}},{"exercise":"Sled pull, sub 1:20","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"}},{"exercise":"Wall balls, unbroken","reps":30,"load_by_division":{"open":"9 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,build,sled_push}'),
('824deed9-d862-5081-90da-4282aad39511', 'sw_w2_ergometer_acidosis', 'main', 'sled_pull',
 '[{"exercise":"4 rounds — 2 min between rounds","rest_sec":120},{"exercise":"SkiErg, sub 1:38 / 500 m","distance_m":750},{"exercise":"Sled pull at race weight","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"}},{"exercise":"RowErg, sub 1:36 / 500 m","distance_m":750}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,build,sled_pull}'),
('8ba7a6ad-e279-55b6-80d3-4b2cb52e12a5', 'sw_w2_high_velocity_locomotion', 'main', 'burpee_broad_jump',
 '[{"exercise":"4 rounds — 2 min between rounds","rest_sec":120},{"exercise":"Burpee broad jumps, under 2:40","distance_m":80},{"exercise":"Sandbag lunges, under 3:15","distance_m":100,"load_by_division":{"open":"20 kg","pro":"30 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,build,burpee_broad_jump}'),
('1f6021ff-3f44-5f56-b488-5580fed7ceec', 'sw_w3_erg_race_simulation', 'main', 'wall_balls',
 '[{"exercise":"2 rounds — 2 min between rounds","rest_sec":120},{"exercise":"SkiErg at race pace, sub 3:35 / 1000 m","distance_m":1000},{"exercise":"RowErg at race pace, sub 3:35 / 1000 m","distance_m":1000},{"exercise":"Wall balls, unbroken","reps":50,"load_by_division":{"open":"9 kg","pro":"9 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,peak,wall_balls}'),
('4c763652-1f81-5fe2-a035-f76bd6d660b9', 'sw_w3_heavy_station_lockout', 'main', 'sled_push',
 '[{"exercise":"Sled push at race weight","distance_m":50,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Sled pull at race weight — no rest","distance_m":50,"load_by_division":{"open":"103 kg","pro":"153 kg"}},{"exercise":"Farmers carry — no rest","distance_m":200,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}},{"exercise":"Sandbag lunges — no rest","distance_m":100,"load_by_division":{"open":"20 kg","pro":"30 kg"}}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,peak,sled_push}'),
('8e0faff7-8dd3-5603-ad90-dbdee1b65c4a', 'sw_w3_metabolic_capacity_cap', 'main', 'wall_balls',
 '[{"exercise":"Wall balls, unbroken, for time","reps":100,"load_by_division":{"open":"9 kg","pro":"9 kg"},"rest_sec":180},{"exercise":"Burpee broad jumps, all out","distance_m":80}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,peak,wall_balls}'),
('744e23f3-a158-5593-bae2-5128843f50b8', 'sw_w4_ski_push_tune', 'main', 'ski_erg',
 '[{"exercise":"2 rounds"},{"exercise":"SkiErg at race pace","distance_m":300},{"exercise":"Sled push at race weight","distance_m":12.5,"load_by_division":{"open":"152 kg","pro":"202 kg"}},{"exercise":"Wall balls","reps":15,"load_by_division":{"open":"9 kg","pro":"9 kg"},"rest_sec":240}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,taper,ski_erg}'),
('22961c9e-e587-53da-8eea-f7031d1de470', 'sw_w4_row_pull_tune', 'main', 'sled_pull',
 '[{"exercise":"2 rounds"},{"exercise":"RowErg at race pace","distance_m":300},{"exercise":"Sled pull at race weight","distance_m":12.5,"load_by_division":{"open":"103 kg","pro":"153 kg"}},{"exercise":"Burpee broad jumps","reps":5}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,taper,sled_pull}'),
('ba40af17-2d3d-555c-9311-170139748a5b', 'sw_w4_reactivity_drills', 'main', 'farmers_carry',
 '[{"exercise":"3 rounds"},{"exercise":"Farmers carry at high tempo","distance_m":20,"load_by_division":{"open":"2×24 kg","pro":"2×32 kg"}},{"exercise":"Reactivity drills — pogo hops, short contacts, quick feet","reps":20}]'::jsonb,
 'gym', 3, '{station_work}', '{station,world_class,taper,farmers_carry}')
on conflict (slug) do update set
  content = excluded.content,
  station = excluded.station,
  difficulty_tier = excluded.difficulty_tier,
  session_types = excluded.session_types,
  tags = excluded.tags;
-- <<< generated: station work

-- >>> generated: interval running
-- ============================================================================
-- Threshold and VO2max intervals: 86 sessions across five levels and four phases.
--
-- GENERATED from src/lib/engine/intervalSessions.ts — do not edit by hand.
--   WRITE_SEED=1 npx vitest run librarySeed
--
-- The ids are pinned in the catalogue, because the engine names them while
-- building a plan: session_blocks.block_id points straight at these rows.
-- ============================================================================

insert into workout_blocks (id, slug, block_type, station, content, equipment_variant, difficulty_tier, session_types, tags) values
('50e38da6-c91c-55f2-a409-7407ffe60520', 'ri_b1_lt1_blocks', 'main', null,
 '[{"exercise":"6 min at LT1 / early Zone 3","is_run":true,"sets":3,"rest_sec":120}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,base}'),
('497c185d-4fae-521f-89b0-726fc68123b9', 'ri_b1_controlled_tempo', 'main', null,
 '[{"exercise":"3 min at controlled tempo, RPE 7","is_run":true,"sets":5,"rest_sec":90}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,base}'),
('9d9f536f-3de5-51c4-b607-975727b64dd2', 'ri_b1_progression_run', 'main', null,
 '[{"exercise":"10 min building from easy to steady","is_run":true},{"exercise":"5 min at threshold, RPE 7–8","is_run":true}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,base}'),
('6adf727b-11ae-5e33-84f3-bafd773ddfdf', 'ri_b1_aerobic_400s', 'main', null,
 '[{"exercise":"400 m, aerobic and brisk","is_run":true,"sets":8,"distance_m":400,"rest_sec":60}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,base}'),
('799f0786-922b-563c-bdc9-44455d962b16', 'ri_b2_lt2_cruise', 'main', null,
 '[{"exercise":"1000 m at 10 k race pace, RPE 8","is_run":true,"sets":4,"distance_m":1000,"rest_sec":90}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,build}'),
('66db52fe-378e-5632-a472-4bef9c4d0dd2', 'ri_b2_vo2_short', 'main', null,
 '[{"exercise":"2 min at 95–100% HRmax, RPE 9","is_run":true,"sets":6,"rest_sec":120}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,build}'),
('902a1b95-6562-512b-8291-0bce3fa10a1a', 'ri_b2_threshold_1500s', 'main', null,
 '[{"exercise":"1500 m at threshold pace","is_run":true,"sets":3,"distance_m":1500,"rest_sec":120}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,build}'),
('7a19da05-8f96-5a73-a055-f6fe1ed56883', 'ri_b2_pyramid', 'main', null,
 '[{"exercise":"400 m at 5 k pace","is_run":true,"distance_m":400,"rest_sec":60},{"exercise":"800 m at 5 k pace","is_run":true,"distance_m":800,"rest_sec":120},{"exercise":"1200 m at 5 k pace","is_run":true,"distance_m":1200,"rest_sec":180},{"exercise":"800 m at 5 k pace","is_run":true,"distance_m":800,"rest_sec":120},{"exercise":"400 m at 5 k pace","is_run":true,"distance_m":400}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,build}'),
('9f7288b5-35cb-5916-bfef-dd963fce6ced', 'ri_b3_race_pace_1000s', 'main', null,
 '[{"exercise":"1000 m at target race running pace, RPE 7–8","is_run":true,"sets":5,"distance_m":1000,"rest_sec":90}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,peak}'),
('41ea9551-8806-59d5-8851-f37606819129', 'ri_b3_vo2_threes', 'main', null,
 '[{"exercise":"3 min at VO2max intensity","is_run":true,"sets":4,"rest_sec":90}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,peak}'),
('4ca0a167-380c-5a67-bbbd-a482cee70a7b', 'ri_b3_lt2_doubles', 'main', null,
 '[{"exercise":"2000 m at LT2 pace","is_run":true,"sets":2,"distance_m":2000,"rest_sec":150}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,peak}'),
('57974083-6a41-585b-814a-4fd15425ed72', 'ri_b3_over_race_pace_500s', 'main', null,
 '[{"exercise":"500 m faster than Hyrox race pace","is_run":true,"sets":8,"distance_m":500,"rest_sec":60}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,peak}'),
('8297c1a5-86a0-5f9f-a4b6-7f352c5ad619', 'ri_b4_race_pace_800s', 'main', null,
 '[{"exercise":"800 m at race pace","is_run":true,"sets":3,"distance_m":800,"rest_sec":120}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,taper}'),
('2a616402-8995-5edc-8809-3e44dcd3b6ed', 'ri_b4_sharpening_400s', 'main', null,
 '[{"exercise":"400 m at 5 k pace","is_run":true,"sets":4,"distance_m":400,"rest_sec":90}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,taper}'),
('aaab7dd5-0c32-5171-8478-cabbf4fc8321', 'ri_b4_rhythm_kilometres', 'main', null,
 '[{"exercise":"1000 m at race pace — rhythm and ease, shoulders down","is_run":true,"sets":2,"distance_m":1000,"rest_sec":180}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,taper}'),
('ce552df9-70c2-5fbf-8611-78d016e8aa10', 'ri_b4_strides_200s', 'main', null,
 '[{"exercise":"200 m brisk, relaxed and fast","is_run":true,"sets":5,"distance_m":200,"rest_sec":60}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,beginner,taper}'),
('e821ad47-66d3-5567-aec5-e812edb5c48f', 'ri_i1_lt2_eights', 'main', null,
 '[{"exercise":"8 min at LT2","is_run":true,"sets":3,"rest_sec":120}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,base}'),
('75265ce7-f5d4-52a5-be84-30bbfdd2699b', 'ri_i1_tempo_twenty', 'main', null,
 '[{"exercise":"20 min continuous at threshold, RPE 7–8","is_run":true}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,base}'),
('73bccf8c-c91e-5ebc-b7a0-7a0ab0bd7384', 'ri_i1_tenk_800s', 'main', null,
 '[{"exercise":"800 m at 10 k pace","is_run":true,"sets":6,"distance_m":800,"rest_sec":75}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,base}'),
('766951b8-4cc6-5d97-a018-f2e7b34d7975', 'ri_i1_minute_alternations', 'main', null,
 '[{"exercise":"10 rounds"},{"exercise":"1 min fast","is_run":true},{"exercise":"1 min easy — keep running","is_run":true}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,base}'),
('c2ae3c70-7c4d-52a5-af9d-5a20813e4aaf', 'ri_i2_classic_vo2', 'main', null,
 '[{"exercise":"3 min at 95–100% HRmax, 3 k–5 k pace","is_run":true,"sets":5,"rest_sec":120}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,build}'),
('3ceec6b8-2f24-5282-ad95-fcf9428b890a', 'ri_i2_lt2_kilometres', 'main', null,
 '[{"exercise":"1000 m at 10 k pace","is_run":true,"sets":5,"distance_m":1000,"rest_sec":75}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,build}'),
('7d6d6247-075d-5f9c-a073-d7d22a687fdd', 'ri_i2_threshold_1500s', 'main', null,
 '[{"exercise":"1500 m at threshold pace","is_run":true,"sets":4,"distance_m":1500,"rest_sec":90}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,build}'),
('e8265db1-b732-56c6-b108-0723ab016846', 'ri_i2_vo2_600s', 'main', null,
 '[{"exercise":"600 m at VO2max pace","is_run":true,"sets":8,"distance_m":600,"rest_sec":90}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,build}'),
('d8954bc0-edc3-5d39-a712-19540881f392', 'ri_i3_race_pace_density', 'main', null,
 '[{"exercise":"1000 m at Hyrox race pace","is_run":true,"sets":6,"distance_m":1000,"rest_sec":60}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,peak}'),
('04bf4d09-b143-5ebb-9288-ccf00a15342d', 'ri_i3_threshold_2000s', 'main', null,
 '[{"exercise":"2000 m at threshold pace","is_run":true,"sets":3,"distance_m":2000,"rest_sec":120}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,peak}'),
('18c03bb6-6b9e-5f7a-94b2-aa23d300c931', 'ri_i3_threek_400s', 'main', null,
 '[{"exercise":"400 m at 3 k pace","is_run":true,"sets":10,"distance_m":400,"rest_sec":60}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,peak}'),
('6e8ab61b-6f94-5235-a75a-158f0cf2a53e', 'ri_i3_negative_split_1200s', 'main', null,
 '[{"exercise":"4 rounds — 2 min between rounds","rest_sec":120},{"exercise":"800 m at race pace","is_run":true,"distance_m":800},{"exercise":"400 m at 5 k pace — straight on, no break","is_run":true,"distance_m":400}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,peak}'),
('b2f868ff-1382-5ed1-a208-eed43f740a42', 'ri_i4_race_pace_kilometres', 'main', null,
 '[{"exercise":"1000 m at race pace","is_run":true,"sets":3,"distance_m":1000,"rest_sec":120}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,taper}'),
('6e132174-dbc9-5088-be76-e177adf9fd0f', 'ri_i4_over_pace_500s', 'main', null,
 '[{"exercise":"500 m slightly faster than race pace","is_run":true,"sets":4,"distance_m":500,"rest_sec":90}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,taper}'),
('0895eba0-86c1-5e99-9ff4-2271b8813f0a', 'ri_i4_dynamic_300s', 'main', null,
 '[{"exercise":"300 m with a dynamic acceleration through the middle","is_run":true,"sets":5,"distance_m":300,"rest_sec":120}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,taper}'),
('949340c7-1c92-59a2-9d64-05b661ec797a', 'ri_i4_race_pace_strides', 'main', null,
 '[{"exercise":"800 m at race pace","is_run":true,"sets":2,"distance_m":800,"rest_sec":150},{"exercise":"100 m stride, relaxed and fast","is_run":true,"sets":4,"distance_m":100,"rest_sec":60}]'::jsonb,
 'gym', 1, '{run_intervals}', '{intervals,intermediate,taper}'),
('422f5075-bcb9-5684-b6ea-c2705a00349f', 'ri_a1_lt2_volume', 'main', null,
 '[{"exercise":"8 min at LT2","is_run":true,"sets":4,"rest_sec":90}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,base}'),
('36b26aaa-237c-5dc4-a74b-b965a62687ff', 'ri_a1_continuous_threshold', 'main', null,
 '[{"exercise":"25 min continuous at LT2","is_run":true}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,base}'),
('1ccc2621-f493-5788-aa3a-0256b0b5343b', 'ri_a1_tenk_1500s', 'main', null,
 '[{"exercise":"1500 m at 10 k pace","is_run":true,"sets":5,"distance_m":1500,"rest_sec":75}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,base}'),
('fc339a7d-4665-5f99-8192-f787fb4b535f', 'ri_a1_fivek_400s', 'main', null,
 '[{"exercise":"400 m at 5 k pace","is_run":true,"sets":12,"distance_m":400,"rest_sec":45}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,base}'),
('7634f911-e898-50be-8f54-1a3ba04c0c7a', 'ri_a2_vo2_density', 'main', null,
 '[{"exercise":"3 min at 95–100% HRmax","is_run":true,"sets":6,"rest_sec":90}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,build}'),
('f394df47-29bf-50a9-b3c5-77ff198d0464', 'ri_a2_even_kilometres', 'main', null,
 '[{"exercise":"1000 m at 5 k–10 k pace — hold split variance under 3 s","is_run":true,"sets":6,"distance_m":1000,"rest_sec":60}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,build}'),
('0e31ce35-e299-51e6-81f2-7e4954860671', 'ri_a2_lactate_shuttle', 'main', null,
 '[{"exercise":"4 rounds — 2 min between rounds","rest_sec":120},{"exercise":"1200 m at LT2","is_run":true,"distance_m":1200},{"exercise":"400 m at 3 k pace — straight on, no break","is_run":true,"distance_m":400}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,build}'),
('95a00750-1ee3-5ca6-82a9-0ab3aec19dd6', 'ri_a2_vo2_800s', 'main', null,
 '[{"exercise":"800 m at VO2max intensity","is_run":true,"sets":8,"distance_m":800,"rest_sec":75}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,build}'),
('324b65fd-f6cd-5e49-b7ad-91399584c5ee', 'ri_a3_race_pace_sevens', 'main', null,
 '[{"exercise":"1000 m at target race pace, 4:45–5:00 / km","is_run":true,"sets":7,"distance_m":1000,"rest_sec":60}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,peak}'),
('794badc4-d585-5fc0-a045-3d076853071d', 'ri_a3_threshold_2500s', 'main', null,
 '[{"exercise":"2500 m at threshold pace","is_run":true,"sets":3,"distance_m":2500,"rest_sec":120}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,peak}'),
('430bb3bf-9699-5582-ab31-dd9de980acda', 'ri_a3_threek_dozen', 'main', null,
 '[{"exercise":"400 m at 3 k pace","is_run":true,"sets":12,"distance_m":400,"rest_sec":45}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,peak}'),
('f235115a-7d47-5cd4-8f15-e7cc41157fd4', 'ri_a3_kick_1200s', 'main', null,
 '[{"exercise":"5 rounds — 90 s between rounds","rest_sec":90},{"exercise":"800 m at race pace","is_run":true,"distance_m":800},{"exercise":"400 m kick — faster, straight on","is_run":true,"distance_m":400}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,peak}'),
('05078d1f-c23c-591b-8e79-8e6e52579778', 'ri_a4_race_pace_800s', 'main', null,
 '[{"exercise":"800 m at race pace","is_run":true,"sets":4,"distance_m":800,"rest_sec":90}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,taper}'),
('3ddfdf73-2037-5520-9474-ea4f7ad34ec4', 'ri_a4_race_pace_kilometres', 'main', null,
 '[{"exercise":"1000 m at race pace","is_run":true,"sets":3,"distance_m":1000,"rest_sec":120}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,taper}'),
('613b113f-5e63-5aa8-9681-80be589e3150', 'ri_a4_activation_300s', 'main', null,
 '[{"exercise":"300 m at 3 k pace","is_run":true,"sets":6,"distance_m":300,"rest_sec":60}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,taper}'),
('73971e83-03d7-5e62-8018-1b66883474f0', 'ri_a4_race_pace_strides', 'main', null,
 '[{"exercise":"600 m at race pace","is_run":true,"sets":2,"distance_m":600,"rest_sec":150},{"exercise":"Dynamic stride — build to fast, stay relaxed","is_run":true,"sets":4,"distance_m":100,"rest_sec":60}]'::jsonb,
 'gym', 2, '{run_intervals}', '{intervals,advanced,taper}'),
('310a7dd8-36ce-5347-9bbc-a63832498a54', 'ri_e1_lt2_2000s', 'main', null,
 '[{"exercise":"2000 m at LT2 pace","is_run":true,"sets":5,"distance_m":2000,"rest_sec":90}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,base}'),
('1ec824a4-5374-58ac-be74-fdb037730c55', 'ri_e1_tempo_thirty', 'main', null,
 '[{"exercise":"30 min continuous at the anaerobic threshold","is_run":true}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,base}'),
('6802ff95-7591-552b-a0b3-d650707dd3db', 'ri_e1_tenk_1600s', 'main', null,
 '[{"exercise":"1600 m at 10 k pace","is_run":true,"sets":6,"distance_m":1600,"rest_sec":60}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,base}'),
('2c6d8e30-e347-5a9a-8222-06b5c093d780', 'ri_e1_fifteen_400s', 'main', null,
 '[{"exercise":"400 m at 5 k pace","is_run":true,"sets":15,"distance_m":400,"rest_sec":40}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,base}'),
('d3289d90-b202-5699-b297-b911145237de', 'ri_e1_lt2_tens', 'main', null,
 '[{"exercise":"10 min at LT2","is_run":true,"sets":3,"rest_sec":120}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,base}'),
('e07b63bc-d802-55b1-8e99-aa676bcf333a', 'ri_e2_norwegian_sixes', 'main', null,
 '[{"exercise":"6 min at the top of the threshold","is_run":true,"sets":5,"rest_sec":60}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,build}'),
('3aff06bd-ae40-54d3-aa74-8e8dc461896a', 'ri_e2_vo2_peak_kilometres', 'main', null,
 '[{"exercise":"1000 m at 3 k–5 k pace, 3:20–3:30 / km","is_run":true,"sets":6,"distance_m":1000,"rest_sec":90}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,build}'),
('8b560283-256c-53af-8fc6-2c87b13fc96c', 'ri_e2_alternating_threshold', 'main', null,
 '[{"exercise":"4 rounds"},{"exercise":"1000 m at 10 k pace","is_run":true,"distance_m":1000},{"exercise":"1000 m at marathon pace — active recovery, keep running","is_run":true,"distance_m":1000}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,build}'),
('4518e51f-d84b-5602-aa3d-fc4190f1aace', 'ri_e2_vo2_800s', 'main', null,
 '[{"exercise":"800 m at VO2max pace","is_run":true,"sets":8,"distance_m":800,"rest_sec":60}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,build}'),
('fce0ca6e-cfd0-56ce-8d2b-5f058e2a9633', 'ri_e2_allout_500s', 'main', null,
 '[{"exercise":"500 m all out at VO2max","is_run":true,"sets":10,"distance_m":500,"rest_sec":60}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,build}'),
('d2444c30-c1cf-57fa-a56d-831184b2abd5', 'ri_e3_eight_at_race_pace', 'main', null,
 '[{"exercise":"1000 m at exact Hyrox race pace, 4:15–4:30 / km","is_run":true,"sets":8,"distance_m":1000,"rest_sec":45}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,peak}'),
('50616117-23af-53df-ab10-6b79bc3d0677', 'ri_e3_negative_2000s', 'main', null,
 '[{"exercise":"4 rounds — 90 s between rounds","rest_sec":90},{"exercise":"1600 m at race pace","is_run":true,"distance_m":1600},{"exercise":"400 m faster — negative split, no break","is_run":true,"distance_m":400}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,peak}'),
('c746fe41-87ac-56b6-9c40-b0d036bec401', 'ri_e3_sixteen_400s', 'main', null,
 '[{"exercise":"400 m at 3 k pace","is_run":true,"sets":16,"distance_m":400,"rest_sec":40}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,peak}'),
('68a79d52-3e5d-5257-b95b-f5e939a2c13e', 'ri_e3_over_pace_1200s', 'main', null,
 '[{"exercise":"1200 m slightly faster than race pace","is_run":true,"sets":6,"distance_m":1200,"rest_sec":60}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,peak}'),
('ad13dad9-1302-5832-bd50-d9beb8c9f0f3', 'ri_e3_threshold_3000s', 'main', null,
 '[{"exercise":"3000 m at threshold pace","is_run":true,"sets":3,"distance_m":3000,"rest_sec":120}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,peak}'),
('3eed8f4d-b297-5a55-99cf-61f4768e7586', 'ri_e4_race_pace_kilometres', 'main', null,
 '[{"exercise":"1000 m at race pace","is_run":true,"sets":4,"distance_m":1000,"rest_sec":90}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,taper}'),
('464bb5b9-4c5e-5ff2-855b-fb65de4ec385', 'ri_e4_threek_400s', 'main', null,
 '[{"exercise":"400 m at 3 k pace","is_run":true,"sets":5,"distance_m":400,"rest_sec":75}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,taper}'),
('15f54eeb-fd82-56c0-9700-30fe61edc500', 'ri_e4_full_recovery_1200s', 'main', null,
 '[{"exercise":"1200 m at race pace — full recovery between","is_run":true,"sets":2,"distance_m":1200,"rest_sec":300}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,taper}'),
('dbdf6bf2-7e31-57c1-ae13-eb2429bd3941', 'ri_e4_cns_sprints', 'main', null,
 '[{"exercise":"200 m activation sprint — walk back","is_run":true,"sets":6,"distance_m":200,"rest_sec":120}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,elite,taper}'),
('555c08ee-652f-5e5c-857c-bd7c62e8e37c', 'ri_w1_lt2_2000s', 'main', null,
 '[{"exercise":"2000 m at LT2, sub 3:30 / km","is_run":true,"sets":6,"distance_m":2000,"rest_sec":60}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,base}'),
('34ca8b4c-e0da-58dc-9898-a79dc6f35be9', 'ri_w1_tempo_thirtyfive', 'main', null,
 '[{"exercise":"35 min continuous, strictly at the anaerobic threshold","is_run":true}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,base}'),
('829f6f8b-62c1-55a2-af7d-9d1c0786c277', 'ri_w1_tenk_1500s', 'main', null,
 '[{"exercise":"1500 m at 10 k pace","is_run":true,"sets":8,"distance_m":1500,"rest_sec":45}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,base}'),
('a77396c3-89f2-5998-ac81-201fe212c835', 'ri_w1_twenty_400s', 'main', null,
 '[{"exercise":"400 m at 5 k pace","is_run":true,"sets":20,"distance_m":400,"rest_sec":30}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,base}'),
('0db3eb55-ffe5-52c1-a997-9503234907fb', 'ri_w1_threshold_blocks', 'main', null,
 '[{"exercise":"10 min at threshold","is_run":true,"sets":4,"rest_sec":90}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,base}'),
('ee3701a6-999c-594e-9d87-9be19db6085d', 'ri_w2_threek_kilometres', 'main', null,
 '[{"exercise":"1000 m at 3 k pace, sub 3:15 / km","is_run":true,"sets":7,"distance_m":1000,"rest_sec":75}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,build}'),
('cc6670a1-9e36-54ca-86df-4a0990a3cfec', 'ri_w2_double_threshold', 'main', null,
 '[{"exercise":"1200 m at LT2","is_run":true,"sets":6,"distance_m":1200,"rest_sec":45}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,build}'),
('8b6c3b51-6666-5ca9-8223-4f6fcec5ef1b', 'ri_w2_lactate_washout', 'main', null,
 '[{"exercise":"5 rounds"},{"exercise":"1000 m at 5 k pace","is_run":true,"distance_m":1000},{"exercise":"1000 m at LT1 — clear it while still running","is_run":true,"distance_m":1000}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,build}'),
('25824129-246f-5555-8c84-0b28e1fe4ed3', 'ri_w2_ten_800s', 'main', null,
 '[{"exercise":"800 m at VO2max pace","is_run":true,"sets":10,"distance_m":800,"rest_sec":50}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,build}'),
('7bd7428d-5628-511c-bb28-0ba194688fb2', 'ri_w2_twelve_600s', 'main', null,
 '[{"exercise":"600 m at 3 k pace","is_run":true,"sets":12,"distance_m":600,"rest_sec":60}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,build}'),
('8ce47eb9-1b95-5ff3-aea7-82559f51b6ea', 'ri_w3_precision_kilometres', 'main', null,
 '[{"exercise":"1000 m at race pace, 3:45–3:55 / km — split variance 1–2 s, no more","is_run":true,"sets":8,"distance_m":1000,"rest_sec":30}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,peak}'),
('ef3d1957-11e1-5646-b1f6-52e5515b1b45', 'ri_w3_lt2_2500s', 'main', null,
 '[{"exercise":"2500 m at LT2 pace","is_run":true,"sets":4,"distance_m":2500,"rest_sec":75}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,peak}'),
('f5a12fed-5acc-5a5c-b1ba-5c4c713f5b5d', 'ri_w3_twenty_400s', 'main', null,
 '[{"exercise":"400 m at 3 k pace","is_run":true,"sets":20,"distance_m":400,"rest_sec":30}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,peak}'),
('6cfd3a3b-f355-55ea-87a4-4ccabd799f85', 'ri_w3_progressive_1500s', 'main', null,
 '[{"exercise":"6 rounds — 1 min between rounds","rest_sec":60},{"exercise":"1000 m at race pace","is_run":true,"distance_m":1000},{"exercise":"500 m all out — straight on","is_run":true,"distance_m":500}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,peak}'),
('1dea9e19-3dc5-5955-8fad-0a394f34d03d', 'ri_w3_ten_threshold_kilometres', 'main', null,
 '[{"exercise":"1000 m at threshold pace","is_run":true,"sets":10,"distance_m":1000,"rest_sec":45}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,peak}'),
('f5a00925-6b50-53c0-976c-b6faabef1b0b', 'ri_w4_race_pace_800s', 'main', null,
 '[{"exercise":"800 m at race pace","is_run":true,"sets":4,"distance_m":800,"rest_sec":90}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,taper}'),
('893f3cb4-7526-5246-8a2f-f3c2e83353b8', 'ri_w4_race_pace_kilometres', 'main', null,
 '[{"exercise":"1000 m at race pace","is_run":true,"sets":3,"distance_m":1000,"rest_sec":120}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,taper}'),
('6361febe-748b-51af-b1ce-843293307e77', 'ri_w4_fast_300s', 'main', null,
 '[{"exercise":"300 m fast — walk back","is_run":true,"sets":6,"distance_m":300,"rest_sec":90}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,taper}'),
('0cdf0adf-746d-5e9d-bc37-e86852183e1f', 'ri_w4_explosive_finish', 'main', null,
 '[{"exercise":"500 m at race pace","is_run":true,"sets":2,"distance_m":500,"rest_sec":180},{"exercise":"Explosive acceleration run — build hard, stay tall","is_run":true,"sets":4,"distance_m":120,"rest_sec":120}]'::jsonb,
 'gym', 3, '{run_intervals}', '{intervals,world_class,taper}')
on conflict (slug) do update set
  content = excluded.content,
  station = excluded.station,
  difficulty_tier = excluded.difficulty_tier,
  session_types = excluded.session_types,
  tags = excluded.tags;
-- <<< generated: interval running
