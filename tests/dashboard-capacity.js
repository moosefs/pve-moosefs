#!/usr/bin/env node
// Usage: node tests/dashboard-capacity.js <pvemanagerlib.js with our changes>
// Runs the dashboard's resource listener from the patched file against made-up
// storages and checks the storage total it shows.
'use strict';
const fs = require('fs');
const assert = require('assert');

const file = process.argv[2];
if (!file) {
    console.error('usage: node tests/dashboard-capacity.js <patched pvemanagerlib.js>');
    process.exit(2);
}
const source = fs.readFileSync(file, 'utf8');

// From our code to the end of the listener that follows it.
const begin = source.indexOf('// pve-moosefs capacity: begin');
assert(begin >= 0, 'the capacity code is in the file');
const listenerStart = source.indexOf("me.mon(PVE.data.ResourceStore, 'load', function (curstore, results) {", begin);
assert(listenerStart >= 0, 'the dashboard listener follows it');
const listenerEnd = source.indexOf('me.updateLayout(true);\n        });\n', listenerStart);
assert(listenerEnd >= 0, 'the end of the dashboard listener is found');
const body = source.slice(begin, listenerEnd) + 'me.updateLayout(true);\n        });\n';

const TB = 1e12, GiB = 2 ** 30;

// A dashboard with Proxmox's UI pieces replaced by stubs.
function dashboard({ selected = '' } = {}) {
    const requests = [];
    const shown = [];
    let listener;
    const me = {
        mon: (store, event, fn) => { listener = fn; },
        updateLayout: () => {},
    };
    const Ext = {
        String: { format: (fmt, ...args) => fmt.replace(/\{(\d+)\}/g, (_, i) => String(args[i])) },
        Object: { isEmpty: (o) => Object.keys(o).length === 0 },
    };
    const Proxmox = { Utils: { API2Request: (opts) => requests.push(opts), render_size: (n) => n } };
    const PVE = { data: { ResourceStore: {} } };
    const stat = (onUpdate) => ({ updateValue: onUpdate || (() => {}) });
    const run = new Function('me', 'Ext', 'Proxmox', 'PVE', 'gettext', 'sp', 'gridstore',
        'cpustat', 'memorystat', 'storagestat', 'gueststatus', body);
    run(me, Ext, Proxmox, PVE, (s) => s, { get: () => selected }, { getById: () => null },
        stat(), stat(), stat((ratio, text) => {
            const [used, total] = text.split(' of ').map(Number);
            shown.push({ used, total });
        }), { updateValues: () => {} });
    return {
        requests,
        // The storage list the dashboard asked for.
        answer: (storages) => requests.shift().success({ result: { data: storages } }),
        load: (resources) => {
            listener(null, resources.map((data) => ({ data: { type: 'storage', ...data } })));
            return shown[shown.length - 1];
        },
    };
}

const storage = (storeid, node, maxdisk, disk, extra = {}) => ({
    id: `storage/${node}/${storeid}`, storage: storeid, node, shared: 1,
    status: 'available', plugintype: 'moosefs', maxdisk, disk, ...extra,
});
const local = (node) => ({
    id: `storage/${node}/local`, storage: 'local', node, shared: 0,
    status: 'available', plugintype: 'dir', maxdisk: 2 * TB, disk: 1 * TB,
});
const configs = [
    { storage: 'test', type: 'moosefs', mfsmaster: '192.168.1.201' },
    { storage: 'big', type: 'moosefs', mfsmaster: '192.168.1.201' },
    { storage: 'block', type: 'moosefs', mfsmaster: '192.168.1.201', mfsport: '9421' },
    { storage: 'other', type: 'moosefs', mfsmaster: 'mfsmaster.example' },
];
const cluster = [
    storage('test', 'pyrus', 200 * GiB, 0),
    storage('test', 'arrow', 200 * GiB, 0),
    storage('big', 'pyrus', 33 * TB, 20 * TB),
    storage('big', 'arrow', 33 * TB, 20 * TB),
    storage('block', 'pyrus', 33 * TB, 20 * TB),
    storage('block', 'arrow', 33 * TB, 20 * TB),
];

let failed = 0;
function test(name, fn) {
    try {
        fn();
    } catch (e) {
        failed = 1;
        console.log(`FAIL ${name}: ${e.message}`);
    }
}

test('the storage list is asked for once', () => {
    const d = dashboard();
    assert.strictEqual(d.requests.length, 1);
    assert.strictEqual(d.requests[0].url, '/storage');
});

test('a storage with a quota does not stand in for its cluster', () => {
    const d = dashboard();
    d.answer(configs);
    assert.deepStrictEqual(d.load(cluster), { used: 20 * TB, total: 33 * TB });
});

test('the order of storages does not matter', () => {
    const d = dashboard();
    d.answer(configs);
    assert.deepStrictEqual(d.load([...cluster].reverse()), { used: 20 * TB, total: 33 * TB });
});

test('each MooseFS cluster is counted, and other storages too', () => {
    const d = dashboard();
    d.answer(configs);
    const shown = d.load([...cluster, storage('other', 'pyrus', 5 * TB, 1 * TB),
        local('pyrus'), local('arrow')]);
    assert.deepStrictEqual(shown, { used: 23 * TB, total: 42 * TB });
});

test('offline nodes and storages without a size are left out', () => {
    const d = dashboard();
    d.answer(configs);
    const shown = d.load([storage('big', 'ember', undefined, undefined, { status: 'unknown' }),
        storage('block', 'pyrus', 0, 0), storage('test', 'pyrus', 200 * GiB, 0)]);
    assert.deepStrictEqual(shown, { used: 0, total: 200 * GiB });
});

test('every load starts from zero', () => {
    const d = dashboard();
    d.answer(configs);
    d.load(cluster);
    assert.deepStrictEqual(d.load(cluster), { used: 20 * TB, total: 33 * TB });
});

test('only the storages chosen for the dashboard are counted', () => {
    const d = dashboard({ selected: 'storage/pyrus/test,storage/pyrus/local' });
    d.answer(configs);
    assert.deepStrictEqual(d.load([...cluster, local('pyrus')]),
        { used: 1 * TB, total: 2 * TB + 200 * GiB });
});

test('a MooseFS storage added after the page loaded is recognised', () => {
    const d = dashboard();
    d.answer(configs.slice(0, 2));
    // Until the list is fetched again, it counts on its own.
    assert.deepStrictEqual(d.load(cluster), { used: 40 * TB, total: 66 * TB });
    assert.strictEqual(d.requests.length, 1, 'the storage list is asked for again');
    d.load(cluster);
    assert.strictEqual(d.requests.length, 1, 'but not again while that request is pending');
    d.answer(configs);
    assert.deepStrictEqual(d.load(cluster), { used: 20 * TB, total: 33 * TB });
    assert.strictEqual(d.requests.length, 0, 'and not again once it is known');
});

test('a failed request for the list is tried again', () => {
    const d = dashboard();
    d.requests.shift().failure();
    d.load(cluster);
    assert.strictEqual(d.requests.length, 1);
});

if (!failed) console.log('PASS dashboard capacity');
process.exit(failed);
