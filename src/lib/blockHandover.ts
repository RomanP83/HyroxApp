// ============================================================================
// When a transition block gives way to a race cycle.
//
// The block between goals has a length that follows from the next race
// (transitionWeeksFor): the race cycle gets its 16 weeks, everything before
// that is transition, and never less than the reset week. These rules decide
// when that length is used up. They count real weeks (weeksFromStartToRace):
// planWeeksTo clamps to the 20 weeks a plan can hold, so asking it whether a
// race is in range always answered yes — a race entered the day after another
// one replaced the recovery that same night, and a race a year out got a
// 20-week cycle with a taper months early.
// ============================================================================
import { raceBlockFits, transitionWeeksFor } from "@/lib/engine";
import { mondayOf, nextMonday, raceIsBehind, weekStartOf, weeksFromStartToRace } from "@/lib/planWeek";

/** The Monday the race cycle takes over from a transition block. */
export function handoverMonday(blockStartsOn: string, raceDate: string): string {
  return weekStartOf(
    blockStartsOn,
    transitionWeeksFor(weeksFromStartToRace(blockStartsOn, raceDate)) + 1,
  );
}

/** Has the transition block run its length, and is the race in range? */
export function raceBlockDue(opts: {
  blockStartsOn: string;
  raceDate: string;
  today: string;
}): boolean {
  const { blockStartsOn, raceDate, today } = opts;
  return (
    mondayOf(today) >= mondayOf(handoverMonday(blockStartsOn, raceDate)) &&
    raceBlockFits(weeksFromStartToRace(today, raceDate))
  );
}

/** The athlete's most recent plan that was not replaced by another. */
export interface LatestPlan {
  kind: string | null;
  starts_on: string;
  /** For a transition block, its own last day. */
  race_date: string;
}

export type SeasonBuild =
  /** The running transition block stays; the race cycle follows on `from`. */
  | { action: "keep"; from: string }
  | { action: "transition"; startsOn: string }
  | { action: "race" };

/** What "build the plan from my calendar" builds today. */
export function decideSeasonBuild(opts: {
  latest: LatestPlan | null;
  raceDate: string;
  today: string;
}): SeasonBuild {
  const { latest, raceDate, today } = opts;

  if (latest && !raceIsBehind(latest.race_date, today)) {
    if (
      latest.kind === "transition" &&
      !raceBlockDue({ blockStartsOn: latest.starts_on, raceDate, today })
    ) {
      return { action: "keep", from: handoverMonday(latest.starts_on, raceDate) };
    }
  } else if (
    latest &&
    latest.kind !== "transition" &&
    mondayOf(today) <= mondayOf(weekStartOf(latest.race_date, 2))
  ) {
    // Still the race week or the one after it: recovery comes first, however
    // close the next race is.
    return { action: "transition", startsOn: nextMonday(today) };
  }

  return raceBlockFits(weeksFromStartToRace(today, raceDate))
    ? { action: "race" }
    : { action: "transition", startsOn: weekStartOf(today, 1) };
}
