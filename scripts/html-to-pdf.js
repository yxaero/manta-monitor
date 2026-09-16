// HTML -> PDF via Electron's Chromium print engine.
//
//   ./node_modules/.bin/electron scripts/html-to-pdf.js <input.html> [out.pdf]
//
// The sibling md-to-pdf.js converts Markdown first; this one prints a page that
// is already laid out, which is what a designed document (rather than a
// document that is mostly prose) needs. Same engine either way, so the PDF
// matches what a browser shows.
'use strict';
const { app, BrowserWindow } = require('electron');
const fs = require('fs');
const path = require('path');

const input = process.argv.find((a, i) => i > 1 && a.endsWith('.html'));
if (!input) {
  console.error('usage: electron scripts/html-to-pdf.js <input.html> [output.pdf]');
  process.exit(2);
}
const output = process.argv.find(a => a.endsWith('.pdf'))
  || input.replace(/\.html$/, '.pdf');

app.disableHardwareAcceleration();

app.whenReady().then(async () => {
  const win = new BrowserWindow({ show: false, width: 1240, height: 1754 });
  await win.loadFile(path.resolve(input));
  // Webfonts resolve asynchronously; printing before they land silently falls
  // back to the system stack and every measured column shifts.
  await win.webContents.executeJavaScript('document.fonts.ready.then(() => true)');
  await new Promise(r => setTimeout(r, 400));
  const pdf = await win.webContents.printToPDF({
    printBackground: true,
    pageSize: 'A4',
    margins: { marginType: 'none' },
    preferCSSPageSize: true,
  });
  fs.writeFileSync(output, pdf);
  console.log('PDF', output, (pdf.length / 1024).toFixed(0) + ' KB');
  app.exit(0);
});
