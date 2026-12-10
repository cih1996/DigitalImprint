// 界面检查：用无头浏览器模拟手机打开页面，走几步对话并截图，同时收集页面脚本报错。
// 用法：PLAYWRIGHT_CORE=<playwright-core 所在路径> node scripts/ui_check.js <网址> <截图目录> [口令]
const path = require('path');
const { chromium } = require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const EXE = process.env.CHROME || path.join(process.env.HOME, '.cache/ms-playwright/chromium_headless_shell-1255/chrome-headless-shell-linux64/chrome-headless-shell');
const [url, out, token] = process.argv.slice(2);

(async () => {
  const browser = await chromium.launch({ executablePath: EXE, args: ['--no-sandbox'] });
  const page = await browser.newPage({ viewport: { width: 390, height: 780 }, deviceScaleFactor: 2, hasTouch: false });
  const errors = [];
  page.on('pageerror', (e) => errors.push('pageerror: ' + e.message));
  page.on('console', (m) => { if (m.type() === 'error') errors.push('console: ' + m.text()); });
  if (token) await page.addInitScript((t) => localStorage.setItem('di_token', t), token);
  const shot = (n) => page.screenshot({ path: path.join(out, n + '.png') });
  const say = async (t) => { await page.fill('#input', t); await page.click('#btn-send'); await page.waitForTimeout(1500); };

  await page.goto(url);
  await page.waitForTimeout(3500);
  await shot('1-打开');
  await page.click('.chip:has-text("我想吐槽")');
  await page.waitForTimeout(400);
  await say('今天开会又被王总当众说了一顿');
  await shot('2-树洞');
  await page.click('#btn-plus');
  await page.waitForTimeout(300);
  await shot('3-加号面板');
  await page.click('.p-item:has-text("今日一问")');
  await page.waitForTimeout(1200);
  await say('哈哈哈哈哈 绝了');
  await shot('4-答题追问心里话');
  await say('其实没那么好笑，给个面子');
  await shot('5-答完');
  await page.click('#btn-plus'); await page.waitForTimeout(200);
  await page.click('.p-item:has-text("我的印记")');
  await page.waitForTimeout(1200);
  await shot('6-我的印记');
  await page.click('#btn-voice'); await page.waitForTimeout(200);
  await shot('7-语音模式');
  console.log(errors.length ? errors.join('\n') : '无脚本报错');
  await browser.close();
})().catch((e) => { console.error(e); process.exit(1); });
