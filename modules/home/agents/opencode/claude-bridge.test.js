// Run by the plugin's Nix build (checkPhase): node --test
import assert from "node:assert/strict"
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { test } from "node:test"
import { create, toClaudeCalls } from "./claude-bridge.js"

function claudePlugin(hooks) {
  const root = mkdtempSync(join(tmpdir(), "bridge-"))
  mkdirSync(join(root, "hooks"))
  writeFileSync(join(root, "hooks/hooks.json"), JSON.stringify({ hooks }))
  return root
}
const command = (command, extra) => ({ type: "command", command, ...extra })

async function load(config, session = {}) {
  const hooks = {}
  const entries = {}
  const mcp = { mine: { type: "local", command: ["mine"] } }
  let emit
  const next = new Promise((resolve) => (emit = resolve))
  const hook = async (name, callback) => void (hooks[name] = callback)
  await create(config).setup({
    location: { directory: "/" },
    tool: { hook },
    mcp: { transform: async (edit) => edit({ get: (name) => mcp[name], set: (name, value) => (mcp[name] = value) }) },
    event: {
      async *subscribe() {
        yield await next
      },
    },
    session: {
      hook,
      get: async () => ({ location: { directory: "/" }, ...session }),
      instructions: {
        entry: {
          put: async ({ key, value }) => void (entries[key] = value),
          remove: async ({ key }) => void delete entries[key],
        },
      },
    },
  })
  const prompt = (id, text = "hello") => hooks.prompt({ sessionID: "ses_1", messageID: id, prompt: { text } })
  return { hooks, entries, mcp, prompt, emit }
}

const deny = `echo '{"hookSpecificOutput":{"permissionDecision":"deny","permissionDecisionReason":"no"}}'`

test("maps OpenCode calls to Claude Code calls", () => {
  assert.deepEqual(toClaudeCalls("shell", { command: "ls" }, "/w"), [
    { tool_name: "Bash", tool_input: { command: "ls" } },
  ])
  assert.equal(toClaudeCalls("write", { path: "a/../b" }, "/w")[0].tool_input.file_path, "/w/b")
  const patchText = "*** Begin Patch\n*** Update File: a\n*** Move to: /v/b\n@@\n-x\n+y\n*** Add File: c\n+z\n*** End Patch"
  assert.deepEqual(
    toClaudeCalls("patch", { patchText }, "/w").map((call) => call.tool_input.file_path),
    ["/w/a", "/v/b", "/w/c"],
  )
})

test("PreToolUse blocks on deny and exit 2, only for matching tools", async () => {
  const plugins = [
    claudePlugin({
      PreToolUse: [
        { matcher: "Edit|Write", hooks: [command(deny)] },
        { matcher: "Bash", hooks: [command("grep -q secret && { echo leak >&2; exit 2; }; exit 0")] },
      ],
    }),
  ]
  const { hooks } = await load({ plugins })
  const call = (tool, input) => hooks["execute.before"]({ sessionID: "ses_1", tool, input })
  await assert.rejects(call("write", { path: "/x" }), /^Error: no$/)
  await assert.rejects(call("patch", { patchText: "*** Add File: x" }), /^Error: no$/)
  await assert.rejects(call("shell", { command: "cat secret" }), /^Error: leak$/)
  await call("shell", { command: "ls" })
  await call("read", { path: "/x" })
})

test("a crashing or hanging hook doesn't block", async () => {
  const hooks = [command("exit 1"), command("sleep 30", { timeout: 0.1 }), command("/nonexistent", { args: [] })]
  const loaded = await load({ plugins: [claudePlugin({ PreToolUse: [{ hooks }] })] })
  await loaded.hooks["execute.before"]({ sessionID: "ses_1", tool: "shell", input: { command: "ls" } })
})

test("SessionStart runs once, UserPromptSubmit every time", async () => {
  const plugins = [
    claudePlugin({
      SessionStart: [{ matcher: "startup|resume", hooks: [command("echo", { args: ["${CLAUDE_PLUGIN_ROOT}"] })] }],
      UserPromptSubmit: [{ hooks: [command(`echo '{"hookSpecificOutput":{"additionalContext":"recalled"}}'`)] }],
    }),
  ]
  const { entries, prompt } = await load({ plugins })
  await prompt("msg_A")
  assert.deepEqual(entries, { "claude-hooks.session-start": plugins[0], "claude-hooks.prompt.msg_a": "recalled" })
  delete entries["claude-hooks.session-start"]
  await prompt("msg_B")
  assert.deepEqual(Object.keys(entries), ["claude-hooks.prompt.msg_a", "claude-hooks.prompt.msg_b"])
})

