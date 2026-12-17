import { Plugin } from "@opencode/plugin"
import { execFile } from "node:child_process"
import { createHash, randomUUID } from "node:crypto"
import { link, mkdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises"
import { homedir } from "node:os"
import path from "node:path"
import { promisify } from "node:util"

/**
 * Ensures an AWS SSO session is active before OpenCode sends a request to the
 * built-in amazon-bedrock provider. That provider reads credentials via the
 * standard AWS credential chain and refreshes short-lived credentials on its
 * own, but it has no way to run `aws sso login` when the underlying SSO
 * session itself has expired.
 *
 * The check runs on each `model.request`, and the credentials' `Expiration`
 * is cached in memory so `aws` is only spawned again close to expiry.
 *
 * Plugin reloads and concurrent OpenCode processes each get their own module
 * state, so de-duplication lives on disk: one login per SSO session at a
 * time (other processes wait for it), and a cooldown after a failed or
 * abandoned login so a broken session can't open a browser tab on every
 * request. On Linux, login uses a fixed `--redirect-port` so the callback can
 * be forwarded to a browser on another machine.
 */

const CHECK_TIMEOUT_MS = 30_000
const LOGIN_TIMEOUT_MS = 5 * 60_000
const LOCK_STALE_MS = LOGIN_TIMEOUT_MS + 30_000
const COOLDOWN_MS = 2 * 60_000
const REFRESH_MARGIN_MS = 15 * 60_000
const LOCK_POLL_MS = 1_000
const LINUX_REDIRECT_PORT = "29481"

type Run = (cmd: string, args: string[], opts: { timeout: number }) => Promise<{ stdout?: unknown } | unknown>

export interface Deps {
  run: Run
  dir: string
  env: NodeJS.ProcessEnv
  pid: number
  now: () => number
  sleep: (ms: number) => Promise<void>
  platform: NodeJS.Platform
  isAlive: (pid: number) => boolean
  log: (msg: string) => void
}

function isAlive(pid: number) {
  try {
    process.kill(pid, 0)
    return true
  } catch (err) {
    return (err as NodeJS.ErrnoException).code === "EPERM"
  }
}

export function defaultDeps(): Deps {
  const state = process.env.XDG_STATE_HOME ?? path.join(homedir(), ".local", "state")
  return {
    run: promisify(execFile) as Run,
    dir: path.join(state, "opencode", "aws-sso-auth"),
    env: process.env,
    pid: process.pid,
    now: Date.now,
    sleep: (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
    platform: process.platform,
    isAlive,
    log: (msg) => console.error(`[aws-sso-auth] ${msg}`),
  }
}

const code = (err: unknown) => (err as NodeJS.ErrnoException).code

function parseExpiration(out: unknown): number {
  try {
    const { Expiration } = JSON.parse(String((out as { stdout?: unknown })?.stdout ?? ""))
    return Date.parse(Expiration) || 0
  } catch {
    return 0
  }
}

async function sessionKey(deps: Deps, profileArgs: string[]): Promise<string> {
  let session = ""
  try {
    const out = (await deps.run("aws", ["configure", "get", "sso_session", ...profileArgs], {
      timeout: CHECK_TIMEOUT_MS,
    })) as { stdout?: unknown }
    session = String(out?.stdout ?? "").trim()
  } catch {}
  const id = [deps.env.AWS_CONFIG_FILE ?? "~/.aws/config", session || deps.env.AWS_PROFILE || "default"].join("\0")
  return createHash("sha256").update(id).digest("hex").slice(0, 16)
}

async function inCooldown(deps: Deps, file: string): Promise<boolean> {
  try {
    const failedAt = Number(await readFile(file, "utf8"))
    return Number.isFinite(failedAt) && deps.now() - failedAt < COOLDOWN_MS
  } catch {
    return false
  }
}

async function isStale(deps: Deps, file: string, raw: string): Promise<boolean> {
  try {
    const held = JSON.parse(raw) as { pid: number; startedAt: number }
    return !deps.isAlive(held.pid) || deps.now() - held.startedAt > LOCK_STALE_MS
  } catch {
    // A holder may be mid-write; only an old unreadable file is abandoned.
    const info = await stat(file).catch(() => undefined)
    return !!info && deps.now() - info.mtimeMs > LOCK_STALE_MS
  }
}

// Move the stale file aside before deleting so a lock created by someone else
// in the meantime is never removed; put it back if that happened.
async function reclaimIfStale(deps: Deps, file: string): Promise<boolean> {
  let raw: string
  try {
    raw = await readFile(file, "utf8")
  } catch (err) {
    return code(err) === "ENOENT"
  }
  if (!(await isStale(deps, file, raw))) return false
  const aside = `${file}.${randomUUID()}.stale`
  try {
    await rename(file, aside)
  } catch (err) {
    return code(err) === "ENOENT"
  }
  const moved = await readFile(aside, "utf8").catch(() => undefined)
  if (moved !== raw) await link(aside, file).catch(() => {})
  await rm(aside, { force: true })
  return moved === raw
}

async function acquireLock(deps: Deps, file: string): Promise<(() => Promise<void>) | undefined> {
  const token = randomUUID()
  const body = JSON.stringify({ pid: deps.pid, startedAt: deps.now(), token })
  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      await writeFile(file, body, { flag: "wx" })
      return async () => {
        const current = await readFile(file, "utf8").catch(() => "")
        if (current === body) await rm(file, { force: true })
      }
    } catch (err) {
      if (code(err) !== "EEXIST") throw err
      if (!(await reclaimIfStale(deps, file))) return undefined
    }
  }
  return undefined
}

