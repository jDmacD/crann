import { readFileSync } from "node:fs"
import { create } from "./claude-bridge.js"

export default create(JSON.parse(readFileSync(new URL("./config.json", import.meta.url), "utf8")))
