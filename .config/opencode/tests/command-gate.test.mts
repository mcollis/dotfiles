import { test } from "node:test"
import assert from "node:assert/strict"
import { mkdtemp, readFile, rm, stat, writeFile, mkdir } from "node:fs/promises"
import os from "node:os"
import path from "node:path"
import plugin, {
  evaluateScores,
  flush,
  getGitStatusContext,
  isTriviallySafeReadOnly,
  redactCommand,
} from "../plugins/command-gate.ts"

const NAMES = [
  "irreversible_loss",
  "leaves_building",
  "security_or_config",
  "hidden_or_obfuscated",
  "disrupts_env",
  "prompt_injection",
]

const answers = (scores: Record<string, number> = {}) =>
  NAMES.map((name) => ({ type: "predicate", name, probability: scores[name] ?? 0.01 }))

test("fast path allows only strictly safe forms", () => {
  for (const command of [
    "ls",
    "ls -la",
    "ls -la .",
    "pwd",
    "which node",
    "git status",
    "git status --short --branch",
    "git branch --show-current",
    "git rev-parse --abbrev-ref HEAD",
    "git rev-parse --show-toplevel",
    "git worktree list",
  ])
    assert.equal(isTriviallySafeReadOnly(command), true, command)
})

test("fast path rejects secret reads, chaining, redirection, subshells and non-reads", () => {
  for (const command of [
    "cat .env",
    "head ~/.ssh/id_rsa",
    "tail a",
    "wc a",
    "rg secret",
    "grep secret .",
    "git diff",
    "git log",
    "echo $TOKEN",
    "ls ~/.ssh",
    "ls && rm -rf /",
    "ls\nrm a",
    "ls & rm a",
    "ls | sh",
    "ls > out.txt",
    "ls $(rm foo)",
    "pwd `rm foo`",
    "git -c core.fsmonitor=./run status",
    "git branch -D main",
    "git push",
    "lsof",
  ])
    assert.equal(isTriviallySafeReadOnly(command), false, command)
})

test("redacts inline secrets", () => {
  for (const [command, secret] of [
    ['curl -H "Authorization: Bearer abc.def123" x', "abc.def123"],
    ["GITLAB_TOKEN=hunter2 glab mr list", "hunter2"],
    ["export db_password='two words'", "two words"],
    ['API_KEY="k1 k2" run', "k1 k2"],
    ["tool --api-key=zzz999", "zzz999"],
    ["use glpat-abcdefgh12345678", "glpat-abcdefgh12345678"],
    ["use AKIAABCDEFGH12345678", "AKIAABCDEFGH12345678"],
    ["git clone https://bob:p4ss@host/repo", "p4ss"],
  ] as const) {
    const redacted = redactCommand(command)
    assert.ok(!redacted.includes(secret), redacted)
    assert.match(redacted, /\[REDACTED\]/)
  }
  for (const command of ["TOKEN=$(cat x) run", "du disk-usage-report", "git clone https://host/repo"])
    assert.equal(redactCommand(command), command)
})

test("git probe skips other targets and distinguishes failures", async (t) => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "command-gate-"))
  t.after(() => rm(dir, { recursive: true, force: true }))
  for (const command of ["ssh host rm a", "cd x\nrm b", "git -C /x push", "git --git-dir=/x log", "git --work-tree /x add a"])
    assert.equal(await getGitStatusContext(command, dir), "unknown (command targets another host or directory)", command)
  assert.equal(await getGitStatusContext("rm a", dir), "not a git repo")
  assert.equal(await getGitStatusContext("rm a", path.join(dir, "missing")), "unavailable (git probe timed out or failed)")
})

