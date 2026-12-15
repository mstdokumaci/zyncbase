import { render } from "@solidjs/web";
import { App } from "./app";

const root = document.getElementById("root");
if (!root) throw new Error("Missing #root");
render(() => <App />, root);
