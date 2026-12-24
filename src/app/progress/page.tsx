import { AppHeader } from "@/components/AppHeader";
import { redirect } from "next/navigation";
import { currentUserId, supabaseServer } from "@/lib/supabase/server";
import {
  analyseRaces,
  computeLoadState,
  goalCheck,
  type AthleteProfile,
  type AthleteState,
  type LoadEntry,
  type RaceResult,
  unplannedRunLoad,
} from "@/lib/engine";
import { garminLoadContext } from "@/lib/garminLoad";
import Link from "next/link";
import { EstimateCard } from "@/components/EstimateCard";
import { fmtClock } from "@/lib/format";
import { BarChart, LineChart, type Pt } from "@/components/charts";
import { RaceReadiness } from "@/components/RaceReadiness";
import { ImportedHistory, type ImportedWorkout } from "@/components/ImportedHistory";

export const dynamic = "force-dynamic";

// Phase C1: progress visualization. Every series here already existed in the
// DB (session_logs, plan_adjustments, benchmark_results, athlete_state) — the
// ACWR curve is recomputed day-by-day with the same pure engine function the
// adaptive layer uses, so chart and engine can never disagree.
export default async function ProgressPage() {
  const supabase = await supabaseServer();
  const userId = await currentUserId(supabase);
  if (!userId) redirect("/onboarding");

  // Profile and plan in one round: the plan is reached through the profile's
  // owner, so it need not wait for the profile id.
  const [{ data: profile }, { data: plan }] = await Promise.all([
    supabase
      .from("athlete_profiles")
      // "*" rather than naming target_time_sec: a database without migration
      // 0029 must still open this page.
      .select("*")
      .eq("user_id", userId)
      .single(),
    supabase
      .from("plans")
      .select("id, total_weeks, athlete_profiles!inner(user_id)")
      .eq("athlete_profiles.user_id", userId)
      .in("status", ["active", "paused", "rehab"])
      .order("generated_at", { ascending: false })
      .limit(1)
      .maybeSingle(),
  ]);
  if (!profile) redirect("/onboarding");

  const [{ data: state }, { data: weeks }, { data: logs }, { data: prognosisRows }, { data: benchDefs }, { data: benchResults }, { data: raceRows }, { data: importedRows }] =
    await Promise.all([
      supabase.from("athlete_state").select("*").eq("profile_id", profile.id).maybeSingle(),
      plan
        ? supabase
            .from("plan_weeks")
            .select("id, week_number, target_sessions, status")
            .eq("plan_id", plan.id)
            .order("week_number")
        : Promise.resolve({ data: [] as any[] }),
      plan
        ? supabase
            .from("session_logs")
            .select("completed_at, rpe_actual, duration_actual_min, sessions!inner(plan_id, week_id, intensity_rpe_target, status)")
            .eq("sessions.plan_id", plan.id)
            .order("completed_at", { ascending: true })
        : Promise.resolve({ data: [] as any[] }),
      plan
        ? supabase
            .from("plan_adjustments")
            .select("created_at, action_taken")
            .eq("plan_id", plan.id)
            .filter("action_taken->>type", "eq", "prognosis")
            .order("created_at", { ascending: true })
        : Promise.resolve({ data: [] as any[] }),
      supabase.from("benchmark_definitions").select("id, name, metric_type"),
      supabase
        .from("benchmark_results")
        .select("benchmark_id, value, recorded_at")
        .eq("profile_id", profile.id)
        .order("recorded_at", { ascending: true }),
      supabase
        .from("athlete_race_results")
        .select("id, kind, held_on, label, is_baseline, total_sec, runs_sec, stations_sec, roxzone_sec")
        .eq("profile_id", profile.id),
      // Migration 0030; without it the query errors and the section stays away.
      supabase
        .from("imported_workouts")
        .select("done_on, kind, duration_min")
        .eq("profile_id", profile.id)
        .order("done_on", { ascending: true }),
    ]);

  const logList = (logs ?? []) as any[];
  const day = (iso: string) => new Date(iso).toLocaleDateString(undefined, { month: "short", day: "numeric" });

  // ── Weekly compliance (logged sessions vs target per week) ────────────────
  const doneByWeek = new Map<string, number>();
  for (const l of logList) doneByWeek.set(l.sessions.week_id, (doneByWeek.get(l.sessions.week_id) ?? 0) + 1);
  const complianceBars: Pt[] = (weeks ?? [])
    .filter((w: any) => w.status !== "upcoming")
    .map((w: any) => ({
      label: `W${w.week_number}`,
      y: Math.min(100, Math.round((100 * (doneByWeek.get(w.id) ?? 0)) / Math.max(1, w.target_sessions))),
    }));

  // ── RPE trend: target vs actual per logged session (last 24) ──────────────
  const rpeLogs = logList.filter((l) => l.rpe_actual != null).slice(-24);
  const rpeTarget: Pt[] = rpeLogs.map((l) => ({ label: day(l.completed_at), y: l.sessions.intensity_rpe_target }));
  const rpeActual: Pt[] = rpeLogs.map((l) => ({ label: day(l.completed_at), y: l.rpe_actual }));

  // ── ACWR curve, recomputed daily from the sRPE history ────────────────────
  // Unplanned Garmin runs count too — the same entries the engine adds.
  const garmin = await garminLoadContext(
    supabase,
    profile.id,
    plan?.id ?? null,
    logList[0]?.completed_at ?? new Date(Date.now() - 35 * 86_400_000).toISOString(),
  );
  const history: LoadEntry[] = [
    ...logList.map((l) => ({
      at: l.completed_at,
      srpe: (l.rpe_actual ?? 0) * (l.duration_actual_min ?? 0),
    })),
    ...unplannedRunLoad(garmin.unplanned),
  ].sort((a, b) => new Date(a.at).getTime() - new Date(b.at).getTime());
  const acwrSeries: Pt[] = [];
  if (history.length >= 2) {
    const start = new Date(history[0].at as string).getTime();
    const end = Date.now();
    const span = Math.max(1, Math.ceil((end - start) / 86_400_000));
    const step = Math.max(1, Math.ceil(span / 40));
    for (let d = 7; d <= span; d += step) {
      const at = new Date(start + d * 86_400_000);
      acwrSeries.push({ label: day(at.toISOString()), y: computeLoadState(history, at).acwr });
    }
  }

  // ── Prognosis trend ───────────────────────────────────────────────────────
  const prognosis: Pt[] = (prognosisRows ?? []).map((r: any) => ({
    label: day(r.created_at),
    y: Number(r.action_taken.to),
  }));
  if (state?.predicted_race_time_sec != null) {
    prognosis.push({ label: "now", y: state.predicted_race_time_sec });
  }

  // ── Benchmarks ────────────────────────────────────────────────────────────
  const benchCharts = (benchDefs ?? [])
    .map((d: any) => ({
      def: d,
      pts: (benchResults ?? [])
        .filter((r: any) => r.benchmark_id === d.id)
        .map((r: any) => ({ label: day(r.recorded_at), y: Number(r.value) })),
    }))
    .filter((b) => b.pts.length > 0);

  // ── Race readiness (races + simulations against the target time) ────────
  const races = (raceRows ?? []) as RaceResult[];
  const targetSec = typeof profile.target_time_sec === "number" ? profile.target_time_sec : null;
  const raceAnalysis = analyseRaces(races, targetSec);

  const totalLogged = logList.length;
  const overallCompliance = complianceBars.length
    ? Math.round(complianceBars.reduce((s, b) => s + b.y, 0) / complianceBars.length)
    : 0;

  return (
    <main className="space-y-6">
      <AppHeader />
      <div className="flex flex-wrap items-baseline justify-between gap-3">
        <h1 className="text-h1 font-bold tracking-tight">Progress</h1>
        <span className="pill">every number from your logs</span>
      </div>

      {/* Tests and races are entered here too: they are what moves these
          numbers, and the Progress tab is where you come to see them move. */}
      <div className="grid grid-cols-2 gap-2 sm:max-w-md">
        <Link href="/benchmarks" className="btn-primary">
          Log a test
        </Link>
        <Link href="/benchmarks#races" className="btn-ghost">
          Log a race
        </Link>
        <Link href="/progress/running" className="btn-ghost col-span-2">
          Running from Garmin →
        </Link>
      </div>

      <EstimateCard
        predictedSeconds={state?.predicted_race_time_sec ?? null}
        goalCheck={
          state
            ? goalCheck({
                profile: profile as unknown as AthleteProfile,
                state: state as unknown as AthleteState,
                predictedSeconds: state.predicted_race_time_sec ?? null,
              })
            : null
        }
        easyPaceSecKm={state?.pace_zones?.easy_sec_km ?? null}
        racePaceSecKm={state?.pace_zones?.race_sec_km ?? null}
      />

      {/* KPI row */}
      <div className="grid grid-cols-2 gap-3 sm:grid-cols-3 [&>*:last-child]:col-span-2 sm:[&>*:last-child]:col-span-1">
        <Tile label="ACWR now" value={state ? String(Number(state.acwr).toFixed(2)) : "—"} />
        <Tile label="Avg. weekly compliance" value={`${overallCompliance}%`} />
        <Tile label="Sessions logged" value={String(totalLogged)} />
      </div>

      <RaceReadiness analysis={raceAnalysis} results={races} />

      <div className="grid gap-4 lg:grid-cols-2">
        <Card title="Weekly compliance" sub="Logged sessions vs. the week's target">
          <BarChart bars={complianceBars} fmt={(v) => `${v}%`} domain={[0, 100]} />
        </Card>

        <Card title="Effort: planned vs. felt" sub="RPE target (line) against your logged RPE (dots)">
          <LineChart series={rpeTarget} secondary={rpeActual} legend={["RPE target", "RPE actual"]} domain={[1, 10]} fmt={(v) => v.toFixed(0)} />
        </Card>

        <Card
          title="Training load ratio (ACWR)"
          sub={`Acute (7d) vs. chronic (28d) load — the engine's guardrail signal${garmin.unplanned.length ? ` · includes ${garmin.unplanned.length} unplanned Garmin run${garmin.unplanned.length === 1 ? "" : "s"}` : ""}`}
        >
          <LineChart
            series={acwrSeries}
            fmt={(v) => v.toFixed(2)}
            refLines={[
              { y: 1.5, label: "auto-deload 1.5" },
              { y: 1.3, label: "trim 1.3" },
              { y: 0.8, label: "ramp-up 0.8" },
            ]}
          />
        </Card>

        <Card title="Finish-time estimate over time" sub="Every recalibration the engine logged">
          <LineChart series={prognosis} fmt={(v) => fmtClock(v)} />
        </Card>
      </div>

      <ImportedHistory rows={(importedRows ?? []) as ImportedWorkout[]} />

      {benchCharts.length > 0 && (
        <div className="space-y-4">
          <h2 className="text-lg font-semibold">Benchmarks</h2>
          <div className="grid gap-4 sm:grid-cols-2">
            {benchCharts.map((b) => (
              <Card key={b.def.id} title={b.def.name} sub={b.def.metric_type === "time_sec" ? "lower is better" : "higher is better"}>
                <LineChart series={b.pts} fmt={(v) => (b.def.metric_type === "time_sec" ? fmtClock(v) : b.def.metric_type === "watts" ? `${Math.round(v)} W` : String(v))} />
              </Card>
            ))}
          </div>
        </div>
      )}
    </main>
  );
}

function Tile({ label, value }: { label: string; value: string }) {
  return (
    <div className="card">
      <div className="eyebrow">{label}</div>
      <div className="mt-1.5 font-mono text-[2rem] leading-none text-chalk">{value}</div>
    </div>
  );
}

function Card({ title, sub, children }: { title: string; sub: string; children: React.ReactNode }) {
  return (
    <div className="card">
      <h2 className="eyebrow text-chalk">{title}</h2>
      <p className="mb-3 text-xs text-ash">{sub}</p>
      {children}
    </div>
  );
}
