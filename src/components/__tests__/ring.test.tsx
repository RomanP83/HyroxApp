import { describe, it, expect } from "vitest";
import { renderToStaticMarkup } from "react-dom/server";
import { Ring } from "../Ring";

describe("the ring", () => {
  it("always carries its value as text, whatever the arc is doing", () => {
    const html = renderToStaticMarkup(<Ring share={0.5} color="#fff" value="3" unit="/6" />);
    expect(html).toContain("3<span");
    expect(html).toContain("/6");
  });

  it("draws only the track when there is nothing to show", () => {
    for (const share of [null, 0]) {
      const html = renderToStaticMarkup(<Ring share={share} color="#fff" value="—" />);
      expect(html.match(/<circle/g)).toHaveLength(1);
    }
  });

  it("puts the limit tick where the limit is", () => {
    const html = renderToStaticMarkup(<Ring share={0.5} color="#fff" value="1.00" mark={0.65} />);
    expect(html).toContain("rotate(234 50 50)");
  });
});
