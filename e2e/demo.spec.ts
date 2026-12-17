import { test, expect } from "@playwright/test";

// The demo runs the real engine fully in-browser — this suite is the
// end-to-end proof that generation, adaptation, and the feedback card work
// without any backend (Roadmap B7).

test("the root goes straight to Today, and Today is behind the gate", async ({ page }) => {
  // One athlete, nothing to sell: / redirects to /today, and /today sends
  // anyone without a session on to onboarding.
  await page.goto("/");
  await expect(page).toHaveURL(/\/onboarding/);
});

test("demo: generate → log → feedback card → adaptation feed", async ({ page }) => {
  await page.goto("/demo");
  await page.click("text=Generate my plan");

  // A full week renders with session cards and the why-this-week text.
  await expect(page.locator("text=Week 1")).toBeVisible();
  await expect(page.locator("text=RPE target").first()).toBeVisible();

  // One action per card: Done asks how hard it was, on the target. Dragging
  // the scale two points above it reports a harder session, and saving opens
  // the training feedback.
  await page.getByRole("button", { name: "Done", exact: true }).first().click();
  const sheet = page.getByRole("dialog");
  await expect(sheet.locator("text=How hard was it?")).toBeVisible();
  await expect(page.getByTestId("effort-consequence")).toContainText("Right on the target");
  await sheet.getByLabel("Session effort (RPE 1 to 10)").fill("9");
  await expect(page.getByTestId("effort-consequence")).toContainText("backs this kind of session off");
  await sheet.getByRole("button", { name: "Save", exact: true }).click();
  await expect(page.locator("text=Training feedback")).toBeVisible();
  await expect(page.locator("text=Fulfillment index")).toBeVisible();
  await expect(page.locator("text=TOO HARD").first()).toBeVisible();
  await page.locator('button[aria-label="Close"]').click();

  // Log another session as planned: Done, Save → perfect score headline.
  await page.getByRole("button", { name: "Done", exact: true }).first().click();
  await page.getByRole("dialog").getByRole("button", { name: "Save", exact: true }).click();
  await expect(page.locator("text=Dialed in!")).toBeVisible();
  await page.locator('button[aria-label="Close"]').click();

  // The estimated finish and station tiers are on screen.
  await expect(page.locator("text=Estimated finish")).toBeVisible();
  await expect(page.getByText("Station tiers", { exact: true })).toBeVisible();

  // Mis-tap insurance: undo one of the two logged days. The card hands the
  // quick-log row back and the adaptation feed says what was rolled back.
  const undo = page.getByRole("button", { name: "Undo" });
  await expect(undo).toHaveCount(2);
  await undo.first().click();
  await expect(undo).toHaveCount(1);
  await expect(page.locator("text=is back on the plan").first()).toBeVisible();
});

test("onboarding renders the sign-in gate, and offers the code where the link cannot work", async ({ page }) => {
  await page.goto("/onboarding");
  await expect(page.getByRole("heading", { name: "Sign in" })).toBeVisible();
  // PKCE keeps the code verifier in the browser that asked for the link, so a
  // link requested on one device cannot sign in another. A code from a
  // signed-in device works anywhere, the home-screen app included.
  await expect(page.locator("text=Use a code instead:")).toBeVisible();
  await expect(page.getByRole("button", { name: "Email me a link" })).toBeVisible();
  // A code from a signed-in device needs no email: the code field opens directly.
  await page.locator('input[type="email"]').fill("athlete@example.com");
  await page.getByRole("button", { name: "I have a code" }).click();
  await expect(page.getByRole("button", { name: "Sign in with code" })).toBeDisabled();
});

test("the knowledge admin is gated by the operator secret", async ({ page }) => {
  await page.goto("/admin/knowledge");
  await expect(page.locator("text=Operator access")).toBeVisible();
  // The review surface itself must not render before the secret is accepted.
  await expect(page.locator("text=Knowledge pipeline")).toHaveCount(0);
});

test("the season view is behind the profile gate", async ({ page }) => {
  await page.goto("/season");
  // No profile in a fresh browser: the year plan needs one, so it sends you
  // to onboarding rather than rendering an empty calendar.
  await expect(page).toHaveURL(/onboarding/);
});

test("demo: double days mark the AM and PM halves of a day", async ({ page }) => {
  await page.goto("/demo");
  await page.getByLabel("Double days").selectOption("2");
  await page.click("text=Generate my plan");

  // Week 1 is a benchmark week and stays single-session by design, so step on.
  await expect(page.getByText("PM", { exact: true })).toHaveCount(0);
  await page.getByLabel("Next week").click();

  // The AM/PM marker only appears on days that carry two sessions.
  await expect(page.getByText("PM", { exact: true }).first()).toBeVisible();
  await expect(page.getByText("AM", { exact: true }).first()).toBeVisible();

  // Without doubles the marker is gone again — one session a day.
  await page.getByLabel("Double days").selectOption("0");
  await page.click("text=Regenerate plan");
  await page.getByLabel("Next week").click();
  await expect(page.getByText("PM", { exact: true })).toHaveCount(0);
});

test("demo: a session moves to another day, and a taken day swaps", async ({ page }) => {
  await page.goto("/demo");
  await page.click("text=Generate my plan");

  const cards = page.locator("[data-session-card]");
  const first = cards.first();
  const firstTitle = (await first.getAttribute("data-session-title"))!;

  // Move it to a day the week has nothing on — a free day is a plain move, no
  // swap message. Which day that is depends on how the week is laid out, so
  // the test takes the first one the card offers rather than naming one.
  // Moving is in the card's ⋯ menu, with skipping.
  await first.getByRole("button", { name: `More for ${firstTitle}` }).click();
  await first.getByRole("menuitem", { name: "Move to another day" }).click();
  const freeDay = first.locator('[title^="Move to "]').first();
  const freeDayLabel = (await freeDay.getAttribute("title"))!.replace("Move to ", "");
  await freeDay.click();
  await expect(page.getByText(/the week bends, the plan doesn't break/).first()).toBeVisible();

  // The card now sits on that day.
  const moved = page.locator(`[data-session-title="${firstTitle}"]`).first();
  await expect(moved.getByText(freeDayLabel, { exact: true })).toBeVisible();

  // Moving onto an occupied day trades the two sessions instead of failing.
  await moved.getByRole("button", { name: `More for ${firstTitle}` }).click();
  await moved.getByRole("menuitem", { name: "Move to another day" }).click();
  await moved.getByTitle(/is taken — the two sessions swap days/).first().click();
  // Which session it trades with depends on the week's layout; that it names
  // both sides of the trade is the part that matters.
  await expect(
    page.getByText(new RegExp(`Swapped ".*" with ".*"`)).first(),
  ).toBeVisible();
  await expect(page.getByText(/^Swapped /).first()).toContainText(firstTitle);
});

test("the strength page is behind the profile gate", async ({ page }) => {
  await page.goto("/strength");
  await expect(page).toHaveURL(/onboarding/);
});
