import Link from "next/link";
import { redirect } from "next/navigation";
import { currentUserId, supabaseServer } from "@/lib/supabase/server";
import type {
  Division,
  EquipmentAccess,
  GeneratedSession,
  PhaseType,
  RenderedBlock,
} from "@/lib/engine";
import {
  defaultPaceZones,
  goalCheck,
  weeklyRunSummary,
  weeklyVolumeTarget,
} from "@/lib/engine";
import type { AthleteProfile, AthleteState } from "@/lib/engine";
import { PlanClient, type ClientSession } from "@/components/PlanClient";
import { personalDayFor, withPersonalStrengthDay } from "@/lib/strength/personalDay";
import type { SessionBlockJoinRow } from "@/lib/dbTypes";
import { geminiConfigured } from "@/lib/gemini";
import type { SuggestionRow } from "@/lib/aiCoach";
import { currentWeekNumber, raceIsBehind, weekStartOf } from "@/lib/planWeek";
import { PlanFinished } from "@/components/PlanFinished";
import { dateInTrainingZone } from "@/lib/planClock";


/**
 * The plan week, read once and shown two ways: as Today (the gym screen) and as
 * the Plan tab's week list. Both read exactly the same rows, so a session
 * logged on one is the same session on the other.
 */
export async function WeekScreen({
  view,
  wantedWeek,
}: {
  view: "today" | "week";
  /** Plan tab only: ?week=N. Today always shows the week today is in. */
  wantedWeek?: string;
}) {
  const supabase = await supabaseServer();
  const userId = await currentUserId(supabase);
  if (!userId) redirect("/onboarding");

  // Profile and plan together: the plan is found through the profile's owner
  // rather than its id, so the two reads do not have to queue behind each
  // other. Every round trip here is one the athlete waits for on a tab change.
  const [{ data: profile }, { data: plan }] = await Promise.all([
    supabase
      .from("athlete_profiles")
      .select(
        "id, division, experience_level, target_time_sec, equipment_access, station_substitutions, preferred_rest_days, weekly_km_peak, training_days_per_week",
      )
      .eq("user_id", userId)
      .single(),
    supabase
      .from("plans")
      .select("id, race_date, starts_on, kind, status, total_weeks, athlete_profiles!inner(user_id)")
      .eq("athlete_profiles.user_id", userId)
      // 'completed' as well: a plan whose race has been and gone is what the
      // athlete should land on the morning after, not the onboarding form.
      .in("status", ["active", "paused", "rehab", "completed"])
      .order("generated_at", { ascending: false })
      .limit(1)
      .maybeSingle(),
  ]);
  if (!profile) redirect("/onboarding");

  if (!plan) {
    // Empty state (#3): explain what belongs here + one clear action.
    return (
      <main className="mx-auto max-w-md space-y-4 pt-20 text-center animate-fade-up">
        <div className="text-4xl">🏁</div>
        <h1 className="text-2xl font-bold">Your plan starts here</h1>
        <p className="text-ash">
          Two minutes of questions, and the engine builds a week-by-week plan backward from your
          race date — week 1 free.
        </p>
        <Link href="/onboarding" className="btn-primary">
          Build my plan →
        </Link>
      </main>
    );
  }

  // The race is behind us: this plan is a record now, and the week view would
  // only show its last taper week for ever. Two ways on — the next race, or a
  // block with no race in it at all.
  const todayIso = new Date().toISOString().slice(0, 10);
  if (raceIsBehind(String(plan.race_date), todayIso) || plan.status === "completed") {
    return (
      <PlanFinished
        raceDate={String(plan.race_date).slice(0, 10)}
        kind={plan.kind === "transition" ? "transition" : "race"}
      />
    );
  }

  // Which week is now is derived from the plan's start, not read off a stored
  // flag — the flag was written once and never advanced, so every reader sat
  // on week 1 forever.
  const thisWeek = currentWeekNumber({
    startsOn: String(plan.starts_on).slice(0, 10),
    today: dateInTrainingZone(),
    totalWeeks: plan.total_weeks,
  });
  // The week's sessions are read by week number alongside everything else,
  // instead of waiting for the week list to name the week's id first.
  const requestedWeek = Number(wantedWeek);
  const guessedWeek =
    Number.isInteger(requestedWeek) && requestedWeek >= 1 ? requestedWeek : thisWeek;
  const SESSION_SELECT =
    "id, day_hint, day_slot, session_type, title, planned_duration_min, intensity_rpe_target, status, sort_order, session_blocks(sort_order, load_adjustments, block_id, workout_blocks(block_type, station, content, slug))";

  const [
    { data: phases },
    { data: weeks },
    { data: state },
    { data: adjustments },
    { data: strengthTemplates },
    { data: aiRow },
    guessedSessions,
  ] =
    await Promise.all([
      supabase.from("plan_phases").select("phase_type, start_week, end_week").eq("plan_id", plan.id),
      supabase
        .from("plan_weeks")
        .select("id, week_number, is_deload, is_benchmark_week, weekly_goal, status")
        .eq("plan_id", plan.id)
        .order("week_number", { ascending: true }),
      supabase.from("athlete_state").select("*").eq("profile_id", profile.id).single(),
      supabase
        .from("plan_adjustments")
        .select("reason, created_at")
        .eq("plan_id", plan.id)
        .order("created_at", { ascending: false })
        .limit(8),
      supabase
        .from("strength_templates")
        .select(
          "id, name, sort_order, strength_exercises(id, position, name, sets, rep_min, rep_max, load_kg, superset_group)",
        )
        .eq("profile_id", profile.id)
        .order("sort_order", { ascending: true }),
      // The latest AI coach review for this plan (migration 0029; a database
      // without it answers with an error and the card shows no review).
      supabase
        .from("ai_suggestions")
        .select("*")
        .eq("plan_id", plan.id)
        .order("created_at", { ascending: false })
        .limit(1)
        .maybeSingle(),
      supabase
        .from("sessions")
        .select(`${SESSION_SELECT}, plan_weeks!inner(week_number)`)
        .eq("plan_id", plan.id)
        .eq("plan_weeks.week_number", guessedWeek)
        .order("sort_order", { ascending: true }),
    ]);

  const weekList = weeks ?? [];
  const current =
    weekList.find((w) => String(w.week_number) === wantedWeek) ??
    weekList.find((w) => w.week_number === thisWeek) ??
    weekList[0];

  // Load sessions + blocks for the selected week. The error is kept: an empty
  // week and a week that failed to load look identical downstream, and since
  // the week now fills its gaps with rest days, a failed load would otherwise
  // render as seven confident "nothing scheduled" tiles. Only when the guess
  // above missed (a ?week= that does not exist) is the week read a second time.
  const { data: sessionRows, error: sessionsError } =
    current.week_number === guessedWeek
      ? guessedSessions
      : await supabase
          .from("sessions")
          .select(SESSION_SELECT)
          .eq("week_id", current.id)
          .order("sort_order", { ascending: true });

  // The athlete's own strength days replace the library's main block. Two
  // strength sessions a week show two of them, Tag A then Tag B, in the order
  // the sessions fall; with one a week they alternate. Nothing is written: the plan tree stays as generated, this is how
  // the week is *shown* and logged.
  const templates = (strengthTemplates ?? []) as unknown as {
    id: string;
    name: string;
    strength_exercises: {
      id: string;
      position: number;
      name: string;
      sets: number;
      rep_min: number | null;
      rep_max: number | null;
      load_kg: number | string | null;
      superset_group: string | null;
    }[];
  }[];
  const usable = templates.filter((t) => t.strength_exercises?.length);
  const strengthIds = ((sessionRows ?? []) as { id: string; session_type: string; day_hint: number; day_slot: string | null }[])
    .filter((s) => s.session_type === "strength")
    .sort((a, b) => a.day_hint - b.day_hint || (a.day_slot ?? "am").localeCompare(b.day_slot ?? "am"))
    .map((s) => s.id);
  const templateBySession = new Map(
    strengthIds.map((id, i) => [id, personalDayFor(usable, current.week_number, i, strengthIds.length)]),
  );
  // The "previous" column: what each exercise saw the last time it was logged.
  // Newest rows first; the first session met per exercise is the last one.
  const exerciseIds = [
    ...new Set([...templateBySession.values()].flatMap((t) => (t?.strength_exercises ?? []).map((e) => e.id))),
  ];
  const { data: setHistory } = exerciseIds.length
    ? await supabase
        .from("strength_set_logs")
        .select("exercise_id, session_id, set_number, reps, load_kg, logged_at")
        .in("exercise_id", exerciseIds)
        .order("logged_at", { ascending: false })
        .limit(400)
    : { data: [] as never[] };
  const previousByExercise = new Map<
    string,
    { session: string; sets: { set_number: number; reps: number | null; load_kg: number | null }[] }
  >();
  for (const row of (setHistory ?? []) as {
    exercise_id: string | null;
    session_id: string;
    set_number: number;
    reps: number | null;
    load_kg: number | string | null;
  }[]) {
    if (!row.exercise_id) continue;
    const seen = previousByExercise.get(row.exercise_id);
    if (seen && seen.session !== row.session_id) continue;
    const entry = seen ?? { session: row.session_id, sets: [] };
    entry.sets.push({
      set_number: row.set_number,
      reps: row.reps,
      load_kg: row.load_kg == null ? null : Number(row.load_kg),
    });
    previousByExercise.set(row.exercise_id, entry);
  }

  const exercisesOf = (template: (typeof templates)[number]) =>
    template.strength_exercises
      .slice()
      .sort((a, b) => a.position - b.position)
      .map((e) => ({
        id: e.id,
        name: e.name,
        sets: e.sets,
        rep_min: e.rep_min,
        rep_max: e.rep_max,
        load_kg: e.load_kg == null ? null : Number(e.load_kg),
        superset_group: e.superset_group,
        previous: previousByExercise.get(e.id)?.sets ?? [],
      }));

  const clientSessions: ClientSession[] = (sessionRows ?? []).map((s: any) => {
    // A1/K1: locked weeks never ship their blocks to the browser — the lock
    // must live server-side, not as a UI overlay over fully delivered data.
    const joinRows = (s.session_blocks ?? []) as SessionBlockJoinRow[];
    const blocks: RenderedBlock[] = joinRows
      .sort((a, b) => a.sort_order - b.sort_order)
      .map((sb) => ({
            block_id: sb.block_id,
            slug: sb.workout_blocks?.slug ?? undefined,
            block_type: (sb.workout_blocks?.block_type ?? "main") as RenderedBlock["block_type"],
            station: (sb.workout_blocks?.station ?? null) as RenderedBlock["station"],
            content: sb.workout_blocks?.content ?? [],
            sort_order: sb.sort_order,
            load_adjustments: (sb.load_adjustments ?? {
              division: profile.division as Division,
            }) as RenderedBlock["load_adjustments"],
          }));
    const session: GeneratedSession = {
      day_hint: s.day_hint,
      day_slot: (s.day_slot ?? "am") as GeneratedSession["day_slot"],
      session_type: s.session_type,
      title: s.title,
      planned_duration_min: s.planned_duration_min,
      intensity_rpe_target: s.intensity_rpe_target,
      sort_order: s.sort_order,
      blocks,
    };
    // A strength session shows the athlete's own exercises instead of the
    // library block — warm-up, finisher and mobility around it stay as
    // generated, and stay around it.
    const strengthTemplate = templateBySession.get(s.id);
    if (strengthTemplate) {
      const strengthExercises = exercisesOf(strengthTemplate);
      session.blocks = withPersonalStrengthDay(blocks, {
        block_id: strengthTemplate.id,
        slug: "personal_strength_day",
        block_type: "main",
        station: null,
        content: strengthExercises.map((e) => ({
          exercise: e.name,
          sets: e.sets,
          rep_min: e.rep_min,
          rep_max: e.rep_max,
          load_kg: e.load_kg,
          superset_group: e.superset_group,
        })),
        load_adjustments: { division: profile.division as Division },
      });
      return {
        id: s.id,
        session,
        status: s.status,
        strength: { templateName: strengthTemplate.name, exercises: strengthExercises },
      };
    }
    return { id: s.id, session, status: s.status };
  });

  // The running architecture of this week: volume and the aerobic/hard split,
  // computed from the live pace zones rather than stored — it follows the
  // athlete's calibration automatically.
  const zones = (state?.pace_zones as ReturnType<typeof defaultPaceZones> | undefined) ?? null;
  const currentPhase = (phases ?? []).find(
    (p: { start_week: number; end_week: number }) =>
      current.week_number >= p.start_week && current.week_number <= p.end_week,
  );
  const runSummary =
    zones && Object.keys(zones).length
      ? weeklyRunSummary(
          (sessionRows ?? []).map((s: any) => ({
            session_type: s.session_type as GeneratedSession["session_type"],
            planned_duration_min: s.planned_duration_min as number,
            // The metres the session prescribes, where it prescribes any. A
            // compromised run written as four rounds of 400 m runs 1.6 km
            // whatever its duration says, and the readout has to agree with
            // the card the athlete is looking at.
            run_metres: ((s.session_blocks ?? []) as SessionBlockJoinRow[])
              .map((sb) => (sb.load_adjustments as { run_metres?: number } | null)?.run_metres)
              .find((m): m is number => typeof m === "number" && m > 0),
          })),
          zones,
          currentPhase?.phase_type as PhaseType | undefined,
          // Judge the week against what the athlete actually asked for, not
          // against a generic band they never set.
          profile.weekly_km_peak
            ? weeklyVolumeTarget({
                peakKm: Number(profile.weekly_km_peak),
                phase: currentPhase?.phase_type as PhaseType,
                isDeload: Boolean(current.is_deload),
                weekNumber: current.week_number,
              })
            : undefined,
        )
      : null;

  // The volume corrective: the target the athlete set, measured against the
  // kilometres they have actually been running.
  // The goal against the estimate. The stored prediction is reused rather than
  // recomputed: it is the same number the estimate card shows, and re-deriving
  // it here would mean reading every benchmark on the app's hottest page.
  const goal = goalCheck({
    profile: profile as unknown as AthleteProfile,
    state: (state ?? {}) as unknown as AthleteState,
    predictedSeconds: state?.predicted_race_time_sec ?? null,
  });

  return (
    <PlanClient
      view={view}
      goalCheck={goal}
      weekStart={weekStartOf(String(plan.starts_on).slice(0, 10), current.week_number)}
      restDays={(profile.preferred_rest_days as number[] | null) ?? []}
      sessionsFailed={Boolean(sessionsError)}
      substitutions={(profile.station_substitutions as Record<string, string>) ?? {}}
      equipment={(profile.equipment_access as EquipmentAccess) ?? "full_gym"}
      planId={plan.id}
      profileId={profile.id}
      planStatus={plan.status}
      raceDate={plan.race_date}
      phases={phases ?? []}
      weeks={weekList}
      currentWeek={current}
      thisWeekNumber={thisWeek}
      planKind={plan.kind === "transition" ? "transition" : "race"}
      sessions={clientSessions}
      state={state}
      adjustments={(adjustments ?? []).map((a: any) => a.reason).filter(Boolean)}
      runSummary={runSummary}
      aiEnabled={geminiConfigured()}
      aiSuggestion={(aiRow as SuggestionRow | null) ?? null}
    />
  );
}
