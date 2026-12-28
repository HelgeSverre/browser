#!/usr/bin/env node
// Serves local compatibility pages using providers' published public test keys.
// It deliberately records only event names and verification outcomes, never tokens.
import http from 'node:http'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'

const providers = {
  google: {
    name: 'Google reCAPTCHA v2',
    host: '127.0.0.1',
    port: 18464,
    siteKey: '6LeIxAcTAAAAAJcZVRqyHh71UMIEGNQ_MXjiZKhI',
    secret: '6LeIxAcTAAAAAGG-vFI1TnRWxMZNFuojJ4WifJWe',
    api: 'https://www.google.com/recaptcha/api.js',
    verify: 'https://www.google.com/recaptcha/api/siteverify',
    responseField: 'g-recaptcha-response'
  },
  hcaptcha: {
    name: 'hCaptcha',
    // hCaptcha excludes localhost and literal IP addresses in the widget request.
    host: 'localtest.me',
    bindHost: '127.0.0.1',
    port: 18465,
    siteKey: '10000000-ffff-ffff-ffff-000000000001',
    secret: '0x0000000000000000000000000000000000000000',
    api: 'https://js.hcaptcha.com/1/api.js',
    verify: 'https://api.hcaptcha.com/siteverify',
    responseField: 'h-captcha-response'
  }
}

const allowedEvents = new Set([
  'start', 'api', 'rendered', 'frame', 'no-frame', 'frame-loaded', 'executing',
  'callback', 'field-ok', 'field-mismatch', 'widget-error', 'expired',
  'script-error', 'load-error', 'exception'
])

function parseArguments(arguments_) {
  try {
    const { values } = parseArgs({
      args: arguments_, strict: true,
      options: { provider: { type: 'string', default: 'google' }, port: { type: 'string' } }
    })
    const provider = values.provider
    const port = values.port === undefined ? undefined : Number(values.port)
    if (Object.hasOwn(providers, provider) && (port === undefined || (Number.isInteger(port) && port > 0 && port <= 65535))) {
      return { provider, port }
    }
  } catch (_) {
  }
  throw new Error('usage: widget-compat.mjs --provider google|hcaptcha [--port 1-65535]')
}

function page(provider, mode) {
  const apiName = provider === providers.hcaptcha ? 'hcaptcha' : 'grecaptcha'
  return `<!doctype html>
<meta charset="utf-8">
<title>${provider.name} compatibility check</title>
<style>
  body { color: #173057; font: 18px system-ui; margin: 60px auto; width: min(650px, calc(100% - 48px)); }
  nav a { margin-right: 24px; }
  pre { background: #edf4ff; font: 16px ui-monospace, monospace; padding: 18px; white-space: pre-wrap; }
  #slot { margin: 25px 0; }
</style>
<nav><a href="/">Checkbox</a><a href="/?mode=invisible">Invisible</a></nav>
<h1>${provider.name} · ${mode}</h1>
<p>Published test key only. This page does not collect form data or record response tokens.</p>
<form><div id="slot"></div></form><pre id="out"></pre>
<script>
  const out = document.getElementById('out')
  function note(event) {
    out.textContent += event + '\\n'
    fetch('/event', {
      method: 'POST',
      body: new URLSearchParams({ event, elapsed: String(Math.round(performance.now())) })
    }).catch(() => {})
  }
  function complete(response) {
    note('callback')
    const field = document.querySelector('[name="${provider.responseField}"]')
    note(response && field && field.value === response ? 'field-ok' : 'field-mismatch')
    if (!response) return
    fetch('/verify', { method: 'POST', body: response })
      .then((result) => result.text())
      .then((result) => { out.textContent += result + '\\n' })
      .catch(() => note('exception'))
  }
  window.ready = () => {
    note('api')
    try {
      const identifier = ${apiName}.render('slot', {
        sitekey: '${provider.siteKey}', size: '${mode}', callback: complete,
        'error-callback': () => note('widget-error'),
        'expired-callback': () => note('expired')
      })
      note('rendered')
      const frame = document.querySelector('#slot iframe')
      note(frame ? 'frame' : 'no-frame')
      if (frame) frame.addEventListener('load', () => note('frame-loaded'))
      if ('${mode}' === 'invisible') {
        note('executing')
        ${apiName}.execute(identifier)
      }
    } catch (_) { note('exception') }
  }
  addEventListener('error', () => note('script-error'))
  note('start')
</script>
<script src="${provider.api}?onload=ready&render=explicit" async defer onerror="note('load-error')"></script>`
}

