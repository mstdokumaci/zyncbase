// @solidjs/babel-plugin ships no type declarations.
declare module "@solidjs/babel-plugin" {
	import type { PluginItem } from "@babel/core";

	const solidPlugin: PluginItem;
	export default solidPlugin;
}
