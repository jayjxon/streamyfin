import type { Api } from "@jellyfin/sdk";
import type { BaseItemDto } from "@jellyfin/sdk/lib/generated-client";
import { getStreamUrl } from "@/utils/jellyfin/media/getStreamUrl";
import { generateAirPlayProfile } from "@/utils/profiles/airPlay";

/** What the route is given, from a negotiation it can use. */
export interface AirPlayStream {
  url: string;
  startPositionSec: number;
  autoplay: boolean;
}

/**
 * The stream a route can be given, or null when there is none.
 *
 * A negotiation is not the same as a playable URL: the server answers with a source of its own
 * choosing, and the one thing the route cannot carry is a source the server wants request
 * headers for — `AVURLAsset`'s header key is not public API, and the Apple TV is the one
 * fetching, so those headers would be dropped and the source refused. That is what a server
 * behind a header-demanding reverse proxy answers with, on every server shape this app runs
 * against, so the rule is the same everywhere.
 */
export const airPlayStreamFrom = (
  response: {
    url: string | null;
    requiredHttpHeaders?: Record<string, string>;
  },
  options: { positionSec: number; autoplay: boolean },
): AirPlayStream | null => {
  if (!response.url) return null;
  if (Object.keys(response.requiredHttpHeaders ?? {}).length > 0) return null;
  return {
    url: response.url,
    startPositionSec: options.positionSec,
    autoplay: options.autoplay,
  };
};

/**
 * Negotiates the item for an AirPlay route.
 *
 * Always a fresh negotiation, even when the phone is already playing something: the route
 * starts where the phone is, and reusing the phone's URL would hand the TV whichever position
 * that session began at (and, for a transcoding session, a stream the phone is still reading).
 */
export const resolveAirPlayStream = async (params: {
  api: Api;
  item: BaseItemDto;
  userId: string;
  positionSec: number;
  autoplay: boolean;
  audioStreamIndex?: number;
  subtitleStreamIndex?: number;
  mediaSourceId?: string;
}): Promise<AirPlayStream | null> => {
  const response = await getStreamUrl({
    api: params.api,
    item: params.item,
    userId: params.userId,
    // The route starts where the phone is: the server starts the copy (or the HLS session)
    // there instead of at zero and a seek.
    startTimeTicks: Math.max(0, Math.round(params.positionSec * 10_000_000)),
    audioStreamIndex: params.audioStreamIndex,
    subtitleStreamIndex: params.subtitleStreamIndex,
    mediaSourceId: params.mediaSourceId,
    deviceProfile: generateAirPlayProfile(),
    // Nothing plays this negotiation on the phone: a live channel is opened by the route's own
    // playback, and a stream opened here would never be closed.
    autoOpenLiveStream: false,
  });
  if (!response) return null;
  return airPlayStreamFrom(response, {
    positionSec: params.positionSec,
    autoplay: params.autoplay,
  });
};
