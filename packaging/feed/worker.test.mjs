import assert from 'node:assert/strict';
import test from 'node:test';
import { createWorker } from './worker.mjs';

const origin = 'https://package-api.example';
const installerUrl = (ext) => 'https://github.com/supermarsx/ssh-perma-tunnel/releases/download/26.58/spt-0.26.58-windows-x64.' + ext;
const code = '{08E50C48-178A-427D-B63A-9E68C046BFDF}';
const base = {
  id: 'Mariana.spt', version: '0.26.58', name: 'SPT SSH Tunnel', publisher: 'Mariana',
  description: 'Persistent tunnel', license: 'MIT',
  homepage: 'https://github.com/supermarsx/ssh-perma-tunnel',
  licenseUrl: 'https://github.com/supermarsx/ssh-perma-tunnel/blob/main/license.md',
  installers: [{ architecture: 'x64', url: installerUrl('msi'), sha256: 'a'.repeat(64), type: 'msi', scope: 'machine', productCode: code }],
};
const portable = { ...base, id: 'Mariana.Desk', name: 'Desk Switcheroo', installers: [{
  architecture: 'arm64', url: installerUrl('zip'), sha256: 'b'.repeat(64), type: 'zip',
  nestedFile: 'build-0.26.58/desk.exe', nestedAlias: 'desk', scope: 'user',
}] };
const query = (w, m = 'Substring') => ({ KeyWord: w, MatchType: m });
const field = (f, w, m = 'Exact') => ({ PackageMatchField: f, RequestMatch: query(w, m) });
function fixture(packages = [base, portable, { ...base, version: '0.26.9' }]) {
  const calls = [];
  let stamp = 0;
  let next = () => Response.json({ packages });
  const w = createWorker({ now: () => stamp,
    fetchCatalog: async (url, opts) => { calls.push([url, opts]); return next(); } });
  const get = (path, method = 'GET', headers = { Version: '1.4.0' }) => w.fetch(new Request(origin + path, { method, headers }));
  const post = (q, extra = {}) => w.fetch(new Request(origin + '/api/manifestSearch', {
    method: 'POST', headers: { Version: '1.4.0', 'content-type': 'application/json' },
    body: typeof q === 'string' ? q : JSON.stringify(q), ...extra,
  }));
  return { get, post, calls, setTime: t => { stamp = t; }, setNext: f => { next = f; } };
}
const ids = async r => (await r.json()).Data.map(x => x.PackageIdentifier);

test('information alone negotiates v1.4 without an upstream read', async () => {
  const f = fixture();
  for (const path of ['/information', '/api/information/']) {
    const rsp = await f.get(path);
    assert.equal(rsp.status, 200);
    assert.deepEqual((await rsp.json()).Data.ServerSupportedVersions, ['1.4.0']);
  }
  assert.equal(f.calls.length, 0);
});

test('selection, inclusions, and filters work for native WinGet search', async () => {
  const f = fixture();
  assert.deepEqual(await ids(await f.post({ Query: query('tunnel'), Inclusions: [field('Command', 'desk')] })), ['Mariana.Desk', 'Mariana.spt']);
  assert.deepEqual(await ids(await f.post({ Query: query('tunnel'), Inclusions: [field('Moniker', 'Desk')],
    Filters: [field('PackageIdentifier', 'mariana.spt', 'CaseInsensitive')] })), ['Mariana.spt']);
  assert.deepEqual(await ids(await f.post({ Filters: [field('ProductCode', code)] })), ['Mariana.spt']);
  assert.deepEqual(await ids(await f.post({ Query: query('D*Switch?roo', 'Wildcard') })), ['Mariana.Desk']);
  assert.deepEqual(await ids(await f.post({ Query: query('spu', 'FuzzySubstring') })), ['Mariana.spt']);
  assert.deepEqual(await ids(await f.post({ MaximumResults: 1 })), ['Mariana.Desk']);
  assert.equal((await f.post({ Query: query('not-a-match') })).status, 204);
});

