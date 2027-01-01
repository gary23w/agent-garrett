// Run with Playwright Core and a local Chrome installation.
const { chromium } = require('playwright-core')
const assert = require('node:assert/strict')
const { pathToFileURL } = require('node:url')
const path = require('node:path')
const base = process.argv.includes('--live') ? 'https://gary23w.github.io/agent-garrett/'
  : pathToFileURL(path.resolve(__dirname, '../../docs') + path.sep).href

;(async () => {
  const browser = await chromium.launch({ channel: 'chrome', headless: true })
  try {
    for (const width of [1280, 824, 760, 390, 320]) {
      for (const file of ['meshtor.html', 'index.html']) {
        const page = await browser.newPage({ viewport: { width, height: 760 }, reducedMotion: 'reduce' })
        // Capture writes without modifying the operator's clipboard.
        await page.addInitScript(() => {
          Object.defineProperty(navigator, 'clipboard', { value: {
            writeText: async text => { window.lastCopy = text }
          } })
        })
        await page.goto(base + file)
        const count = await page.evaluate(async () => {
          for (const item of document.querySelectorAll('details')) item.open = true
          await document.fonts.ready
          const blocks = document.querySelectorAll('.command')
          for (const block of blocks) {
            const button = block.querySelector('button')
            const code = block.querySelector('code')
            const expected = code.textContent
            function position() {
              const r = block.getBoundingClientRect()
              const b = button.getBoundingClientRect()
              const c = code.getBoundingClientRect()
              const style = getComputedStyle(block)
              if (Math.abs(r.right - b.right - parseFloat(style.paddingRight)) > 1 ||
                  Math.abs(b.top - r.top - parseFloat(style.paddingTop)) > 1 ||
                  (b.left < c.right && b.bottom > c.top) || block.scrollWidth > block.clientWidth + 1)
                throw Error('Copy position or overflow in ' + expected.slice(0, 40))
            }
            position()
            window.lastCopy = null
            button.click()
            await Promise.resolve()
            if (window.lastCopy !== expected || button.textContent !== 'Copied') throw Error('Copy failed')
            position()
          }
          return blocks.length
        })
        assert(count > 0)
        console.log('PASS', file, width, count, 'top-right buttons and complete command text')
        if (file === 'meshtor.html' && process.env.COPY_SNAPS && [390, 1280].includes(width)) {
          await page.locator('.command').first().screenshot({path: path.join(process.env.COPY_SNAPS, width+'.png')})
        }
        await page.close()
      }
    }
  } finally { await browser.close() }
})().catch(e => { console.error(e); process.exitCode = 1 })
