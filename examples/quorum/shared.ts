import type { RoomsRow, ZyncBasePresence } from "./schema-types";
import { enums, limits } from "./schema-types";

export type {
	AppClient,
	BallotsRow as BallotRow,
	BudgetsRow as BudgetRow,
	CardsRow as CardRow,
	DecisionsRow as DecisionRow,
	MembersRow as MemberRow,
	ResultsRow as ResultRow,
} from "./schema-types";

export type RoomRow = RoomsRow;

export type PresenceUser = ZyncBasePresence["user"];

export const ROOM_NAMESPACE_PREFIX = "room:";
export const ROOM_CODE_LENGTH = 8;
export const ROOM_CODE_ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789";
export const MAX_NAME_LENGTH = limits.store.members.name.maxLength;
export const MAX_TITLE_LENGTH = limits.store.rooms.title.maxLength;
export const MAX_CARD_LENGTH = limits.store.cards.text.maxLength;
export const MAX_CARDS = limits.store.rooms.max_cards.maximum;
export const MAX_MEMBERS = limits.store.rooms.max_members.maximum;
export const DEFAULT_VOTE_BUDGET = 5;
export const DEFAULT_MAX_PER_CARD = 3;
export const DEFAULT_VOTE_DURATION_MS = 5 * 60_000;
export const DEFAULT_ROOM_TTL_MS = 7 * 24 * 60 * 60_000;
export const MIN_VOTE_DURATION_MS =
	limits.actions.start_vote.params.duration_ms.minimum;
export const MAX_VOTE_DURATION_MS =
	limits.actions.start_vote.params.duration_ms.maximum;

export const TEMPLATES = {
	retro: { label: "Retro", lanes: ["Start", "Stop", "Continue"] },
	list: { label: "Prioritize", lanes: ["Ideas"] },
} as const;

export type TemplateId = (typeof enums.store.rooms.template)[number];
export type PhaseId = (typeof enums.store.rooms.phase)[number];

const PHASE_LABELS = {
	collect: "Collect",
	vote: "Vote",
	results: "Results",
	discuss: "Discuss",
	closed: "Summary",
} as const satisfies Record<PhaseId, string>;

export const PHASES = (Object.keys(PHASE_LABELS) as PhaseId[]).map((id) => ({
	id,
	label: PHASE_LABELS[id],
}));

export const COLORS = [
	"#e05d44",
	"#2f80ed",
	"#27ae60",
	"#9b51e0",
	"#f2994a",
	"#eb5757",
	"#00a3a3",
	"#b28b00",
	"#6b7c93",
	"#d94f8a",
	"#4f7a28",
	"#7b61ff",
] as const;

export function roomNamespace(code: string): string {
	return `${ROOM_NAMESPACE_PREFIX}${code}`;
}

export function roomCodeFromNamespace(namespace: string): string | null {
	if (!namespace.startsWith(ROOM_NAMESPACE_PREFIX)) return null;
	const code = namespace.slice(ROOM_NAMESPACE_PREFIX.length);
	return isRoomCode(code) ? code : null;
}

export function isTemplate(value: string): value is TemplateId {
	return (enums.store.rooms.template as readonly string[]).includes(value);
}

export function lanesFor(template: TemplateId): readonly string[] {
	return TEMPLATES[template].lanes;
}

export function normalizeRoomCode(value: string): string {
	return value.trim().toLowerCase();
}

export function isRoomCode(value: string): boolean {
	return (
		value.length >= limits.store.rooms.room_code.minLength &&
		value.length <= limits.store.rooms.room_code.maxLength &&
		[...value].every((char) => ROOM_CODE_ALPHABET.includes(char))
	);
}

export function generateRoomCode(): string {
	const bytes = new Uint8Array(ROOM_CODE_LENGTH);
	crypto.getRandomValues(bytes);
	let code = "";
	for (const byte of bytes) {
		code += ROOM_CODE_ALPHABET[byte % ROOM_CODE_ALPHABET.length];
	}
	return code;
}

export function colorForIndex(index: number): string {
	return COLORS[index % COLORS.length];
}

export function initials(name: string): string {
	const parts = name.trim().split(/\s+/).filter(Boolean);
	if (parts.length === 0) return "?";
	if (parts.length === 1) return parts[0].slice(0, 2).toUpperCase();
	return `${parts[0][0]}${parts[parts.length - 1][0]}`.toUpperCase();
}

export function clampName(value: string): string {
	return value.trim().slice(0, MAX_NAME_LENGTH);
}

export function clampTitle(value: string): string {
	return value.trim().slice(0, MAX_TITLE_LENGTH);
}

export function clampCard(value: string): string {
	return value.trim().slice(0, MAX_CARD_LENGTH);
}

/** Total possible votes for a room, including sample members in the demo. */
export function possibleVotes(room: RoomRow): number {
	return room.members_count * room.vote_budget;
}

export function isHost(room: RoomRow, userId: string | null): boolean {
	return userId !== null && room.host_user_id === userId;
}

export function isReadOnlyPhase(phase: RoomRow["phase"]): boolean {
	return phase === "results" || phase === "discuss" || phase === "closed";
}

export function isRoomExpired(
	room: Pick<RoomRow, "expires_at">,
	now = Date.now(),
): boolean {
	return room.expires_at > 0 && now >= room.expires_at;
}

export function formatRoomExpiry(expiresAt: number, now = Date.now()): string {
	const remaining = expiresAt - now;
	if (remaining <= 0) return "Expired";
	const hourMs = 60 * 60_000;
	const dayMs = 24 * hourMs;
	if (remaining < hourMs) return "Expires in < 1 hour";
	if (remaining < dayMs) {
		const hours = Math.ceil(remaining / hourMs);
		return hours === 1 ? "Expires in 1 hour" : `Expires in ${hours} hours`;
	}
	const days = Math.ceil(remaining / dayMs);
	return days === 1 ? "Expires in 1 day" : `Expires in ${days} days`;
}
