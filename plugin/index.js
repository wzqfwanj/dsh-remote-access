/**
 * Remote access — Host half.
 *
 * Keeps two long-lived processes alive for this machine:
 *
 * 1. `relay/relay.py` on `127.0.0.1:<localPort>`. It forwards to the DSH Web
 *    GUI that this Host already serves and injects the browser-session cookie,
 *    so a remote browser does not need the launch token printed by `dsh web`.
 * 2. `ssh -N -R 127.0.0.1:<remotePort>:127.0.0.1:<localPort> <sshHost>`. It
 *    publishes that relay on a jump host, where a reverse proxy terminates TLS
 *    and adds the `X-Dsh-Relay-Key` header the relay verifies.
 *
 * The plugin is deliberately non-destructive: when a relay already listens on
 * `localPort`, or the jump host already forwards `remotePort`, it adopts that
 * process and only monitors it. That lets the shell watchdog in this repository
 * keep running side by side without starting duplicates.
 */

import { spawn } from 'node:child_process'
import { randomBytes } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { connect } from 'node:net'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

/** Package root, resolved so the bundled relay survives any install location. */
const PACKAGE_DIR = fileURLToPath(new URL('.', import.meta.url))
const RELAY_SCRIPT = join(PACKAGE_DIR, 'relay', 'relay.py')
const DEFAULT_DATA_DIR = join(homedir(), '.dsh', 'remote-access')
const KEY_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'

/** Loader entry name for diagnostics. */
export const name = 'remote-access'

/**
 * Validate the row configuration, filling every omission with its default.
 * @param raw - the Loader row's `config`, possibly absent.
 * @returns the effective options.
 */
function normalize(raw) {
  const config = raw !== null && typeof raw === 'object' ? raw : {}
  const text = (value, fallback) => (
    typeof value === 'string' && value.trim() !== '' ? value.trim() : fallback
  )
  const port = (value, fallback) => (
    Number.isInteger(value) && value > 0 && value <= 65535 ? value : fallback
  )
  return {
    sshHost: text(config.sshHost, ''),
    localPort: port(config.localPort, 3080),
    remotePort: port(config.remotePort, 3080),
    pythonExe: text(config.pythonExe, 'python'),
    dataDir: text(config.dataDir, DEFAULT_DATA_DIR),
    credentialsFile: text(config.credentialsFile, join(homedir(), '.dsh', '.credentials.yaml')),
    publicUrl: text(config.publicUrl, ''),
    startRelay: config.startRelay !== false,
    startTunnel: config.startTunnel !== false,
    healthIntervalMs: Number.isInteger(config.healthIntervalMs) && config.healthIntervalMs >= 2000
      ? config.healthIntervalMs
      : 20000,
  }
}

/**
 * Register the relay and tunnel supervisors for this Host's lifetime.
 * @param ctx - Host plugin context.
 * @param config - the Loader row's configuration (see README for the keys).
 */