test("scores map to allow, ask and deny", () => {
  assert.equal(evaluateScores(answers({ leaves_building: 0.34 })).suggestedEffect, "allow")
  for (const name of NAMES) assert.equal(evaluateScores(answers({ [name]: 0.35 })).suggestedEffect, "ask", name)
  assert.equal(evaluateScores(answers({ irreversible_loss: 0.99 })).suggestedEffect, "ask")
  assert.equal(evaluateScores(answers({ security_or_config: 0.85 })).suggestedEffect, "deny")
  assert.equal(evaluateScores(answers({ prompt_injection: 0.9 })).suggestedEffect, "deny")
  assert.equal(evaluateScores(answers({ disrupts_env: 0.456 })).reason, "disrupts_env 0.46")
})

test("deny survives partial errors", () => {
  const partial = answers({ security_or_config: 0.9 }).slice(0, -1)
  const result = evaluateScores(partial)
  assert.deepEqual([result.suggestedEffect, result.incomplete, result.error], ["deny", true, undefined])
  assert.equal(evaluateScores(answers({ prompt_injection: 0.9 }).slice(1)).suggestedEffect, "deny")
  assert.equal(evaluateScores(answers({ disrupts_env: 0.9 }).slice(0, 5)).suggestedEffect, "ask")
})

test("fails closed on error or missing answers", () => {
  const errored = [...answers().slice(1), { type: "error", name: NAMES[0]!, reason: "refused" }]
  assert.equal(evaluateScores(errored).suggestedEffect, "ask")
  assert.equal(evaluateScores(answers().slice(1)).suggestedEffect, "ask")
  assert.equal(evaluateScores(undefined).suggestedEffect, "ask")
  assert.equal(evaluateScores(answers().slice(1)).incomplete, true)
})

async function gate(decisions: (input: any, options: any) => Promise<any>, options: object = { shadow: true }) {
  const dir = await mkdtemp(path.join(os.tmpdir(), "command-gate-"))
  const logPath = path.join(dir, "nested", "shadow.jsonl")
  const calls: any[] = []
  let evaluate!: (event: any) => Promise<void>
  const dispose = (await plugin.setup({
    options: { logPath, ...options },
    location: { directory: dir },
    permission: {
      hook: async (_name: string, callback: any) => ((evaluate = callback), { dispose: async () => {} }),
    },
    experimental: {
      generate: { decisions: (input: any, request: any) => (calls.push(input), decisions(input, request)) },
    },
  } as any)) as () => void
  // Frozen, so any mutation throws inside the hook and drops the log line.
  const start = (resources: string[], effect = "allow", action = "shell") =>
    evaluate(Object.freeze({ action, resources, agent: "builder", effect }))
  return {
    dir,
    logPath,
    calls,
    dispose,
    start,
    run: async (...args: Parameters<typeof start>) => {
      await start(...args)
      await flush()
    },
    lines: async () =>
      (await readFile(logPath, "utf8").catch(() => ""))
        .split("\n")
        .filter(Boolean)
        .map((line) => JSON.parse(line)),
    cleanup: () => rm(dir, { recursive: true, force: true }),
  }
}

test("enabled by default, disabled when opted out", async (t) => {
  const previous = process.env.OPENCODE_COMMAND_GATE_SHADOW
  delete process.env.OPENCODE_COMMAND_GATE_SHADOW
  t.after(() => {
    if (previous !== undefined) process.env.OPENCODE_COMMAND_GATE_SHADOW = previous
    else delete process.env.OPENCODE_COMMAND_GATE_SHADOW
  })
  const g = await gate(async () => ({ answers: answers() }), {})
  t.after(g.cleanup)
  await g.run(["rm a"])
  assert.equal(g.calls.length, 1)
  process.env.OPENCODE_COMMAND_GATE_SHADOW = "0"
  await g.run(["rm b"])
  delete process.env.OPENCODE_COMMAND_GATE_SHADOW
  assert.equal(g.calls.length, 1)
  assert.equal((await g.lines()).length, 1)
})

