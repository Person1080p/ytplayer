type P = { size?: number; className?: string };
const svg = (d: string, fill = false) =>
  function Icon({ size = 22, className }: P) {
    return (
      <svg
        className={className}
        width={size}
        height={size}
        viewBox="0 0 24 24"
        fill={fill ? "currentColor" : "none"}
        stroke={fill ? "none" : "currentColor"}
        strokeWidth={2}
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden
      >
        <path d={d} />
      </svg>
    );
  };

export const PlayIcon = svg("M7 4.5v15a1 1 0 0 0 1.5.86l12.5-7.5a1 1 0 0 0 0-1.72L8.5 3.64A1 1 0 0 0 7 4.5z", true);
export const PauseIcon = svg("M6 4h4v16H6zM14 4h4v16h-4z", true);
export const NextIcon = svg("M5 4.5v15l11-7.5zM18 4h2v16h-2z", true);
export const PrevIcon = svg("M19 4.5v15L8 12zM4 4h2v16H4z", true);
export const HomeIcon = svg("M3 10.5 12 3l9 7.5V20a1 1 0 0 1-1 1h-5v-6H9v6H4a1 1 0 0 1-1-1z");
export const SearchIcon = svg("M11 4a7 7 0 1 0 0 14 7 7 0 0 0 0-14zM21 21l-4.35-4.35");
export const QueueIcon = svg("M3 6h13M3 12h13M3 18h8M17 15v6l5-3z");
export const LibraryIcon = svg("M4 4v16M9 4v16M14 4l6 16");
export const ListIcon = svg("M8 6h13M8 12h13M8 18h13M3 6h.01M3 12h.01M3 18h.01");
export const SettingsIcon = svg(
  "M12 15a3 3 0 1 0 0-6 3 3 0 0 0 0 6zM19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06A1.65 1.65 0 0 0 4.68 15a1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06A1.65 1.65 0 0 0 9 4.68a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06A1.65 1.65 0 0 0 19.4 9a1.65 1.65 0 0 0 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z",
);
export const MoreIcon = svg("M12 6h.01M12 12h.01M12 18h.01");
export const ShuffleIcon = svg("M16 3h5v5M4 20 21 3M21 16v5h-5M15 15l6 6M4 4l5 5");
export const RepeatIcon = svg("M17 2l4 4-4 4M3 11v-1a4 4 0 0 1 4-4h14M7 22l-4-4 4-4M21 13v1a4 4 0 0 1-4 4H3");
export function RepeatOneIcon({ size = 22, className }: P) {
  return (
    <svg
      className={className}
      width={size}
      height={size}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth={2}
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden
    >
      <path d="M17 2l4 4-4 4M3 11v-1a4 4 0 0 1 4-4h14M7 22l-4-4 4-4M21 13v1a4 4 0 0 1-4 4H3" />
      <path d="M11 10.5l1.5-1.2V15" strokeWidth={2.2} />
    </svg>
  );
}
export const RadioIcon = svg("M4.9 19.1a10 10 0 0 1 0-14.2M7.8 16.2a6 6 0 0 1 0-8.4M16.2 7.8a6 6 0 0 1 0 8.4M19.1 4.9a10 10 0 0 1 0 14.2M12 12h.01");
const HEART = "M20.8 4.6a5.5 5.5 0 0 0-7.8 0L12 5.7l-1-1.1a5.5 5.5 0 0 0-7.8 7.8l1 1.1L12 21l7.8-7.5 1-1.1a5.5 5.5 0 0 0 0-7.8z";
export const HeartIcon = svg(HEART);
export const HeartFilledIcon = svg(HEART, true);
export const MatchIcon = svg("M7 7h11l-3-3M17 17H6l3 3");
export const PlusIcon = svg("M12 5v14M5 12h14");
export const TrashIcon = svg("M3 6h18M8 6V4h8v2M19 6l-1 14H6L5 6");
export const ChevronDown = svg("M6 9l6 6 6-6");
export const ChevronUp = svg("M6 15l6-6 6 6");
export const DragIcon = svg("M9 5h.01M9 12h.01M9 19h.01M15 5h.01M15 12h.01M15 19h.01");
export const VolumeIcon = svg("M11 5 6 9H2v6h4l5 4zM15.5 8.5a5 5 0 0 1 0 7M19 5a10 10 0 0 1 0 14");
export const VolumeLowIcon = svg("M11 5 6 9H2v6h4l5 4zM15.5 8.5a5 5 0 0 1 0 7");
export const VolumeMuteIcon = svg("M11 5 6 9H2v6h4l5 4zM22 9l-6 6M16 9l6 6");
export const LinkIcon = svg("M10 13a5 5 0 0 0 7.07 0l3-3a5 5 0 0 0-7.07-7.07l-1.5 1.5M14 11a5 5 0 0 0-7.07 0l-3 3a5 5 0 0 0 7.07 7.07l1.5-1.5");
export const CloseIcon = svg("M18 6 6 18M6 6l12 12");
export const BackIcon = svg("M15 18l-6-6 6-6");
export const PlayNextIcon = svg("M3 6h13M3 12h9M3 18h9M16 13l5 3-5 3z");
export const SlidersIcon = svg("M4 21v-7M4 10V3M12 21v-9M12 8V3M20 21v-5M20 12V3M1 14h6M9 8h6M17 16h6");
export const MoonIcon = svg("M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z");
export const LyricsIcon = svg("M4 6h16M4 12h11M4 18h7M17 15v5a1.5 1.5 0 1 1-1.5-1.5h1.5M17 15l4-1v4.5a1.5 1.5 0 1 1-1.5-1.5H21");
export const ShareIcon = svg("M4 12v8a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-8M16 6l-4-4-4 4M12 2v13");
export const ImageIcon = svg("M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2zM8.5 10a1.5 1.5 0 1 0 0-3 1.5 1.5 0 0 0 0 3zM21 15l-5-5L5 21");
export const DevicesIcon = svg("M4 6a2 2 0 0 1 2-2h12a2 2 0 0 1 2 2v7a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2zM8 19h8M12 15v4");
export const AirPlayIcon = svg("M5 17H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2h-1M12 15l5 6H7l5-6z");
export const DownloadIcon = svg("M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4M7 10l5 5 5-5M12 15V3");
export const DownloadedIcon = svg("M22 11.08V12a10 10 0 1 1-5.93-9.14M22 4 12 14.01l-3-3");
export const InfoIcon = svg("M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20zM12 16v-4M12 8h.01");
export const AlbumIcon = svg("M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20zM12 9a3 3 0 1 0 0 6 3 3 0 0 0 0-6z");
export const ThumbDownIcon = svg("M10 15v4a3 3 0 0 0 3 3l4-9V2H5.72a2 2 0 0 0-2 1.7l-1.38 9a2 2 0 0 0 2 2.3zM17 2h2.67A2.31 2.31 0 0 1 22 4v7a2.31 2.31 0 0 1-2.33 2H17");
export const EyeOffIcon = svg("M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19M1 1l22 22");
export const BanIcon = svg("M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20zM4.93 4.93l14.14 14.14");
export const CopyIcon = svg("M9 9h10a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H9a2 2 0 0 1-2-2V11a2 2 0 0 1 2-2zM5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1");
export const UploadIcon = svg("M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4M17 8l-5-5-5 5M12 3v12");
export const RefreshIcon = svg("M23 4v6h-6M1 20v-6h6M3.51 9a9 9 0 0 1 14.85-3.36L23 10M1 14l4.64 4.36A9 9 0 0 0 20.49 15");
export const CheckIcon = svg("M20 6 9 17l-5-5");
export const CardQuoteIcon = svg("M4 4h16a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2zM7 10h6M7 14h10");
