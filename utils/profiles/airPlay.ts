import type { DeviceProfile } from "@jellyfin/sdk/lib/generated-client/models";
import MediaTypes from "@/constants/MediaTypes";

/**
 * The device profile of an AirPlay route.
 *
 * The picture leaves the phone only as an `AVPlayer`'s external playback, so the route's
 * negotiation has to answer with something an AVPlayer opens. That is a small list: progressive
 * MP4/MOV and HLS. Everything else the server may transcode into HLS — which is the point of
 * asking with this profile rather than with mpv's: the server direct-plays when the file fits,
 * and transcodes only when it does not, so a 4K HEVC release stays 4K because HEVC is in both
 * halves of the profile.
 *
 * No bitrate ceiling: the Apple TV is on the same network as the phone, and a cap here would
 * turn a direct-play copy into a transcode for no reason.
 */
export const generateAirPlayProfile = (): DeviceProfile => ({
  Name: "1. AirPlay",
  MaxStaticBitrate: 999_999_999,
  MaxStreamingBitrate: 999_999_999,
  DirectPlayProfiles: [
    {
      Type: MediaTypes.Video,
      // Raw MPEG-TS is not in this list on purpose: an AVPlayer opens TS only inside HLS.
      Container: "mp4,m4v,mov,hls",
      VideoCodec: "h264,hevc",
      AudioCodec: "aac,ac3,eac3,mp3,alac,flac",
    },
  ],
  TranscodingProfiles: [
    {
      Type: MediaTypes.Video,
      Context: "Streaming",
      // HLS, because that is the one container an AVPlayer opens from a transcoding session.
      Protocol: "hls",
      Container: "ts",
      VideoCodec: "h264,hevc",
      AudioCodec: "aac,ac3,eac3,mp3",
      MaxAudioChannels: "8",
    },
  ],
  // External sidecars become WebVTT renditions in the manifest (`SubtitleDeliveryMethod.Hls`),
  // which is the only shape an AVPlayer renders on a route: the phone cannot attach a track to
  // an AVPlayer, and a host-drawn overlay is not composited into external playback at all. A
  // burn-in would transcode a stream that is otherwise a copy, so it is not offered.
  SubtitleProfiles: [{ Format: "vtt", Method: "Hls" }],
});
