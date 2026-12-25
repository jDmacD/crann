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

// OpenCode skips the permission check for these (anomalyco/opencode#66053):
// packages/core/src/shell/parse.ts, ShellParse.scan. Remove once upstream
// checks it.
const redirected = [
  "cd . >x",
  "cd .>x",
  "cd . >> x",
  "cd . >| x",
  "cd . &> x",
  "cd . &>> x",
  "cd . >& x",
  "cd . 1>x",
  "cd . {fd}>x",
  "cd . <>x",
  "cd missing 2>x",
  ">x cd .",
  "2>x cd missing",
  "cd >x .",
  "FOO=1 cd . >x",
  "! cd . >x",
  "cd . 2>\\dev\\null",
  "pushd . >x",
  "popd >x",
  "chdir . >x",
  "push-location . >x",
  "set-location . >x",
  "cd . >x && ls",
  "ls; cd . >x",
  "ls || cd . >x",
  "ls | cd . >x",
  "true & cd . >x",
  "ls\ncd . >x",
  "(cd . >x)",
  "{ cd . >x; }",
  "echo $(cd . >x)",
  'echo "$(cd . >x)"',
  "echo `cd . >x`",
  "if true; then cd . >x; fi",
  "for a in 1; do cd . >x; done",
  "case a in a) cd . >x;; esac",
  "f() { cd . >x; }; f",
  "function f { cd . >x }",
  "repeat 2 cd . >x",
  'cd "a;b" >x',
  "cd 'a b' >x",
  "cd $HOME >x",
  "cd . \\\n>x",
  "c\\\nd . >x",
  "cd . <<EOF >x\nEOF",
  "# don't\ncd . >x",
  "cat <<EOF\ndon't\nEOF\ncd . >x",
  "(( a << 2 ))\ncd . >x",
  "echo ${x:- #}; cd . >x",
  "echo $((#a)); cd . >x",
]

// No redirect of their own on a directory command, or one that writes nothing,
// or a group's, which OpenCode does check.
const untouched = [
  "cd x",
  "cd x 2>/dev/null",
  "cd x >/dev/null 2>&1",
  "cd x &>/dev/null",
  "cd x >&2",
  "cd x <input",
  "cd x # back again",
  "cd dir && make 2>&1 | tee log",
  "cd dir && ls >out",
  "cd dir; cat a >b",
  "cd dir\necho hi >f",
  "cd dir | cat >f",
  "(cd dir && make) >log",
  "{ cd .; } >x",
  "echo 'cd . >x'",
  'git commit -m "cd . >x"',
  "grep cd notes >out",
  'cd "$(git rev-parse --show-toplevel 2>/dev/null)" && ls',
  "cat <<EOF >f\ntext\nEOF",
]

test("a redirect on a directory command is refused, without hooks and in subagents", async () => {
  const { hooks } = await load({}, { parentID: "ses_0" })
  const call = (command) => hooks["execute.before"]({ sessionID: "ses_1", tool: "shell", input: { command } })
  for (const command of redirected) await assert.rejects(call(command), /Drop the redirect/, command)
  for (const command of untouched) await assert.doesNotReject(call(command), command)
})

test("the redirect guard fails closed", async () => {
  const { hooks } = await load({})
  await assert.rejects(hooks["execute.before"]({ sessionID: "ses_1", tool: "shell", input: {} }), /check failed/)
})

test("a here-document line that reads as cd with a redirect is refused on purpose", async () => {
  // It is only text to the shell, but skipping bodies alone could be fooled.
  const { hooks } = await load({})
  const input = { command: "cat <<EOF >f\ncd . >x\nEOF" }
  await assert.rejects(hooks["execute.before"]({ sessionID: "ses_1", tool: "shell", input }), /Drop the redirect/)
})

