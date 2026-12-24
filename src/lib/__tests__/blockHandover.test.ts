// The recovery after a race must survive the next race being entered.
//
// The bug: "is the race in range?" was asked of planWeeksTo, which clamps to
// 20 — so the answer was always yes, and the nightly job replaced a transition
// block by a race cycle the night a race went into the calendar.
import { describe, expect, it } from "vitest";
import { decideSeasonBuild, handoverMonday, raceBlockDue } from "../blockHandover";

const START = "2027-02-01"; // the Monday after a race on Saturday 2027-01-30
const due = (raceDate: string, today: string, blockStartsOn = START) =>
  raceBlockDue({ blockStartsOn, raceDate, today });

describe("raceBlockDue", () => {
  it("leaves the reset week alone however close the race is", () => {
    // Race week is week 12 of the grid: one week of transition, eleven to race.
    expect(handoverMonday(START, "2027-04-24")).toBe("2027-02-08");
    expect(due("2027-04-24", "2027-02-02")).toBe(false);
    expect(due("2027-04-24", "2027-02-07")).toBe(false);
    expect(due("2027-04-24", "2027-02-08")).toBe(true);
  });

  it("gives a race 20 weeks out the four classic modules first", () => {
    expect(handoverMonday(START, "2027-06-19")).toBe("2027-03-01");
    expect(due("2027-06-19", "2027-02-28")).toBe(false);
    expect(due("2027-06-19", "2027-03-01")).toBe(true);
  });

  it("does not call a race a year out in range, not even when the block is over", () => {
    expect(due("2028-01-29", "2027-02-02")).toBe(false);
    expect(due("2028-01-29", handoverMonday(START, "2028-01-29"))).toBe(false);
  });

  it("does not start before a block that begins next Monday", () => {
    expect(due("2027-04-24", "2027-01-31")).toBe(false);
  });

  it("starts at once when an open-ended block is already past its length", () => {
    expect(due("2027-07-31", "2027-05-12")).toBe(true);
  });
});

describe("decideSeasonBuild", () => {
  const racePlan = { kind: "race", starts_on: "2026-12-14", race_date: "2027-01-30" };
  const transition = { kind: "transition", starts_on: START, race_date: "2027-06-21" };

  it("puts recovery first right after a race", () => {
    for (const today of ["2027-01-31", "2027-02-01"]) {
      expect(decideSeasonBuild({ latest: racePlan, raceDate: "2027-04-24", today })).toEqual({
        action: "transition",
        startsOn: "2027-02-01",
      });
    }
  });

  it("builds a race cycle once the race is more than a week back", () => {
    expect(decideSeasonBuild({ latest: racePlan, raceDate: "2027-04-24", today: "2027-02-08" })).toEqual({
      action: "race",
    });
  });

  it("keeps a running transition block and says when the race cycle starts", () => {
    expect(decideSeasonBuild({ latest: transition, raceDate: "2027-06-19", today: "2027-02-10" })).toEqual({
      action: "keep",
      from: "2027-03-01",
    });
    expect(decideSeasonBuild({ latest: transition, raceDate: "2027-06-19", today: "2027-03-02" })).toEqual({
      action: "race",
    });
  });

  it("still rebuilds a running race cycle, and builds without any plan", () => {
    const today = "2026-12-24";
    expect(decideSeasonBuild({ latest: racePlan, raceDate: "2027-01-30", today })).toEqual({ action: "race" });
    expect(decideSeasonBuild({ latest: null, raceDate: "2027-01-30", today })).toEqual({ action: "race" });
  });

  it("gives a race beyond 20 weeks transition work, not a truncated cycle", () => {
    expect(decideSeasonBuild({ latest: null, raceDate: "2027-09-24", today: "2026-12-24" })).toEqual({
      action: "transition",
      startsOn: "2026-12-21",
    });
  });
});
