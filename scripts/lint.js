'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const root = path.join(__dirname, '..');

/**
 * @param {string} dir
 * @returns {string[]}
 */
function listJsFiles(dir) {
  if (!fs.existsSync(dir)) return [];
  const entries = fs.readdirSync(dir, { withFileTypes: true });
  /** @type {string[]} */
  const files = [];
  for (const entry of entries) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      files.push(...listJsFiles(full));
    } else if (entry.isFile() && entry.name.endsWith('.js')) {
      files.push(full);
    }
  }
  return files;
}

const files = [
  ...listJsFiles(path.join(root, 'src')),
  ...listJsFiles(path.join(root, 'test')),
  path.join(root, 'scripts', 'lint.js'),
  path.join(root, 'scripts', 'build.js'),
];

if (files.length === 0) {
  console.error('lint: no JavaScript files found');
  process.exit(1);
}

const result = spawnSync(process.execPath, ['--check', ...files], {
  stdio: 'inherit',
});

if (result.status !== 0) {
  process.exit(result.status ?? 1);
}

console.log(`lint: syntax check passed (${files.length} files)`);
