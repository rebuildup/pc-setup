import assert from 'node:assert/strict'
import { execFile } from 'node:child_process'
import { createHash, generateKeyPairSync, sign } from 'node:crypto'
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { delimiter, join, resolve } from 'node:path'
import test from 'node:test'
import { promisify } from 'node:util'

const read = name => readFileSync(new URL(name, import.meta.url),'utf8')
const digest = value => createHash('sha256').update(value).digest('hex')
const encode = value => Buffer.from(JSON.stringify(value)).toString('base64url')
const {privateKey,publicKey} = generateKeyPairSync('rsa',{modulusLength:2048})

function release(commit) {
  const bundle = {'src-main.mjs':commit, 'src-entry.mjs':'console.log("' + commit + '")', 'jq.wasm':commit}
  const files = Object.fromEntries(Object.entries(bundle).map(([name,value]) => [name,digest(value)]))
  const manifest = JSON.stringify({commit,files})
  const input = encode({kid:'fixture',alg:'RS256'}) + '.' + encode({
    sha:commit, aud:'source-cli-release:' + digest(manifest), 'repository':'TanStack/source',
  })
  const signature = input + '.' + sign('sha256',Buffer.from(input),privateKey).toString('base64url')
  bundle['release.json'] = JSON.stringify({manifest,signature})
  return bundle
}

test('isolated signed releases with real mise HTTP backend', async t => {
  const first = '1'.repeat(40)
  const second = '2'.repeat(40)
  const old = release(first)
  const next = release(second)
  let served = old
  const server = createServer((request,response) => {
    const body = served[request.url.slice('/cli/'.length)]
    response.writeHead(body ? 200 : 404)
    response.end(body)
  })
  await new Promise(done => server.listen(0,'127.0.0.1',done))
  t.after(() => server.close())
  const base = resolve(process.env.PC_SETUP_FIXTURE_DIR ?? '.tmp/runs')
  mkdirSync(base,{recursive:true})
  const dir = mkdtempSync(join(base,'forge-'))
  t.after(() => rmSync(dir,{recursive:true,force:true}))
  const entry = join(dir,'sourceCli.mjs')
  const localize = value => value.replaceAll('https://source.tanstack.com','http://127.0.0.1:' + server.address().port)
  writeFileSync(entry,read('sourceCli.mjs'))
  writeFileSync(join(dir,'sourceKey.json'),JSON.stringify({...publicKey.export({format:'jwk'}),kid:'fixture'}))
  writeFileSync(join(dir,'config.toml'),localize(read('config.toml')))
  function pin(commit,bundle) {
    const lock = localize(read('mise.lock')).replaceAll(/version = "[a-f0-9]{40}"/g,'version = "' + commit + '"')
      .replaceAll(/sha256:[a-f0-9]{64}("\r?\nurl = "[^"]+\/cli\/([^"]+))/g,
        (_,tail,name) => 'sha256:' + digest(bundle[name]) + tail)
    writeFileSync(join(dir,'mise.lock'),lock)
  }
  const windows = process.platform === 'win32'
  const names = windows ? ['src.cmd','src.exe','src.bat','src.com','src.ps1'] : ['src']
  const path = process.env.PATH.split(delimiter).filter(folder =>
    !names.some(name => existsSync(join(folder,name)))).join(delimiter)
  const home = id => join(dir,id)
  const active = id => join(home(id),'.local/share/pc-setup/source/active.mjs')
  async function run(id,command,failure,script = entry) {
    const env = {...process.env, HOME:home(id), USERPROFILE:home(id), MISE_HTTP_RETRIES:'0', MISE_HTTP_TIMEOUT:'3s'}
    for (const key of Object.keys(env)) if (key.toLowerCase() === 'path') env[key] = path
    const result = promisify(execFile)(process.execPath,[script,command],{env,timeout:45000})
    if (failure) return assert.rejects(result, error => error.code === 1 && failure.test(error.stderr))
    return (await result).stdout
  }
  pin(first,old)
  assert.match(await run('verified','apply'),/Source APPLIED/)
  assert.match(await run('verified','status'),/Source VERIFIED/)
  served = next
  await run('fresh','apply',/checksum|mismatch/i)
  await run('fresh','status',/not installed/)
  assert(!existsSync(active('fresh')))
  for (const file of ['../../../.mise.global.toml','../../../mise.global.lock']) {
    assert.doesNotMatch(read(file),/http:src|source\.tanstack\.com/)
  }
  assert.match(await run('verified','apply'),/Source APPLIED/)
  pin(second,next)
  served = {...next,'src-entry.mjs':old['src-entry.mjs']}
  await run('verified','apply',/checksum|mismatch/i)
  await run('verified','status',/differs from lock/)
  assert.equal((await promisify(execFile)(process.execPath,[active('verified')])).stdout.trim(),first)
  served = {}
  await run('missing','apply',/404|not found/i)
  served = {...next,'release.json':next['release.json'].replace(second,first)}
  pin(second,served)
  await run('tamper','apply',/source-cli-release:/)
  const bin = join(home('collision'),'.local/bin')
  mkdirSync(bin,{recursive:true})
  const foreign = join(bin,names[0])
  writeFileSync(foreign,'existing')
  await run('collision','apply',/unmanaged src/)
  assert.equal(readFileSync(foreign,'utf8'),'existing')
  pin(first,old)
  served = next
  // Two checkouts pin different generations but share the same user profile.
  const checkout = join(dir,'checkout')
  mkdirSync(checkout)
  for (const file of ['config.toml','mise.lock','sourceCli.mjs','sourceKey.json']) {
    copyFileSync(join(dir,file),join(checkout,file))
  }
  const [resolved,applied] = await Promise.all([
    run('verified','resolve'),
    run('verified','apply',null,join(checkout,'sourceCli.mjs')),
  ])
  assert.match(resolved,new RegExp(second))
  assert.match(applied,new RegExp(first))
  assert.match(readFileSync(join(dir,'mise.lock'),'utf8'),new RegExp(second))
  assert.match(readFileSync(active('verified'),'utf8'),new RegExp(first))
  assert.match(await run('verified','apply'),new RegExp(second))
  await new Promise(done => server.close(done))
  await run('offline','apply',/connect|network/i)
  assert.match(await run('verified','status'),/Source VERIFIED/)
})