test("subagent sessions skip the prompt hooks", async () => {
  const plugins = [claudePlugin({ SessionStart: [{ hooks: [command("echo hi")] }] })]
  const { entries, prompt } = await load({ plugins }, { parentID: "ses_0" })
  await prompt("msg_A")
  assert.deepEqual(entries, {})
})

test("Stop warnings reach the session", async () => {
  const plugins = [claudePlugin({ Stop: [{ hooks: [command(`echo '{"systemMessage":"recover"}'`), command("echo chatter")] }] })]
  const { entries, prompt, emit } = await load({ plugins })
  await prompt("msg_A")
  emit({ data: { sessionID: "ses_1" } })
  for (let i = 0; i < 100 && !entries["claude-hooks.stop"]; i++) await new Promise((r) => setTimeout(r, 20))
  assert.equal(entries["claude-hooks.stop"], "recover")
})

test("{file:} values are read at load time; an unreadable one drops the server", async () => {
  const dir = mkdtempSync(join(tmpdir(), "bridge-"))
  writeFileSync(join(dir, "token"), "s3cret\n")
  const { mcp } = await load({
    mcpServers: {
      remote: { type: "remote", url: "https://x", headers: { Authorization: `Bearer {file:${dir}/token}` } },
      local: { type: "local", command: ["x"], environment: { TOKEN: `{file:${dir}/token}`, PLAIN: "p" } },
      broken: { type: "remote", url: "https://y", headers: { Authorization: `Bearer {file:${dir}/missing}` } },
    },
  })
  assert.equal(mcp.remote.headers.Authorization, "Bearer s3cret")
  assert.deepEqual(mcp.local.environment, { TOKEN: "s3cret", PLAIN: "p" })
  assert.equal(mcp.broken, undefined)
})

const message = (role, text) => ({ role, content: [{ type: "text", text }] })
const structured = "This is your last step: only structured_output will run. Call structured_output now with your result."

test("the step-limit prompt is sent as a user message, without hooks too", async () => {
  const { hooks } = await load({})
  for (const text of [
    "CRITICAL - MAXIMUM STEPS REACHED\n\nThe maximum number of steps allowed for this task has been reached.",
    "This is your last step: tools won't run. Reply with what you did, what's left, and what to do next.",
    structured,
  ]) {
    const before = [message("user", "go"), { role: "tool", content: [] }]
    const event = { messages: [...before, message("assistant", text)] }
    hooks.context(event)
    assert.deepEqual(event.messages, [...before, message("user", text)])
  }
})

test("every other request is left as it is", async () => {
  const { hooks } = await load({})
  const prompt = "CRITICAL - MAXIMUM STEPS REACHED"
  const call = { type: "tool-call", id: "call_1", name: "read", input: {} }
  for (const messages of [
    [message("assistant", "Done.")],
    [message("assistant", `OpenCode says "${prompt}" at the limit.`)],
    [message("assistant", `It said: ${structured}`)],
    [{ ...message("assistant", prompt), id: "msg_1" }],
    [{ role: "assistant", content: [{ type: "text", text: prompt }, call] }],
    [{ role: "assistant", content: [call] }],
    [message("assistant", prompt), { role: "tool", content: [] }],
    [message("assistant", prompt), message("user", "go on")],
    [],
    [null],
    [{ role: "assistant" }],
    [{ role: "assistant", content: prompt }],
    [{ role: "assistant", content: [] }],
    [{ role: "assistant", content: [null] }],
    [{ role: "assistant", content: [{ type: "text" }] }],
  ]) {
    const event = { messages: [...messages] }
    hooks.context(event)
    assert.deepEqual(event.messages, messages)
  }
  for (const event of [undefined, {}, { messages: "text" }]) hooks.context(event)
})

test("MCP servers are added without replacing the user's", async () => {
  const server = { type: "local", command: ["theirs"] }
  const { mcp } = await load({ mcpServers: { mine: server, other: server } })
  assert.deepEqual(mcp.mine.command, ["mine"])
  assert.deepEqual(mcp.other, server)
})
