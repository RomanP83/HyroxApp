import { dateInTrainingZone } from "@/lib/planClock";
// ============================================================================
// Build the detailed training plan from the athlete's race calendar.
//
// The season page owns the calendar; this route turns it into the 4-20 week
// plan: the next main race is the target, every race between now and it rides
// inside the plan and bends the days around it. Nothing here decides anything
// — planWeeksTo() and the engine do, so the same calendar always produces the
// same plan.
// ============================================================================
import { NextResponse } from "next/server";
import { supabaseServer, supabaseAdmin } from "@/lib/supabase/server";
import { loadSeasonRaces, pickMainRace, racesForPlan } from "@/lib/seasonCalendar";
import { buildTransitionBlock } from "@/lib/transitionBlock";
import { buildRaceBlock } from "@/lib/raceBlock";
import { decideSeasonBuild } from "@/lib/blockHandover";
import { type AthleteProfile } from "@/lib/engine";
import { stateFromRow, type AthleteStateRow } from "@/lib/dbTypes";

export const runtime = "nodejs";

export async function POST() {
  const supabase = await supabaseServer();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  const { data: profileRow } = await supabase
    .from("athlete_profiles")
    .select("*")
    .eq("user_id", user.id)
    .single();
  if (!profileRow) return NextResponse.json({ error: "no_profile" }, { status: 404 });
  const profile = profileRow as AthleteProfile;

  const today = dateInTrainingZone();
  const calendar = await loadSeasonRaces(supabase, profile.id);
  const main = pickMainRace(calendar, today);
  if (!main) {
    return NextResponse.json(
      { error: "no_upcoming_race", detail: "Add a race to the calendar first — the plan is built backwards from it." },
      { status: 400 },
    );
  }

  // athlete_state is engine-owned (service role writes it); reading the current
  // one keeps the plan calibrated to what the athlete has actually logged.
  const admin = supabaseAdmin();
  const { data: stateRow } = await admin
    .from("athlete_state")
    .select("*")
    .eq("profile_id", profile.id)
    .single();
  if (!stateRow) return NextResponse.json({ error: "no_state" }, { status: 409 });

  const state = stateFromRow(stateRow as AthleteStateRow);

  const { data: latestRow, error: latestErr } = await supabase
    .from("plans")
    .select("kind, starts_on, race_date")
    .eq("profile_id", profile.id)
    .in("status", ["active", "paused", "rehab", "completed"])
    .order("generated_at", { ascending: false })
    .limit(1)
    .maybeSingle();
  if (latestErr) {
    return NextResponse.json({ error: "plan_read_failed", detail: latestErr.message }, { status: 500 });
  }

  const mainRace = { date: main.date, type: main.type, priority: main.priority };
  const build = decideSeasonBuild({
    latest: latestRow
      ? {
          kind: latestRow.kind as string | null,
          starts_on: String(latestRow.starts_on).slice(0, 10),
          race_date: String(latestRow.race_date).slice(0, 10),
        }
      : null,
    raceDate: main.date,
    today,
  });

  // A running transition block keeps its weeks; the nightly job starts the
  // race cycle on the handover Monday.
  if (build.action === "keep") {
    return NextResponse.json({
      kind: "transition",
      kept: true,
      race_block_from: build.from,
      main_race: mainRace,
      reason: `Your transition block keeps running. The race cycle for ${main.date} starts once the race is in range, ${build.from} at the earliest.`,
    });
  }

  // A race further out than the block's own length cannot be periodised for:
  // the cycle would be truncated to PLAN_MAX_WEEKS and taper at the end of it,
  // which is a taper weeks or months before the race it is aimed at. That gap
  // is transition work, and so is the week after a race.
  if (build.action === "transition") {
    try {
      const block = await buildTransitionBlock({
        supabase,
        profile,
        state,
        startsOn: build.startsOn,
        today,
      });
      return NextResponse.json({
        planId: block.planId,
        kind: "transition",
        weeks: block.weeks,
        ends_on: block.ends_on,
        main_race: mainRace,
        reason:
          `You start on a transition block on ${block.starts_on}. ` +
          `The race cycle for ${main.date} starts once the race is in range, ${block.ends_on} at the earliest.`,
      });
    } catch (e) {
      return NextResponse.json(
        {
          error: "plan_build_failed",
          detail: `Could not build the transition block: ${e instanceof Error ? e.message : "unknown error"}`,
        },
        { status: 500 },
      );
    }
  }

  let planId: string;
  let weeksToRace: number;
  try {
    ({ planId, weeksToRace } = await buildRaceBlock({
      supabase,
      profile,
      state,
      raceDate: main.date,
      calendar,
      startsOn: today,
      today,
    }));
  } catch (e) {
    // loadLibrary and persistPlan both throw; uncaught, that is a 500
    // with no body and the browser can only call it a parse error.
    return NextResponse.json(
      {
        error: "plan_build_failed",
        detail: `Could not build the plan: ${e instanceof Error ? e.message : "unknown error"}`,
      },
      { status: 500 },
    );
  }

  return NextResponse.json({
    planId,
    weeksToRace,
    main_race: mainRace,
    supporting_races: racesForPlan(calendar, today, main.date).filter((r) => r.date !== main.date).length,
  });
}