export function apply(ctx, config) {
  const options = normalize(config)
  if (!options.startRelay && !options.startTunnel) {
    console.log('[remote-access] both halves are disabled; nothing to supervise')
    return
  }

  const dataDir = options.dataDir
  const portFile = join(dataDir, 'desktop-web-port.txt')
  const keyFile = join(dataDir, 'relay-key.txt')

  let relayChild = null
  let tunnelChild = null
  let adoptedRelay = false
  let adoptedTunnel = false
  let timer = null
  let ticking = false
  let disposed = false
  let writtenPort = 0

  const log = (...parts) => {
    try {
      console.log('[remote-access]', ...parts)
    } catch (_error) {
      /* logging is best effort */
    }
  }

  try {
    mkdirSync(dataDir, { recursive: true })
  } catch (error) {
    log('cannot create the data directory', dataDir, String(error))
  }

  /**
   * Read or create the shared relay key. The reverse proxy must send the same
   * value as `X-Dsh-Relay-Key`; the relay refuses every other request.
   * @returns the key, or an empty string when the file cannot be prepared.
   */
  const ensureKey = () => {
    try {
      if (existsSync(keyFile)) {
        const stored = readFileSync(keyFile, 'utf8').trim()
        if (stored !== '') return stored
      }
      const bytes = randomBytes(40)
      let key = ''
      for (const byte of bytes) key += KEY_ALPHABET[byte % KEY_ALPHABET.length]
      writeFileSync(keyFile, key, 'ascii')
      log('created a relay key at', keyFile, '— configure the reverse proxy to send it as X-Dsh-Relay-Key')
      return key
    } catch (error) {
      log('cannot read or create the relay key:', String(error))
      return ''
    }
  }

  /**
   * Publish the Host's current Web port for the relay. The relay re-reads this
   * file when its mtime changes, so a port change (desktop app restart) is
   * followed without restarting the relay — including an adopted one.
   * @param port - the listening Web port, or 0 when unknown.
   */
  const writePortFile = port => {
    if (port <= 0 || port === writtenPort) return
    try {
      writeFileSync(portFile, `${port}\n`, 'utf8')
      writtenPort = port
    } catch (error) {
      log('cannot write the port file:', String(error))
    }
  }

  /** @returns this Host's Web GUI port, or 0 when no Web server is mounted. */
  const targetPort = () => {
    try {
      const server = ctx.get('webServer')
      if (server && Number.isInteger(server.port) && server.port > 0) return server.port
    } catch (_error) {
      /* a composition without a Web server cannot publish anything */
    }
    return 0
  }

  /**
   * Probe one loopback port with a short connect attempt.
   * @param port - port to probe.
   * @returns whether the port accepted a connection.
   */
  const probeTcp = port => new Promise(resolve => {
    const socket = connect({ host: '127.0.0.1', port })
    let settled = false
    const finish = value => {
      if (settled) return
      settled = true
      socket.destroy()
      resolve(value)
    }
    socket.setTimeout(800)
    socket.once('connect', () => finish(true))
    socket.once('timeout', () => finish(false))
    socket.once('error', () => finish(false))
  })

  /** Forward a child's output line by line with a stable prefix. */
  const pipeLogs = (child, prefix) => {
    for (const stream of [child.stdout, child.stderr]) {
      if (!stream) continue
      let buffer = ''
      stream.setEncoding('utf8')
      stream.on('data', chunk => {
        buffer += chunk
        let index = buffer.indexOf('\n')
        while (index >= 0) {
          const line = buffer.slice(0, index).trim()
          buffer = buffer.slice(index + 1)
          if (line !== '') log(prefix, line)
          index = buffer.indexOf('\n')
        }
      })
    }
  }

  /**
   * Start the relay against one Host Web port.
   * @param port - the Host Web GUI port to forward to.
   */
  const startRelay = port => {
    const key = ensureKey()
    if (key === '') return
    writePortFile(port)
    const child = spawn(options.pythonExe, [
      RELAY_SCRIPT,
      '--listen-port', String(options.localPort),
      '--port-file', portFile,
      '--key-file', keyFile,
      '--credentials', options.credentialsFile,
    ], { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] })
    relayChild = child
    adoptedRelay = false
    pipeLogs(child, 'relay:')
    child.once('error', error => {
      if (relayChild === child) relayChild = null
      log('relay failed to start:', String(error))
    })
    child.once('exit', (code, signal) => {
      if (relayChild === child) relayChild = null
      log('relay exited', code === null ? String(signal) : code)
    })
    log(`relay listening on 127.0.0.1:${options.localPort} → 127.0.0.1:${port}`)
  }

  /** Start the SSH reverse tunnel that publishes the relay on the jump host. */
  const startTunnel = () => {
    const child = spawn('ssh', [
      '-N',
      '-o', 'BatchMode=yes',
      '-o', 'ExitOnForwardFailure=yes',
      '-o', 'ServerAliveInterval=15',
      '-o', 'ServerAliveCountMax=3',
      '-o', 'ConnectTimeout=15',
      '-o', 'LogLevel=ERROR',
      '-R', `127.0.0.1:${options.remotePort}:127.0.0.1:${options.localPort}`,
      options.sshHost,
    ], { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] })
    tunnelChild = child
    adoptedTunnel = false
    pipeLogs(child, 'ssh:')
    child.once('error', error => {
      if (tunnelChild === child) tunnelChild = null
      log('ssh failed to start:', String(error))
    })
    child.once('exit', (code, signal) => {
      if (tunnelChild === child) tunnelChild = null
      log('ssh exited', code === null ? String(signal) : code)
    })
    log(`reverse tunnel ${options.sshHost} 127.0.0.1:${options.remotePort} → 127.0.0.1:${options.localPort}`)
  }

  /**
   * Run one remote command over SSH and collect its output.
   * @param command - shell command executed by the jump host.
   * @param timeoutMs - how long the whole call may take.
   * @returns stdout text, or null when the call failed or timed out.
   */
  const runRemote = (command, timeoutMs) => new Promise(resolve => {
    const child = spawn('ssh', [
      '-o', 'BatchMode=yes',
      '-o', 'ConnectTimeout=8',
      '-o', 'LogLevel=ERROR',
      options.sshHost,
      command,
    ], { windowsHide: true, stdio: ['ignore', 'pipe', 'ignore'] })
    let output = ''
    let settled = false
    const finish = value => {
      if (settled) return
      settled = true
      resolve(value)
    }
    const watchdog = setTimeout(() => {
      try {
        child.kill()
      } catch (_error) {
        /* already gone */
      }
      finish(null)
    }, timeoutMs)
    if (child.stdout) {
      child.stdout.setEncoding('utf8')
      child.stdout.on('data', chunk => {
        output += chunk
      })
    }
    child.once('error', () => {
      clearTimeout(watchdog)
      finish(null)
    })
    child.once('exit', code => {
      clearTimeout(watchdog)
      finish(code === 0 ? output : null)
    })
  })

  /**
   * Ask the jump host whether this tunnel actually works end to end.
   *
   * Port presence alone is not enough: an sshd session whose ssh client died
   * keeps `remotePort` bound and answers nothing, so a port-only probe reports a
   * healthy tunnel forever and the site stays 502. Request the local relay
   * through the tunnel and require the 200 only a live chain returns.
   * @returns whether the tunnel serves the relay.
   */
  const probeTunnel = async () => {
    const key = ensureKey()
    if (key === '') return false
    const command = "curl -s -o /dev/null -w '%{http_code}' --max-time 8 " +
      `-H 'X-Dsh-Relay-Key: ${key}' http://127.0.0.1:${options.remotePort}/`
    const output = await runRemote(command, 12000)
    return output !== null && output.includes('200')
  }

  /**
   * Release a dead-but-bound remote port: an sshd session whose client is gone
   * still owns the listener, and a new `-R` forward would fail with
   * "remote port forwarding failed".
   * @returns whether a stale session was killed.
   */
  const clearStaleRemote = async () => {
    const command = `pid=$(ss -lntp 2>/dev/null | grep ':${options.remotePort} '` +
      " | grep -o 'pid=[0-9]*' | head -n1 | cut -d= -f2); " +
      'if [ -n "$pid" ]; then kill -9 "$pid" && echo killed:$pid; else echo none; fi'
    const output = await runRemote(command, 12000)
    return output !== null && output.includes('killed:')
  }

  /** One health pass: adopt what already runs, start what is missing. */
  const tick = async () => {
    if (disposed || ticking) return
    ticking = true
    try {
      const port = targetPort()
      writePortFile(port)

      if (options.startRelay) {
        const listening = await probeTcp(options.localPort)
        if (!listening) {
          if (relayChild === null && port > 0) startRelay(port)
        } else if (relayChild === null && !adoptedRelay) {
          adoptedRelay = true
          log(`adopted the relay already serving 127.0.0.1:${options.localPort}`)
        }
      }

      if (options.startTunnel && options.sshHost !== '' && tunnelChild === null) {
        const relayUp = await probeTcp(options.localPort)
        if (relayUp) {
          const published = await probeTunnel()
          if (published) {
            if (!adoptedTunnel) {
              adoptedTunnel = true
              log(`adopted the tunnel already serving 127.0.0.1:${options.remotePort} on ${options.sshHost}`)
            }
          } else {
            // The remote port may still be bound by a session whose ssh client
            // died; release it before asking for a new forward.
            if (await clearStaleRemote()) {
              log(`released the dead session holding 127.0.0.1:${options.remotePort} on ${options.sshHost}`)
            }
            startTunnel()
          }
        }
      }
    } catch (error) {
      log('health check failed:', String(error))
    } finally {
      ticking = false
    }
  }

  if (options.publicUrl !== '') log('public entry:', options.publicUrl)
  void tick()
  if (options.healthIntervalMs > 0) {
    timer = setInterval(() => {
      void tick()
    }, options.healthIntervalMs)
  }

  ctx.effect(() => () => {
    disposed = true
    if (timer !== null) clearInterval(timer)
    timer = null
    for (const child of [relayChild, tunnelChild]) {
      if (child === null) continue
      try {
        child.kill()
      } catch (_error) {
        /* already gone */
      }
    }
    relayChild = null
    tunnelChild = null
  }, 'remote access: relay and tunnel')
}