export function createEnsurer(deps: Deps) {
  let validUntilMs = 0

  async function hasValidCredentials(profileArgs: string[]): Promise<boolean> {
    try {
      const out = await deps.run("aws", ["configure", "export-credentials", ...profileArgs], {
        timeout: CHECK_TIMEOUT_MS,
      })
      validUntilMs = parseExpiration(out)
      return true
    } catch (err) {
      if (code(err) === "ENOENT") throw err
      validUntilMs = 0
      return false
    }
  }

  // Another process holds the login lock: wait for it to finish, then either
  // see its result or take the lock ourselves if it was released without one.
  async function waitForLock(lock: string, cooldown: string, profileArgs: string[]) {
    const deadline = deps.now() + LOGIN_TIMEOUT_MS
    while (deps.now() < deadline) {
      await deps.sleep(LOCK_POLL_MS)
      if (await hasValidCredentials(profileArgs)) return
      if (await inCooldown(deps, cooldown)) return
      const release = await acquireLock(deps, lock)
      if (release) return release
    }
  }

  async function ensureSession() {
    if (deps.now() < validUntilMs - REFRESH_MARGIN_MS) return
    const profile = deps.env.AWS_PROFILE
    const profileArgs = profile ? ["--profile", profile] : []
    try {
      if (await hasValidCredentials(profileArgs)) return
      await mkdir(deps.dir, { recursive: true })
      const key = path.join(deps.dir, await sessionKey(deps, profileArgs))
      const cooldown = `${key}.cooldown`
      if (await inCooldown(deps, cooldown)) return

      const lock = `${key}.lock`
      const release = (await acquireLock(deps, lock)) ?? (await waitForLock(lock, cooldown, profileArgs))
      if (!release) return
      try {
        // Another instance may have finished (or failed) while we waited on the lock.
        if (await hasValidCredentials(profileArgs)) return
        if (await inCooldown(deps, cooldown)) return
        const redirect = deps.platform === "linux" ? ["--redirect-port", LINUX_REDIRECT_PORT] : []
        try {
          await deps.run("aws", ["sso", "login", ...redirect, ...profileArgs], { timeout: LOGIN_TIMEOUT_MS })
        } catch (err) {
          if (code(err) === "ENOENT") throw err
          await writeFile(cooldown, String(deps.now()))
          deps.log(`sso login failed: ${err}`)
          return
        }
        if (!(await hasValidCredentials(profileArgs))) await writeFile(cooldown, String(deps.now()))
      } finally {
        await release()
      }
    } catch (err) {
      if (code(err) === "ENOENT") return
      deps.log(`sso check failed: ${err}`)
    }
  }

  let ensured: Promise<void> | undefined
  return function ensureOnce() {
    ensured ??= ensureSession().finally(() => {
      ensured = undefined
    })
    return ensured
  }
}

export default Plugin.define({
  id: "aws-sso-auth",
  async setup(ctx) {
    const ensureOnce = createEnsurer(defaultDeps())
    const hook = await ctx.session.hook("model.request", () => ensureOnce(), { providerID: "amazon-bedrock" })
    return () => hook.dispose()
  },
})
