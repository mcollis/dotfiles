import { test } from "node:test"
import assert from "node:assert/strict"
import { mkdtemp, readdir, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import path from "node:path"
import { createEnsurer, type Deps } from "../plugins/aws-sso-auth.ts"

const MIN = 60_000

async function setup(opts: { valid?: boolean; loginFails?: boolean; loginMs?: number; expiresInMs?: number } = {}) {
  const dir = await mkdtemp(path.join(tmpdir(), "aws-sso-auth-"))
  const state = {
    valid: opts.valid ?? false,
    logins: 0,
    checks: 0,
    loginArgs: [] as string[],
    now: 1_000_000,
    alive: new Set<number>(),
    onSleep: () => {},
  }
  const run: Deps["run"] = async (cmd, args) => {
    if (cmd !== "aws") throw Object.assign(new Error("not found"), { code: "ENOENT" })
    if (args[0] === "configure" && args[1] === "export-credentials") {
      state.checks++
      if (!state.valid) throw new Error("expired")
      const expiration = opts.expiresInMs && { Expiration: new Date(state.now + opts.expiresInMs).toISOString() }
      return { stdout: JSON.stringify(expiration || {}) }
    }
    if (args[0] === "configure" && args[1] === "get") return { stdout: "Bedrock\n" }
    if (args[0] === "sso" && args[1] === "login") {
      state.logins++
      state.loginArgs = args
      await new Promise((r) => setTimeout(r, opts.loginMs ?? 20))
      if (opts.loginFails) throw new Error("canceled")
      state.valid = true
      return { stdout: "" }
    }
    throw new Error(`unexpected ${args.join(" ")}`)
  }
  const deps = (pid = 100, platform: NodeJS.Platform = "darwin"): Deps => ({
    run,
    dir,
    env: { AWS_PROFILE: "p" },
    pid,
    now: () => state.now,
    sleep: async (ms) => {
      state.now += ms
      state.onSleep()
      await new Promise((r) => setTimeout(r, 1))
    },
    platform,
    isAlive: (p) => p === pid || state.alive.has(p),
    log: () => {},
  })
  return { dir, state, deps }
}

test("does nothing when credentials are already valid", async () => {
  const t = await setup({ valid: true })
  await createEnsurer(t.deps())()
  assert.equal(t.state.logins, 0)
})

test("concurrent instances start only one login", async () => {
  const t = await setup()
  for (const pid of [1, 2, 3]) t.state.alive.add(pid)
  await Promise.all([createEnsurer(t.deps(1)), createEnsurer(t.deps(2)), createEnsurer(t.deps(3))].map((e) => e()))
  assert.equal(t.state.logins, 1)
  assert.deepEqual(
    (await readdir(t.dir)).filter((f) => f.endsWith(".lock")),
    [],
  )
})

test("re-checks credentials after taking the lock", async () => {
  const t = await setup()
  let checks = 0
  const deps = t.deps()
  const run = deps.run
  deps.run = async (cmd, args, o) => {
    if (args[1] === "export-credentials" && ++checks === 2) t.state.valid = true
    return run(cmd, args, o)
  }
  await createEnsurer(deps)()
  assert.equal(t.state.logins, 0)
})

test("a failed login blocks retries until the cooldown passes", async () => {
  const t = await setup({ loginFails: true })
  await createEnsurer(t.deps())()
  await createEnsurer(t.deps())()
  assert.equal(t.state.logins, 1)
  t.state.now += 1 * MIN
  await createEnsurer(t.deps())()
  assert.equal(t.state.logins, 1)
  t.state.now += 2 * MIN
  await createEnsurer(t.deps())()
  assert.equal(t.state.logins, 2)
})

test("waits for a live lock holder instead of starting a second login", async () => {
  const t = await setup()
  await createEnsurer(t.deps())() // creates the directory and finishes a login
  t.state.valid = false
  t.state.logins = 0
  t.state.alive.add(999)
  const key = await keyFile(t)
  await writeFile(key, JSON.stringify({ pid: 999, startedAt: t.state.now, token: "x" }))
  let sleeps = 0
  t.state.onSleep = () => {
    if (++sleeps === 3) t.state.valid = true
  }
  await createEnsurer(t.deps())()
  assert.equal(sleeps, 3)
  assert.equal(t.state.logins, 0)
})

test("skips export-credentials until close to expiry", async () => {
  const t = await setup({ valid: true, expiresInMs: 60 * MIN })
  const ensure = createEnsurer(t.deps())
  await ensure()
  t.state.now += 40 * MIN
  await ensure()
  assert.equal(t.state.checks, 1)
  t.state.now += 6 * MIN
  await ensure()
  assert.equal(t.state.checks, 2)
})

test("login args depend on the platform", async () => {
  const linux = await setup()
  await createEnsurer(linux.deps(100, "linux"))()
  assert.deepEqual(linux.state.loginArgs, ["sso", "login", "--redirect-port", "29481", "--profile", "p"])
  const darwin = await setup()
  await createEnsurer(darwin.deps(100, "darwin"))()
  assert.deepEqual(darwin.state.loginArgs, ["sso", "login", "--profile", "p"])
})

test("recovers a lock left by a dead process", async () => {
  const t = await setup()
  await createEnsurer(t.deps())()
  t.state.valid = false
  t.state.logins = 0
  const key = await keyFile(t)
  await writeFile(key, JSON.stringify({ pid: 999, startedAt: t.state.now, token: "x" }))
  await createEnsurer(t.deps())()
  assert.equal(t.state.logins, 1)
})

test("recovers a lock older than the login timeout", async () => {
  const t = await setup()
  await createEnsurer(t.deps())()
  t.state.valid = false
  t.state.logins = 0
  t.state.alive.add(999)
  const key = await keyFile(t)
  await writeFile(key, JSON.stringify({ pid: 999, startedAt: t.state.now - 6 * MIN, token: "x" }))
  await createEnsurer(t.deps())()
  assert.equal(t.state.logins, 1)
})

test("missing aws CLI is ignored", async () => {
  const t = await setup()
  const deps = t.deps()
  deps.run = async () => {
    throw Object.assign(new Error("spawn aws ENOENT"), { code: "ENOENT" })
  }
  await createEnsurer(deps)()
  assert.equal(t.state.logins, 0)
})

// The lock path is derived from a hash, so learn it by observing a login in flight.
async function keyFile(t: Awaited<ReturnType<typeof setup>>) {
  let found = ""
  const deps = t.deps(4242)
  const run = deps.run
  deps.run = async (cmd, args, o) => {
    if (args[0] === "sso") {
      found = (await readdir(t.dir)).find((f) => f.endsWith(".lock")) ?? ""
    }
    return run(cmd, args, o)
  }
  const valid = t.state.valid
  const logins = t.state.logins
  t.state.valid = false
  await createEnsurer(deps)()
  t.state.valid = valid
  t.state.logins = logins
  return path.join(t.dir, found)
}