test("a hooks.json that won't load refuses the guarded tools and keeps the rest", async () => {
  const unparsable = claudePlugin({})
  writeFileSync(join(unparsable, "hooks/hooks.json"), "{")
  const notAList = claudePlugin({ PreToolUse: {} })
  const badMatcher = claudePlugin({ PreToolUse: [{ matcher: "(", hooks: [command("true")] }] })
  const good = claudePlugin({
    PreToolUse: [{ matcher: "Read", hooks: [command(deny)] }],
    SessionStart: [{ hooks: [command("echo hi")] }],
  })
  const server = { type: "local", command: ["x"] }
  for (const bad of [unparsable, notAList, badMatcher]) {
    const { hooks, entries, mcp, prompt } = await load({ plugins: [bad, good], mcpServers: { other: server } })
    const call = (tool, input = {}) => hooks["execute.before"]({ sessionID: "ses_1", tool, input })
    for (const tool of ["shell", "edit", "write", "patch", "apply_patch"])
      await assert.rejects(
        call(tool, { command: "ls" }),
        (error) => error.message.includes(join(bad, "hooks/hooks.json")) && /outside OpenCode/.test(error.message),
        tool,
      )
    await call("glob")
    await call("grep")
    await assert.rejects(call("read", { path: "/x" }), /^Error: no$/)
    await prompt("msg_A")
    assert.equal(entries["claude-hooks.session-start"], "hi")
    assert.deepEqual(mcp.other, server)
  }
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

const reminders = {
  captain: {
    levels: [
      { tokens: 150000, text: "soon {tokens}" },
      { tokens: 300000, text: "now {tokens}" },
    ],
    repeat: 100000,
  },
}

// Loads the plugin with a fake event stream and records what it stores.
// `send` resolves once the plugin has finished with the event.
async function watch({ session = { agent: "captain" }, plugin, put } = {}) {
  const calls = []
  let pull
  let waiting = () => {}
  const stream = {
    [Symbol.asyncIterator]: () => ({
      next: () => new Promise((resolve) => ((pull = resolve), waiting())),
    }),
  }
  const hooks = {}
  plugin ??= create({ contextReminders: reminders })
  await plugin.setup({
    location: { directory: "/" },
    tool: { hook: async (name, callback) => void (hooks[name] = callback) },
    event: { subscribe: () => stream },
    session: {
      hook: async (name, callback) => void (hooks[name] = callback),
      get: async () => {
        if (session instanceof Error) throw session
        return session
      },
      instructions: {
        entry: {
          put: put ?? (async ({ key, value }) => void calls.push([key, value])),
          remove: async ({ key }) => void calls.push([key, null]),
        },
      },
    },
  })
  const send = (type, data) =>
    new Promise((resolve) => {
      waiting = resolve
      pull({ done: false, value: { type, data: { sessionID: "ses_1", ...data } } })
    })
  // Most of it cached, as in a real long session.
  const step = (size) =>
    send("session.step.ended", { tokens: { input: 1, output: 9e9, cache: { read: size - 1001, write: 1000 } } })
  // The reminders stored since the last call: the text's first word and figure.
  const took = () =>
    calls.splice(0).map(([key, value]) => {
      assert.equal(key, "context-size")
      return value?.replace("System reminder (automatic, not a message from the user): ", "") ?? "removed"
    })
  return { hooks, send, step, took, plugin }
}

test("a reminder per level, then per repeat step, and none between", async () => {
  const { step, took } = await watch()
  const sizes = [
    [149999, []],
    [150000, ["soon 150,000"]],
    [150000, []],
    [299999, []],
    [300000, ["now 300,000"]],
    [399999, []],
    [400000, ["now 400,000"]],
    [450000, []],
    [712345, ["now 712,000"]],
    [712345, []],
  ]
  for (const [size, expected] of sizes) {
    await step(size)
    assert.deepEqual(took(), expected, `${size}`)
  }
})

test("levels passed at once send only the highest", async () => {
  const { step, took } = await watch()
  await step(320000)
  assert.deepEqual(took(), ["now 320,000"])
})

test("after compaction the levels start over", async () => {
  const { send, step, took } = await watch()
  await step(310000)
  took()
  await send("session.compaction.ended", {})
  assert.deepEqual(took(), ["removed"])
  await step(40000)
  assert.deepEqual(took(), [])
  await step(160000)
  assert.deepEqual(took(), ["soon 160,000"])
})

test("a small drop repeats nothing; a large one forgets the level", async () => {
  const { step, took } = await watch()
  await step(150000)
  took()
  await step(140000)
  await step(151000)
  assert.deepEqual(took(), [])
  await step(100000)
  assert.deepEqual(took(), ["removed"])
  await step(150000)
  assert.deepEqual(took(), ["soon 150,000"])
})

test("only the named agents, only main sessions", async () => {
  for (const session of [{ agent: "build" }, {}, { agent: "captain", parentID: "ses_0" }]) {
    const { step, took } = await watch({ session })
    await step(500000)
    assert.deepEqual(took(), [], JSON.stringify(session))
  }
})

test("the step's agent counts where the session records none", async () => {
  const { send, step, took } = await watch({ session: {} })
  await send("session.step.started", { agent: "captain" })
  await step(150000)
  assert.deepEqual(took(), ["soon 150,000"])
})

test("missing token data is skipped", async () => {
  const { send, step, took } = await watch()
  for (const tokens of [undefined, {}, { input: 200000 }, { input: 0, cache: { read: 0, write: 0 } }])
    await send("session.step.ended", { tokens })
  assert.deepEqual(took(), [])
  await step(150000)
  assert.deepEqual(took(), ["soon 150,000"])
})

test("a failure is logged, and the next step tries again", async () => {
  const stored = []
  const put = async ({ value }) => {
    stored.push(value)
    if (stored.length === 1) throw new Error("no database")
  }
  const { step } = await watch({ put })
  await step(150000)
  await step(150000)
  await step(150000)
  assert.equal(stored.length, 2)
  const broken = await watch({ session: new Error("gone") })
  await broken.step(150000)
  await broken.step(150000)
  assert.deepEqual(broken.took(), [])
})

test("copies of the plugin in other Locations don't repeat a reminder", async () => {
  const first = await watch()
  const second = await watch({ plugin: first.plugin })
  await first.step(150000)
  await second.step(150000)
  assert.deepEqual([...first.took(), ...second.took()], ["soon 150,000"])
})

test("the reminder edits no request and adds no other hook", async () => {
  const { hooks, step } = await watch()
  assert.deepEqual(Object.keys(hooks).sort(), ["context", "execute.before"])
  const messages = [message("user", "go"), message("assistant", "Done."), message("system", "earlier")]
  const before = JSON.stringify(messages)
  for (const size of [150000, 300000]) {
    await step(size)
    hooks.context({ messages })
    assert.equal(JSON.stringify(messages), before)
  }
})

test("MCP servers are added without replacing the user's", async () => {
  const server = { type: "local", command: ["theirs"] }
  const { mcp } = await load({ mcpServers: { mine: server, other: server } })
  assert.deepEqual(mcp.mine.command, ["mine"])
  assert.deepEqual(mcp.other, server)
})