test('manifest by ID carries the original MSI digest and exact requested older version', async () => {
  const f = fixture();
  const rsp = await f.get('/api/packageManifests/mariana.spt');
  const obj = (await rsp.json()).Data;
  assert.equal(obj.PackageIdentifier, 'Mariana.spt');
  assert.deepEqual(obj.Versions.map(x => x.PackageVersion), ['0.26.58', '0.26.9']);
  assert.equal(obj.Versions[0].Installers[0].InstallerSha256, 'A'.repeat(64));
  assert.equal(obj.Versions[0].Installers[0].InstallerType, 'msi');
  assert.equal(obj.Versions[0].Installers[0].ProductCode, code);
  const old = await f.get('/packageManifests/Mariana.spt?Version=0.26.9');
  assert.deepEqual((await old.json()).Data.Versions.map(p => p.PackageVersion), ['0.26.9']);
  assert.equal((await f.get('/packageManifests/Mariana.spt?Version=0.26.10')).status, 204);
  assert.equal((await f.get('/packageManifests/Mariana.spt?Channel=beta')).status, 204);
});

test('portable ZIP uses v1.4 nested installer fields; Nullsoft binds EXE', async () => {
  const nullsoft = { ...base, installers: [{ ...base.installers[0], type: 'nullsoft', url: installerUrl('exe') }] };
  const f = fixture([portable, nullsoft]);
  const result = await f.get('/packageManifests/Mariana.Desk');
  const descriptor = (await result.json()).Data.Versions[0].Installers[0];
  assert.equal(descriptor.InstallerType, 'zip');
  assert.equal(descriptor.NestedInstallerType, 'portable');
  assert.deepEqual(descriptor.NestedInstallerFiles, [{ RelativeFilePath: 'build-0.26.58/desk.exe', PortableCommandAlias: 'desk' }]);
  assert.equal((await (await f.get('/packageManifests/Mariana.spt')).json()).Data.Versions[0].Installers[0].InstallerType, 'nullsoft');
});

test('bad methods, version, path and oversized/malformed requests fail without reaching catalog', async () => {
  const f = fixture();
  assert.equal((await f.get('/packageManifests/Mariana.spt', 'PUT')).status, 405);
  assert.equal((await f.get('/packageManifests/Mariana.spt', 'GET', { Version: '2.0.0' })).status, 400);
  assert.equal((await f.get('/packageManifests/%2F..')).status, 400);
  assert.equal((await f.get('/does-not-exist')).status, 404);
  assert.equal((await f.post('{')).status, 400);
  assert.equal((await f.post({ Query: query('a'.repeat(33000)) })).status, 400);
  assert.equal((await f.post({ Query: query('a', 'Bogus') })).status, 400);
  assert.equal(f.calls.length, 0);
});

test('fixed upstream, bounded cache and concurrent fetch coalescing', async () => {
  const f = fixture();
  const results = await Promise.all([f.get('/packageManifests/Mariana.Desk?url=https://evil.example'), f.post({})]);
  assert(results.every(x => x.status === 200));
  assert.equal(f.calls.length, 1);
  assert.equal(f.calls[0][0], 'https://supermarsx.github.io/desk-switcheroo/package-feed/catalog.json');
  assert.equal(f.calls[0][1].redirect, 'error');
  f.setTime(60_001);
  assert.equal((await f.post({})).status, 200);
  assert.equal(f.calls.length, 2);
});

test('unsafe release data never reaches a client, source retries and recovers', async () => {
  for (const change of [{ url: 'https://evil.example/setup.msi' }, { sha256: 'a' }, { type: 'zip', url: installerUrl('zip'), nestedFile: '../evil.exe' }]) {
    const f = fixture([{ ...base, installers: [{ ...base.installers[0], ...change }] }]);
    assert.equal((await f.post({})).status, 503);
    f.setNext(() => Response.json({ packages: [base] }));
    assert.equal((await f.post({})).status, 200);
  }
  const f = fixture();
  f.setNext(() => { throw Error('Upstream timeout'); });
  assert.equal((await f.post({})).status, 503);
  f.setNext(() => Response.json({ packages: [base] }));
  assert.equal((await f.post({})).status, 200);
});

test('synchronous upstream errors also clear the in-flight slot', async () => {
  let n = 0;
  const w = createWorker({ fetchCatalog: () => {
    if (++n === 1) throw Error('offline');
    return Response.json({ packages: [base] });
  } });
  const request = () => new Request(origin + '/packageManifests/Mariana.spt');
  assert.equal((await w.fetch(request())).status, 503);
  assert.equal((await w.fetch(request())).status, 200);
});
