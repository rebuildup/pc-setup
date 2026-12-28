// The signed Source distribution is independent of machine-global mise.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash, createPublicKey, randomUUID, verify } from 'node:crypto'
import { existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { basename, delimiter, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const local = join(homedir(), '.local')
const root = join(local, 'share', 'pc-setup', 'source')
const active = join(root, 'active.mjs')
const windows = process.platform === 'win32'
const launcher = join(local, 'bin', windows ? 'src.cmd' : 'src')
const content = windows ? '@node "%~dp0..\\share\\pc-setup\\source\\active.mjs" %*\r\n' :
  '#!/bin/sh\nexec node "$HOME/.local/share/pc-setup/source/active.mjs" "$@"\n'
const config = fileURLToPath(new URL('config.toml', import.meta.url))
const lock = fileURLToPath(new URL('mise.lock', import.meta.url))
const digest = bytes => createHash('sha256').update(bytes).digest('hex')
const decode = part => JSON.parse(Buffer.from(part, 'base64url').toString())
const key = JSON.parse(readFileSync(new URL('sourceKey.json', import.meta.url)))
const names = new Map([
  ['http:src', 'src-main.mjs'], ['http:src-entry', 'src-entry.mjs'],
  ['http:src-jq', 'jq.wasm'], ['http:src-release', 'release.json'],
])

function verifyRelease(commit, bundle, snapshot) {
  // mise skips already installed tools, so check cached bytes against the lock too.
  const checks = [...snapshot.toString().matchAll(/^checksum = "sha256:([a-f0-9]{64})"\r?\nurl = "[^"]+\/cli\/([^"]+)"\r?$/gm)]
  for (const [name, bytes] of bundle) {
    const hashes = checks.filter(match => match[2] === name).map(match => match[1])
    assert(hashes.length === 4 && hashes.every(hash => hash === digest(bytes)), 'lock mismatch: ' + name)
  }
  const {manifest, signature} = JSON.parse(bundle.get('release.json'))
  const parts = signature.split('.')
  assert.equal(parts.length, 3)
  const [header, payload, signed] = parts
  assert.equal(decode(header).kid, key.kid)
  assert.equal(decode(header).alg, 'RS256')
  assert(verify('sha256', Buffer.from(header + '.' + payload),
    createPublicKey({key: {...key, kty:'RSA'}, format:'jwk'}), Buffer.from(signed, 'base64url')))
  const claims = decode(payload)
  assert.equal(claims.aud, 'source-cli-release:' + digest(manifest))
  assert.equal(claims.sha, commit)
  assert.equal(claims['repository'], 'TanStack/source')
  const release = JSON.parse(manifest)
  assert.equal(release.commit, commit)
  for (const [name, bytes] of bundle) {
    if (name !== 'release.json') assert.equal(digest(bytes), release.files[name], name)
  }
}

function assertOwned() {
  const paths = (process.env.PATH ?? '').split(delimiter)
  const files = windows ? ['src.cmd','src.exe','src.bat','src.ps1','src.com'] : ['src']
  for (const folder of paths) {
    for (const name of files) {
      const path = resolve(folder.replace(/^"|"$/g,''),name)
      if (existsSync(path) && (windows ? path.toLowerCase() !== launcher.toLowerCase() : path !== launcher))
        throw new Error('src already exists, preserving ' + path)
    }
  }
  if (existsSync(launcher)) {
    assert(lstatSync(launcher).isFile() && readFileSync(launcher,'utf8') === content, 'unmanaged src')
  }
  if (existsSync(active)) {
    assert(lstatSync(active).isFile() && /^import '\.\/bundles\/[a-f0-9]{40}\/src\.mjs'\n$/.test(readFileSync(active,'utf8')), 'unmanaged active.mjs')
  }
}

function mise(stage,args, locked = true) {
  const env = {...process.env, MISE_CONFIG_DIR:stage, MISE_GLOBAL_CONFIG_FILE:join(stage,'config.toml'),
    MISE_GLOBAL_LOCK_FILE:join(stage,'mise.lock'), MISE_DATA_DIR:join(root,'data'),
    MISE_STATE_DIR:join(root,'state'), MISE_CACHE_DIR:join(root,'cache'), MISE_LOCKED:locked?'1':'0'}
  return execFileSync('mise',args,{cwd:stage,env,encoding:'utf8',stdio:['ignore','pipe','inherit']}).trim()
}

function pin(snapshot) {
  const text = snapshot.toString()
  const versions = [...text.matchAll(/^version = "([a-f0-9]{40})"\r?$/gm)].map(match => match[1])
  assert(versions.length === names.size && new Set(versions).size === 1, 'mixed or missing Source pins')
  return versions[0]
}

function acquire(refresh) {
  mkdirSync(root,{recursive:true})
  const stage = mkdtempSync(join(root,'run-'))
  try {
    return collect(stage,refresh)
  } finally {
    rmSync(stage,{recursive:true,force:true})
  }
}

function collect(stage,refresh) {
  const staged = join(stage,'mise.lock')
  writeFileSync(join(stage,'config.toml'),readFileSync(config))
  writeFileSync(staged,readFileSync(lock))
  if (refresh) mise(stage,['lock','--global','--bump','--platform','linux-x64,macos-arm64,macos-x64,windows-x64'],false)
  const snapshot = readFileSync(staged)
  const commit = pin(snapshot)
  mise(stage,['install','--locked',...names.keys()])
  const bundle = new Map()
  for (const [tool,name] of names) {
    const directory = mise(stage,['where',tool])
    assert.equal(basename(directory),commit,'wrong generation for ' + tool)
    bundle.set(name,readFileSync(join(directory,name)))
  }
  verifyRelease(commit,bundle,snapshot)
  return {commit,bundle,snapshot}
}

const filename = name => name === 'src-entry.mjs' ? 'src.mjs' : name
const pointer = commit => "import './bundles/" + commit + "/src.mjs'\n"
function activate(commit,bundle) {
  const directory = join(root,'bundles',commit)
  mkdirSync(directory,{recursive:true})
  for (const [name,bytes] of bundle) {
    const path = join(directory,filename(name))
    if (!existsSync(path)) writeFileSync(path,bytes,{flag:'wx'})
    assert(lstatSync(path).isFile() && readFileSync(path).equals(bytes),'bundle mismatch: ' + name)
  }
  assertOwned()
  mkdirSync(join(local,'bin'),{recursive:true})
  if (!existsSync(launcher)) writeFileSync(launcher,content,{flag:'wx',mode:0o755})
  const next = active + '.' + randomUUID()
  writeFileSync(next,pointer(commit),{flag:'wx'})
  renameSync(next,active)
}

function main(command) {
  if (command === 'status') {
    const snapshot = readFileSync(lock)
    const commit = pin(snapshot)
    assertOwned()
    assert(existsSync(active) && existsSync(launcher),'not installed')
    assert.equal(readFileSync(active,'utf8'),pointer(commit),'active generation differs from lock')
    const bundle = new Map()
    for (const name of names.values()) bundle.set(name,readFileSync(join(root,'bundles',commit,filename(name))))
    verifyRelease(commit,bundle,snapshot)
    console.log('Source VERIFIED',commit,launcher)
    return
  }
  assert(command === 'apply' || command === 'resolve', 'usage: sourceCli.mjs apply | status | resolve')
  if (command === 'apply') assertOwned()
  const {commit,bundle,snapshot} = acquire(command === 'resolve')
  if (command === 'resolve') {
    const next = lock + '.' + randomUUID()
    writeFileSync(next,snapshot,{flag:'wx'})
    renameSync(next,lock)
    console.log('Source RESOLVED for review, not activated',commit)
    return
  }
  activate(commit,bundle)
  console.log('Source APPLIED',commit,launcher)
}

try {
  main(process.argv[2])
} catch (error) {
  console.error('Source FAILED:',error.message)
  process.exitCode = 1
}
