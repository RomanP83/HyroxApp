# Design: Night

The look of HyroxApp. Dark, quiet, and built around a few large numbers, after the WHOOP app. The
HyroxTraining tracker keeps its own light whiteboard; the two no longer share a design.

Values live in `tailwind.config.ts`, the same numbers for inline styles and charts in
`src/lib/format.ts` (`PALETTE`), shared classes in `src/app/globals.css`.
`src/lib/__tests__/palette.test.ts` keeps the two in step and checks the contrast.

## Ground and panels

- **Ground:** one fixed gradient, slate at the top to near black (`floor`). It does not scroll.
- **Panel** (`lane`, `.card`): slate, 16 px corners, a hairline, a little light on the upper half.
  `lane` stays an opaque colour: it is also the ink on white fills.
- **Raised** (`rack`): panels inside a panel. **Sunk** (`well`): inputs and switch tracks.
- **Focus** (`.card-focal`): a brighter panel with a white hairline and the one shadow. At most one
  per page: today's session, the estimated finish.
- **Glass** (`.glass`): the side column and the floating tab bar. Never under content.

## Colour

Each signal has one job. Colour never stands alone: a word, a number or an icon says the same.

| Token | Job |
|---|---|
| `chalk` white | The work, and the fill of what you press |
| `run` blue | Running, load, the main chart series; links and focus |
| `amber` orange | HYROX stations and strength; an engine note |
| `flame` / `stop` red | Hard work, targets, open gaps, errors |
| `go` green | Done, and targets already met. Nothing else |
| `bone`, `ash`, `smoke` | Text, from secondary to quietest |

Text colours clear 4.5:1 on every surface.

## Type

Barlow throughout, self-hosted (500, 600, 700). Numbers are bold and tabular.

- **Titles:** sentence case, bold, slightly tight.
- **Eyebrow** (`.eyebrow`): 12 px bold spaced capitals, for the label over a number or a panel. Not
  for sentences or form labels.
- **Hero number** (`text-clock`): one per page.

## Components

- **Rings** (`Ring.tsx`): a share of something with its number inside. Three on Today, nowhere else
  so far. The value is always text; the arc draws in once.
- **Buttons:** pills, 48 px. White fill for the one main action, outline for the rest, red outline
  for destructive ones.
- **Chips:** 12 px corners, 44 px; the chosen one is white.
- **Tab bar:** floats above the lower edge on phones over a fade; the current tab is lit.
  No animation or transform on the page's `<main>`: it would pin the bar to the page, not the screen.
- **Sheets:** rise from the bottom on phones, centred on desktop.
- **Charts:** blue main series, white second series, the latest bar in a lit band. The drawing is
  440 units wide, so its text stays legible on a phone; on desktop charts sit two to a row.

## Rules

- Dark only.
- No pure decoration: a ring, bar or colour carries a value.
- Movement is short and stops with `prefers-reduced-motion`.
- Controls stay large enough for sweaty fingers.
