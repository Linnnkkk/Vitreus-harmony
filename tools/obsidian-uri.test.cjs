const assert = require('node:assert/strict');
const fs = require('node:fs');
const { stripTypeScriptTypes } = require('node:module');
const path = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/common/ObsidianUri.ets'), 'utf8');
const scriptFor = vm.runInNewContext(stripTypeScriptTypes(source.replace(/^export /gm, '')) + '\nobsidianUriScript');

function dispatch(uri) {
  const results = [];
  vm.runInNewContext(scriptFor(uri), {
    window: { OBS_ACT: value => results.push({ ...value }) },
  });
  assert.equal(results.length, 1);
  return results[0];
}

test('a question mark inside a plugin callback fragment stays in that fragment', () => {
  assert.deepEqual(dispatch('obsidian://plugin-callback/#result?state=done'), {
    action: 'plugin-callback', hash: 'result?state=done',
  });
});

test('query arguments and fragments reach the correct plugin action', () => {
  assert.deepEqual(dispatch('obsidian://plugin-callback?token=a%2Bb%3D&flag#done'), {
    action: 'plugin-callback', token: 'a+b=', flag: 'true', hash: 'done',
  });
});

test('vault links preserve percent-encoded path punctuation', () => {
  assert.deepEqual(dispatch('obsidian://vault/My%20Vault/sub/Note%23%3F.md'), {
    action: 'open', vault: 'My Vault', file: 'sub/Note#?.md',
  });
});
