/** Quote an argument for display in a POSIX shell command. */
export function shellQuote(arg: string): string {
	if (/^[A-Za-z0-9_./:@%+=,-]+$/.test(arg)) return arg;
	return `'${arg.replace(/'/g, "'\\''")}'`;
}
