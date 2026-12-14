import type {
	PageChangesRow,
	PageSnapshotsRow,
	PagesRow,
	UsersRow,
} from "./schema-types";

export type { AppClient } from "./schema-types";

export const WORKSPACE = "main";
export const STORE_NAMESPACE = `verso:${WORKSPACE}`;
export const pageNamespace = (pageId: string) =>
	`${STORE_NAMESPACE}:doc:${pageId}`;
export { yjsCollections as collections } from "./schema-types";

export type PageRow = PagesRow;
/** `owner_id` is the connection that wrote the change, so the person who typed it. */
export type ChangeRow = PageChangesRow;

export type UserRow = UsersRow;

export type People = Map<string, UserRow>;

/** The users row for an owner id, when that person has joined this workspace. */
export function userOf(
	ownerId: string | undefined,
	people: People,
): UserRow | undefined {
	return ownerId ? people.get(ownerId) : undefined;
}

const RELATIVE = new Intl.RelativeTimeFormat(undefined, { numeric: "auto" });
const RELATIVE_UNITS = [
	["year", 31_536_000_000],
	["month", 2_592_000_000],
	["day", 86_400_000],
	["hour", 3_600_000],
	["minute", 60_000],
] as const;

/** "3 days ago" for a store microsecond timestamp; absolute time lives in the tooltip. */
export function relativeTime(at: number): string {
	const delta = at / 1000 - Date.now();
	if (Math.abs(delta) < 45_000) return "just now";
	for (const [unit, ms] of RELATIVE_UNITS) {
		if (Math.abs(delta) >= ms) {
			return RELATIVE.format(Math.round(delta / ms), unit);
		}
	}
	return "just now";
}

export type SnapshotRow = PageSnapshotsRow & {
	created_at?: number;
};

// Sixteen hues evenly spaced around the wheel, lightness tuned per hue so
// white avatar initials stay readable. Assigned ephemerally by presence (see
// assignColors); past sixteen people on one page the palette wraps.
export const COLORS = [
	"#c06954",
	"#ab7d3f",
	"#8d8934",
	"#718d34",
	"#539537",
	"#37953e",
	"#379561",
	"#379584",
	"#3d8fa4",
	"#5482c0",
	"#5459c0",
	"#7754c0",
	"#9f54c0",
	"#c054b8",
	"#c0548f",
	"#c05467",
];

/**
 * Deal palette colors to the currently online users, first-unused first.
 * Sorted ids make every client compute the same map from the same presence
 * roster; a leaver's color is freed for the next joiner.
 */
export function assignColors(userIds: Iterable<string>): Map<string, string> {
	const ids = [...new Set(userIds)].filter(Boolean).sort();
	return new Map(
		ids.map((id, i) => [id, COLORS[i % COLORS.length] ?? "#999999"]),
	);
}

export const ICONS = ["🌱", "🌿", "🍃", "🪴", "🌊", "🧭", "📚", "🗒️"];

export interface Identity {
	email: string;
	name: string;
}

/** Who the caret claims to be; color is the ephemeral presence assignment. */
export interface CaretIdentity {
	name: string;
	color: string;
}

export function initials(name: string): string {
	const parts = name.trim().split(/\s+/).filter(Boolean);
	if (parts.length === 0) return "?";
	const first = parts[0]?.[0] ?? "";
	const last = parts.length > 1 ? (parts[parts.length - 1]?.[0] ?? "") : "";
	return `${first}${last}`.toUpperCase();
}

export function cleanText(value: string, max: number): string {
	return value.replace(/\s+/g, " ").trim().slice(0, max);
}

export function pageTitle(page: PageRow | null | undefined): string {
	return page?.title?.trim() || "Untitled";
}

export function pageIcon(page: PageRow | null | undefined): string {
	return page?.icon?.trim() || "🗒️";
}
