'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { Cart } = require('../src/cart');

const outDir = path.join(__dirname, '..', 'dist');
fs.mkdirSync(outDir, { recursive: true });

const cart = new Cart();
cart.addItem({ id: 'demo', name: 'Demo Widget', unitPriceCents: 2500 }, 2);

const manifest = {
  name: 'pr-pulse-sandbox',
  builtAt: new Date().toISOString(),
  sampleTotalCents: cart.totalCents(),
  itemCount: cart.itemCount(),
};

const outFile = path.join(outDir, 'manifest.json');
fs.writeFileSync(outFile, `${JSON.stringify(manifest, null, 2)}\n`, 'utf8');
console.log(`build: wrote ${path.relative(path.join(__dirname, '..'), outFile)}`);
