import assert from 'node:assert/strict'
import http from 'node:http'
import test from 'node:test'
import { createServer, startServer } from './widget-compat.mjs'

async function withServer(callback) {
  const provider = {
    name: 'Test widget', host: '127.0.0.1', port: 0, siteKey: 'public-test-key',
    secret: 'public-test-secret', api: 'https://example.test/api.js',
    verify: 'https://example.test/verify', responseField: 'response'
  }
  const logged = []
  const instance = createServer(provider, {
    port: 0,
    log: (event) => logged.push(event),
    verify: async () => ({ status: 200, success: true })
  })
  await new Promise((resolve) => instance.server.listen(0, '127.0.0.1', resolve))
  const port = instance.server.address().port
  try { await callback({ port, logged }) }
  finally { await new Promise((resolve, reject) => instance.server.close((error) => error ? reject(error) : resolve())) }
}

function requestWithHost(port, host) {
  return new Promise((resolve, reject) => {
    const request = http.request({ host: '127.0.0.1', port, path: '/', headers: { Host: host } }, (response) => {
      response.resume()
      response.on('end', () => resolve(response.statusCode))
    })
    request.on('error', reject)
    request.end()
  })
}

test('serves test-key page only for its local host', async () => withServer(async ({ port }) => {
  const page = await fetch(`http://127.0.0.1:${port}/`)
  assert.equal(page.status, 200)
  assert.match(await page.text(), /public-test-key/)
  assert.equal(await requestWithHost(port, 'example.test'), 403)
}))

test('records allowed event names and never logs verification tokens', async () => withServer(async ({ port, logged }) => {
  const origin = `http://127.0.0.1:${port}`
  const event = await fetch(`${origin}/event`, {
    method: 'POST', headers: { Origin: origin }, body: new URLSearchParams({ event: 'callback', elapsed: '42' })
  })
  assert.equal(event.status, 204)
  const verification = await fetch(`${origin}/verify`, { method: 'POST', headers: { Origin: origin }, body: 'token-that-must-not-appear' })
  assert.equal(await verification.text(), 'Siteverify 200 success=true')
  assert.deepEqual(logged, ['event callback +42ms', 'Siteverify 200 success=true'])
  assert.equal(logged.join(' ').includes('token-that-must-not-appear'), false)
}))

test('rejects incomplete lifecycle reports', async () => withServer(async ({ port }) => {
  const origin = `http://127.0.0.1:${port}`
  const event = await fetch(`${origin}/event`, {
    method: 'POST', headers: { Origin: origin }, body: new URLSearchParams({ event: 'callback' })
  })
  assert.equal(event.status, 400)
}))

test('accepts a long manual-check duration', async () => withServer(async ({ port, logged }) => {
  const origin = `http://127.0.0.1:${port}`
  const event = await fetch(`${origin}/event`, {
    method: 'POST', headers: { Origin: origin }, body: new URLSearchParams({ event: 'callback', elapsed: '600000' })
  })
  assert.equal(event.status, 204)
  assert.deepEqual(logged, ['event callback +600000ms'])
}))

test('reports an occupied listener without an uncaught error', async () => {
  const first = await startServer('google', { port: 0 })
  const port = first.server.address().port
  await assert.rejects(startServer('google', { port }), { code: 'EADDRINUSE' })
  await new Promise((resolve, reject) => first.server.close((error) => error ? reject(error) : resolve()))
})

test('rejects inherited provider names', async () => {
  await assert.rejects(startServer('__proto__'), /unknown provider/)
})
