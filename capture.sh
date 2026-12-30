#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$PROJECT_DIR"
: "${CAPTURE_URL:?Set CAPTURE_URL to the exact preview URL.}"
: "${CAPTURE_DIR:?Set CAPTURE_DIR to an output directory outside the project.}"
run() { /usr/bin/time -p "$@"; }

export PROJECT_DIR CAPTURE_URL CAPTURE_DIR
run node --input-type=module <<'NODE'
import { createRequire } from 'node:module'
import { mkdirSync, readFileSync } from 'node:fs'
import { resolve, join, relative } from 'node:path'

const fail = (message, code = 1) => { const error = new Error(message); error.exitCode = code; throw error }
const timed = async (label, command) => {
  const start = performance.now()
  try { return await command() }
  finally { console.log(`${label}: ${((performance.now() - start) / 1000).toFixed(2)}s`) }
}
let browser
try {
  let target
  try { target = new URL(process.env.CAPTURE_URL) }
  catch { fail('CAPTURE_URL must be a valid absolute URL.') }
  if (!['http:', 'https:'].includes(target.protocol)) fail('CAPTURE_URL must use HTTP or HTTPS.')

  const output = resolve(process.env.CAPTURE_DIR)
  const project = resolve(process.env.PROJECT_DIR)
  const fromProject = relative(project, output)
  if (fromProject === '' || (fromProject !== '..' && !fromProject.startsWith('../') && !relative(project, output).startsWith('/'))) {
    fail('CAPTURE_DIR must be outside the project source directory.')
  }
  mkdirSync(output, { recursive: true })

  const runtime = join(process.env.HOME, '.local/share/omgithub-playwright')
  const require = createRequire(join(runtime, 'package.json'))
  const { chromium } = require('playwright')
  const configPath = join(runtime, process.platform === 'darwin' ? 'metal.json' : 'linux.json')
  const browserConfig = JSON.parse(readFileSync(configPath, 'utf8'))
  if (process.platform === 'linux') {
    process.env.DISPLAY ||= ':' + readFileSync(join(runtime, 'display'), 'utf8').trim()
  }

  try {
    browser = await timed('browser launch', () => chromium.launch({ ...browserConfig.browser.launchOptions, timeout: 30000 }))
  } catch (error) {
    console.error(`Browser launch failed: ${error.message}`)
    process.exitCode = 75
  }

  if (browser) {
    for (const [name, width, height] of [['desktop', 1280, 900], ['mobile', 390, 844]]) {
      let page
      try {
        page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: 1 })
        page.setDefaultTimeout(30000)
        const pageErrors = []
        const badResponses = []
        page.on('pageerror', error => pageErrors.push(error.message))
        page.on('response', response => {
          if (response.status() >= 400 && new URL(response.url()).origin === target.origin) {
            badResponses.push({ status: response.status(), url: response.url() })
          }
        })
        let response
        try { response = await page.goto(target.href, { waitUntil: 'domcontentloaded', timeout: 45000 }) }
        catch (error) {
          console.error(`Temporary navigation failure (${name}): ${error.message}`)
          process.exitCode = 75
          break
        }
        if (!response) fail(`No HTTP response while opening ${target.href}.`, 75)
        if (response.status() >= 500 || [408, 429].includes(response.status())) fail(`Preview temporarily returned HTTP ${response.status()}.`, 75)
        if (!response.ok()) fail(`Preview returned HTTP ${response.status()} for ${target.href}.`)
        const selector = process.env.CAPTURE_READY_SELECTOR || 'body'
        try {
          await page.locator(selector).waitFor({ state: 'visible', timeout: 30000 })
          await page.waitForFunction(() => document.readyState !== 'loading' && document.fonts.status === 'loaded', { timeout: 30000 })
          await page.waitForFunction(() => document.body && document.body.innerText.trim().length > 0, { timeout: 15000 })
          await page.waitForTimeout(1000)
        } catch (error) {
          fail(`Rendered content did not become ready (${name}): ${error.message}`)
        }
        if (badResponses.length) fail(`Preview loaded failing same-origin resources: ${badResponses.map(item => `${item.status} ${item.url}`).join('; ')}`)
        if (pageErrors.length) fail(`Application raised browser errors: ${pageErrors.join('; ')}`)
        await page.screenshot({ path: join(output, `final-${name}.png`), fullPage: false, timeout: 30000 })
        console.log(`Saved ${name} capture: ${join(output, `final-${name}.png`)}`)
      } catch (error) {
        console.error(error)
        process.exitCode ||= error.exitCode || 1
        break
      } finally {
        await page?.close().catch(error => { console.error(`Could not close capture page: ${error.message}`); process.exitCode ||= 75 })
      }
    }
  }
} catch (error) {
  console.error(error)
  process.exitCode ||= error.exitCode || 1
} finally {
  await browser?.close().catch(error => { console.error(`Could not close browser: ${error.message}`); process.exitCode ||= 75 })
}
NODE
