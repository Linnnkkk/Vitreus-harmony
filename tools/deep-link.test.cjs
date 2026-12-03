const assert = require('node:assert/strict');
const fs = require('node:fs');
const { stripTypeScriptTypes } = require('node:module');
const path = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/common/DeepLink.ets'), 'utf8');
const { parseDeepLink } = vm.runInNewContext(
  stripTypeScriptTypes(source.replace(/^export /gm, '')) + '\n({ parseDeepLink })');
const parse = (uri) => {
  const link = parseDeepLink(uri);
  return link === undefined ? undefined : { ...link };
};

test('a bare scheme only launches the app', () => {
  for (const uri of ['vitreus://', 'VITREUS://', 'obsidian:///']) {
    assert.deepEqual(parse(uri), { kind: 'none', vault: '', file: '', uri: '' });
  }
});

test('open links carry the vault and note through the open request', () => {
  assert.deepEqual(parse('vitreus://open?vault=My%20Vault&file=sub%2F%E6%97%A5%E8%AE%B0'),
    { kind: 'open', vault: 'My Vault', file: 'sub/日记', uri: '' });
  assert.deepEqual(parse('obsidian://open?file=Note+One'), { kind: 'open', vault: '', file: 'Note One', uri: '' });
  assert.deepEqual(parse('vitreus://vault/My%20Vault/sub/Note%23%3F.md'),
    { kind: 'open', vault: 'My Vault', file: 'sub/Note#?.md', uri: '' });
});

test('an open link without a note only launches the app', () => {
  assert.equal(parse('vitreus://open?vault=W').kind, 'none');
  assert.equal(parse('vitreus://vault/W').kind, 'none');
});

test('other actions and plugin callbacks go to Obsidian as obsidian:// links', () => {
  assert.deepEqual(parse('vitreus://new?name=a&content=b'),
    { kind: 'deliver', vault: '', file: '', uri: 'obsidian://new?name=a&content=b' });
  assert.equal(parse('obsidian://remotely-save-cb?code=x#y').uri, 'obsidian://remotely-save-cb?code=x#y');
});

test('foreign schemes, control characters and oversized links are refused', () => {
  assert.equal(parse('https://example.com'), undefined);
  assert.equal(parse('vitreus://open?file=a%0A\nb'), undefined);
  assert.equal(parse('vitreus://new?x=' + 'a'.repeat(9000)), undefined);
});
