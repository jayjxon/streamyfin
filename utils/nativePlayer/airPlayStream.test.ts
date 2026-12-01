import { airPlayStreamFrom } from "@/utils/nativePlayer/airPlayStream";

describe("airPlayStreamFrom", () => {
  const options = { positionSec: 92, autoplay: true };

  test("hands the route the negotiated url where the phone is", () => {
    expect(
      airPlayStreamFrom({ url: "http://server/Videos/1/master.m3u8" }, options),
    ).toEqual({
      url: "http://server/Videos/1/master.m3u8",
      startPositionSec: 92,
      autoplay: true,
    });
  });

  test("keeps a paused phone paused on the route", () => {
    expect(
      airPlayStreamFrom({ url: "http://server/a.m3u8" }, {
        positionSec: 0,
        autoplay: false,
      }),
    ).toEqual({ url: "http://server/a.m3u8", startPositionSec: 0, autoplay: false });
  });

  // A server behind a reverse proxy that demands headers answers every source with them. The
  // Apple TV fetches the stream itself and AVURLAsset cannot carry them, so the route is never
  // offered one rather than handed a URL it would be refused on.
  test("refuses a source that needs request headers", () => {
    expect(
      airPlayStreamFrom(
        {
          url: "http://proxy/Videos/1/stream",
          requiredHttpHeaders: { "X-Proxy-Key": "secret" },
        },
        options,
      ),
    ).toBeNull();
  });

  test("an empty header table is no requirement", () => {
    expect(
      airPlayStreamFrom(
        { url: "http://server/a.mp4", requiredHttpHeaders: {} },
        options,
      ),
    ).not.toBeNull();
  });

  test("refuses a negotiation that produced no url", () => {
    expect(airPlayStreamFrom({ url: null }, options)).toBeNull();
    // NoCompatibleStream: the server answered 200 with no source at all.
    expect(airPlayStreamFrom({ url: null, requiredHttpHeaders: {} }, options)).toBeNull();
  });
});