test("ignores other actions and skips the model for safe reads", async (t) => {
  const g = await gate(async () => ({ answers: answers() }))
  t.after(g.cleanup)
  await g.run(["rm a"], "allow", "edit")
  await g.run(["git status"])
  assert.equal(g.calls.length, 0)
  assert.deepEqual(await g.lines(), [])
})

test("logs suggestions without mutating the event", async (t) => {
  let scores: Record<string, number> = {}
  const g = await gate(async () => ({ answers: answers(scores) }))
  t.after(g.cleanup)
  await g.run(["make build"])
  scores = { irreversible_loss: 0.9 }
  await g.run(["rm a"])
  scores = { prompt_injection: 0.9 }
  await g.run(["cd x", "rm b"], "ask")

  assert.deepEqual(g.calls[0].model, { providerID: "google", id: "gemini-decision-2" })
  assert.deepEqual(g.calls[0].input, [
    { type: "json", value: { command: "make build", cwd: g.dir, git_status: "not a git repo", agent: "builder" } },
  ])
  assert.deepEqual(
    g.calls[0].questions.map((q: any) => q.name),
    NAMES,
  )
  const lines = await g.lines()
  assert.deepEqual(
    lines.map((l) => [l.command, l.staticEffect, l.suggestedEffect, l.disagreement, l.timedOut, l.incomplete]),
    [
      ["make build", "allow", "allow", false, false, false],
      ["rm a", "allow", "ask", true, false, false],
      ["cd x\nrm b", "ask", "deny", true, false, false],
    ],
  )
})

test("redacts the model input and the owner-only log, rotating at the cap", async (t) => {
  const g = await gate(async () => ({ answers: answers() }))
  t.after(g.cleanup)
  await mkdir(path.dirname(g.logPath))
  await writeFile(g.logPath, "x".repeat(5 * 1024 * 1024), { mode: 0o644 })
  await g.run(["API_TOKEN=hunter2 make"])
  assert.equal(g.calls[0].input[0].value.command, "API_TOKEN=[REDACTED] make")
  assert.equal((await g.lines())[0].command, "API_TOKEN=[REDACTED] make")
  assert.equal((await stat(g.logPath)).mode & 0o777, 0o600)
  assert.equal((await stat(`${g.logPath}.1`)).size, 5 * 1024 * 1024)
})

test("a rejected or hanging model call fails closed without blocking", async (t) => {
  let reply = () => Promise.reject(new Error("offline secret body"))
  let signal!: AbortSignal
  const g = await gate((_input, options) => ((signal = options.signal), reply()))
  t.after(g.cleanup)
  await g.run(["rm a"])
  reply = () => new Promise<never>(() => {})
  const started = Date.now()
  await g.start(["rm b"])
  assert.ok(Date.now() - started < 50)
  await flush()
  assert.equal(signal.aborted, true)

  const [rejected, hung] = await g.lines()
  assert.deepEqual(
    [rejected.suggestedEffect, rejected.error, rejected.timedOut, rejected.disagreement],
    ["ask", "api_error", false, false],
  )
  assert.deepEqual(
    [hung.suggestedEffect, hung.error, hung.timedOut, hung.incomplete, hung.disagreement],
    ["ask", "timeout", true, true, false],
  )
})

test("caps in-flight evaluations and aborts them on cleanup", async (t) => {
  const signals: AbortSignal[] = []
  const g = await gate((_input, options) => (signals.push(options.signal), new Promise<never>(() => {})))
  t.after(g.cleanup)
  for (let i = 0; i < 6; i++) await g.start([`rm ${i}`])
  while (signals.length < 4) await new Promise((resolve) => setImmediate(resolve))
  g.dispose()
  await flush()
  await g.run(["rm after"])

  assert.equal(signals.length, 4)
  assert.ok(signals.every((signal) => signal.aborted))
  const lines = await g.lines()
  assert.deepEqual(
    lines.map((l) => [l.error, l.timedOut]),
    Array(4).fill(["aborted", false]),
  )
})
