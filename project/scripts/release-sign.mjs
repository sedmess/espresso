// Подпись манифеста релиза ключом Ed25519. Один скрипт для CI (джоба release)
// и локальной проверки; нужен только Node.
//
//   node project/scripts/release-sign.mjs keygen <файл>
//       новая пара: закрытый ключ (base64 сырых 32 байтов) пишется в файл с правами
//       0600, открытый ключ (base64) — в stdout. Существующий файл не перезаписывается.
//   node project/scripts/release-sign.mjs sign <sha256-архива> <cdhash> [--key-file <файл>]
//       манифест с подписью — в stdout (две строки, см. ниже). Ключ — из env
//       RELEASE_SIGNING_KEY (base64) либо из файла, созданного keygen. Так подписывает CI.
//   node project/scripts/release-sign.mjs verify <файл.sig> <открытый-ключ>
//       проверка манифеста; код 0 — подпись верна.
//
// Файл манифеста Espresso-<версия>.sig:
//   <sha256-архива hex> <cdhash-главного-бинарника hex>
//   <подпись первой строки, base64>
// Подписаны сразу два значения: контрольная сумма архива доказывает, что скачан
// тот архив, что выпустил автор; cdhash — что внутри него его код. Проверяет их
// приложение (ReleaseSigning.verify). Подпись бандла — ad-hoc и доказывает только
// целостность; подлинность обновления даёт этот манифест.
import { createPrivateKey, createPublicKey, randomBytes, sign, verify } from 'node:crypto'
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import process from 'node:process'

// DER-префиксы Ed25519: PKCS#8 для закрытого ключа (seed), SPKI — для открытого.
const PKCS8_PREFIX = Buffer.from('302e020100300506032b657004220420', 'hex')
const SPKI_PREFIX = Buffer.from('302a300506032b6570032100', 'hex')

function fail(message) {
  process.stderr.write(`${message}\n`)
  process.exit(1)
}

function decodeBase64(text) {
  const cleaned = text.split(/\s+/).join('')
  const data = Buffer.from(cleaned, 'base64')
  if (data.length === 0 || data.toString('base64') !== cleaned) fail('ожидается base64')
  return data
}

function normalizedHex(text, name, lengths) {
  const value = text.toLowerCase()
  if (!lengths.includes(value.length) || !/^[0-9a-f]+$/.test(value)) {
    fail(`аргумент «${name}» — не hex-строка длиной ${lengths.join('/')}`)
  }
  return value
}

function privateKeyFromSeed(seed) {
  if (seed.length !== 32) fail('это не закрытый ключ Ed25519')
  return createPrivateKey({ key: Buffer.concat([PKCS8_PREFIX, seed]), format: 'der', type: 'pkcs8' })
}

function publicKeyFromRaw(raw) {
  if (raw.length !== 32) fail('это не открытый ключ Ed25519')
  return createPublicKey({ key: Buffer.concat([SPKI_PREFIX, raw]), format: 'der', type: 'spki' })
}

function loadPrivateKey(arguments_) {
  const keyFileIndex = arguments_.indexOf('--key-file')
  if (keyFileIndex !== -1) {
    const path = arguments_[keyFileIndex + 1]
    if (!path || !existsSync(path)) fail('не читается файл ключа')
    return privateKeyFromSeed(decodeBase64(readTextFile(path)))
  }
  const fromEnvironment = process.env.RELEASE_SIGNING_KEY
  if (!fromEnvironment) fail('RELEASE_SIGNING_KEY не задан')
  return privateKeyFromSeed(decodeBase64(fromEnvironment))
}

function readTextFile(path) {
  if (!path || !existsSync(path)) fail('не читается файл')
  try {
    return readFileSync(path, 'utf8')
  } catch {
    return fail('не читается файл')
  }
}

const arguments_ = process.argv.slice(2)
const command = arguments_[0]

if (command === 'keygen') {
  const path = arguments_[1]
  if (!path) fail('keygen <файл>')
  if (!path.startsWith('/')) fail('нужен абсолютный путь файла ключа')
  if (existsSync(path)) fail(`файл уже существует: ${path}`)
  const seed = randomBytes(32)
  const publicKey = createPublicKey(privateKeyFromSeed(seed))
    .export({ format: 'der', type: 'spki' })
    .subarray(-32)
  try {
    // mode действует только при создании файла; wx не даёт перезаписать существующий.
    process.umask(0o077)
    writeFileSync(path, `${seed.toString('base64')}\n`, { mode: 0o600, flag: 'wx' })
  } catch {
    fail(`не удалось записать ${path}`)
  }
  process.stdout.write(`${publicKey.toString('base64')}\n`)
} else if (command === 'sign') {
  const line = `${normalizedHex(arguments_[1] || '', 'sha256', [64])} ${normalizedHex(arguments_[2] || '', 'cdhash', [40, 64])}`
  const signature = sign(null, Buffer.from(line, 'utf8'), loadPrivateKey(arguments_))
  process.stdout.write(`${line}\n${signature.toString('base64')}\n`)
} else if (command === 'verify') {
  const [path, publicKeyText] = arguments_.slice(1)
  if (!path || !publicKeyText) fail('verify <файл.sig> <открытый-ключ>')
  const lines = readTextFile(path).split('\n').map((line) => line.trim()).filter((line) => line !== '')
  if (lines.length !== 2) fail('в файле ожидались две строки: манифест и подпись')
  const valid = verify(null, Buffer.from(lines[0], 'utf8'), publicKeyFromRaw(decodeBase64(publicKeyText)), decodeBase64(lines[1]))
  process.stdout.write(valid ? `OK ${lines[0]}\n` : 'INVALID\n')
  process.exit(valid ? 0 : 1)
} else {
  fail('использование: keygen <файл> | sign <sha256> <cdhash> [--key-file <файл>] | verify <файл.sig> <открытый-ключ>')
}