function response(serverResponse, status, body, type = 'text/plain') {
  if (serverResponse.destroyed || serverResponse.writableEnded) return
  serverResponse.writeHead(status, {
    'Cache-Control': 'no-store',
    'Content-Type': `${type}; charset=utf-8`,
    'X-Content-Type-Options': 'nosniff'
  })
  serverResponse.end(body)
}

async function body(request) {
  let result = ''
  for await (const chunk of request) result += chunk
  return result
}

export function createServer(provider, options = {}) {
  const port = options.port ?? provider.port
  const log = options.log ?? ((event) => process.stdout.write(`${event}\n`))
  const verify = options.verify ?? (async (token) => {
    const verification = await fetch(provider.verify, {
      method: 'POST',
      body: new URLSearchParams({ secret: provider.secret, response: token }),
      signal: AbortSignal.timeout(15_000)
    })
    const result = await verification.json()
    return { status: verification.status, success: result.success === true }
  })
  const serve = async (request, serverResponse) => {
    const address = server.address()
    const activePort = typeof address === 'object' && address ? address.port : port
    const expectedHost = `${provider.host}:${activePort}`
    if (request.headers.host !== expectedHost) return response(serverResponse, 403, '')
    const url = new URL(request.url, `http://${expectedHost}`)
    if (request.method === 'GET' && url.pathname === '/') {
      const mode = url.searchParams.get('mode') === 'invisible' ? 'invisible' : 'normal'
      return response(serverResponse, 200, page(provider, mode), 'text/html')
    }
    if (request.method !== 'POST') return response(serverResponse, 404, '')
    if (request.headers.origin !== `http://${expectedHost}`) return response(serverResponse, 403, '')
    const posted = await body(request)
    if (url.pathname === '/event') {
      const event = new URLSearchParams(posted)
      const name = event.get('event')
      const elapsedText = event.get('elapsed')
      const elapsed = Number(elapsedText)
      if (!allowedEvents.has(name) || elapsedText === null || elapsedText.trim() === '' || !Number.isSafeInteger(elapsed) || elapsed < 0) {
        return response(serverResponse, 400, '')
      }
      log(`event ${name} +${elapsed}ms`)
      return response(serverResponse, 204, '')
    }
    if (url.pathname === '/verify') {
      if (!posted) return response(serverResponse, 400, 'Empty response')
      try {
        const result = await verify(posted)
        const message = `Siteverify ${result.status} success=${result.success}`
        log(message)
        return response(serverResponse, 200, message)
      } catch (_) {
        log('verification unavailable')
        return response(serverResponse, 502, 'verification unavailable')
      }
    }
    return response(serverResponse, 404, '')
  }
  const server = http.createServer((request, serverResponse) => {
    serve(request, serverResponse).catch(() => response(serverResponse, 500, ''))
  })
  return {
    server, port,
    get expectedHost() {
      const address = server.address()
      const activePort = typeof address === 'object' && address ? address.port : port
      return `${provider.host}:${activePort}`
    }
  }
}

export async function startServer(providerName, options = {}) {
  if (!Object.hasOwn(providers, providerName)) throw new Error('unknown provider')
  const provider = providers[providerName]
  const instance = createServer(provider, options)
  await new Promise((resolve, reject) => {
    const failed = (error) => reject(error)
    instance.server.once('error', failed)
    instance.server.listen(instance.port, provider.bindHost ?? provider.host, () => {
      instance.server.removeListener('error', failed)
      resolve()
    })
  })
  return instance
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  try {
    const { provider, port } = parseArguments(process.argv.slice(2))
    const instance = await startServer(provider, port === undefined ? {} : { port })
    process.stdout.write(`http://${instance.expectedHost}/\n`)
  } catch (error) {
    process.stderr.write(`${error.message}\n`)
    process.exitCode = 2
  }
}
