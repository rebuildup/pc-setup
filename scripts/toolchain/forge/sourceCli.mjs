// Complete mise's raw HTTP install with the other two vendor-signed files.
import { createHash, createPublicKey, verify } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { basename, join } from 'node:path'
import assert from 'node:assert/strict'

const read = name => JSON.parse(readFileSync(new URL(name, import.meta.url), 'utf8'))
const digest = bytes => createHash('sha256').update(bytes).digest('hex')
const decode = part => JSON.parse(Buffer.from(part, 'base64url').toString())
const key = read('sourceKey.json')
const where = tool => execFileSync('mise', ['where', tool], {encoding:'utf8'}).trim()
const release = where('http:src-release')
const {manifest, signature} = JSON.parse(readFileSync(join(release, 'release.json'), 'utf8'))
const parts = signature.split('.')
assert.equal(parts.length, 3)
const [header, payload, signed] = parts
assert.equal(decode(header).kid, key.kid)
assert.equal(decode(header).alg, 'RS256')
assert(verify('sha256', Buffer.from(header + '.' + payload),
  createPublicKey({key: {...key, kty:'RSA'}, format:'jwk'}), Buffer.from(signed, 'base64url')))
assert.equal(decode(payload).aud, 'source-cli-release:' + digest(manifest))
const {commit, files} = JSON.parse(manifest)
assert.equal(commit, decode(payload).sha)
assert.equal(decode(payload)['repository'], 'TanStack/source')
assert.equal(basename(release), commit)
const directory = where('http:src')
assert.equal(basename(directory), commit)
const data = name => join(directory, name)
assert.equal(digest(readFileSync(data('src-main.mjs'))), files['src-main.mjs'])
for (const [tool, remote, local] of [['http:src-jq','jq.wasm','jq.wasm'], ['http:src-entry','src-entry.mjs','src.mjs']]) {
  const location = where(tool)
  assert.equal(basename(location), commit)
  const bytes = readFileSync(join(location, remote))
  assert.equal(digest(bytes), files[remote], remote)
  const target = data(local)
  if (!existsSync(target)) writeFileSync(target, bytes, {flag:'wx'})
  assert.equal(digest(readFileSync(target)), files[remote], local)
}
const windows = process.platform === 'win32'
const launcher = data(windows ? 'src.cmd' : 'src')
const content = windows ? '@node "%~dp0src.mjs" %*\r\n' :
  '#!/bin/sh\nexec node "$(dirname "$0")/src.mjs" "$@"\n'
if (!existsSync(launcher)) writeFileSync(launcher, content, {flag:'wx', mode:0o755})
assert.equal(readFileSync(launcher,'utf8'), content)
console.log('Verified TanStack Source ' + commit)
