'use strict';

// 离线加载实际配置页，模拟 LuCI 控件和 RPC 边界，不访问路由器。
const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const source = fs.readFileSync(path.resolve(__dirname,
	'../../luci-app-srun/htdocs/luci-static/resources/view/srun/config.js'), 'utf8');
const formValues = {
	enabled: '1', wan_iface: 'campus', account: '20230002', identity: 'teacher',
	wan_password: 'test $value'
};
const sent = [], notices = [];
let changes = {};
class MapStub {
	section(type, id) {
		const map = this;
		return {
			children: [],
			option(kind, name) {
				const field = {
					option: name, map, value() {},
					formvalue(sid) {
						assert.equal(sid, id);
						return formValues[name] ?? this.default ?? '';
					},
					getUIElement() { return { setValue(v) { formValues[name] = v; } }; }
				};
				this.children.push(field);
				return field;
			}
		};
	}
	checkDepends() {}
	async parse() {
		for (const { field, section } of this.srunFields) {
			const v = field.formvalue(section);
			if (field.validate) assert.equal(field.validate(section, v), true);
			if (v) await field.write(section, v);
			else await field.remove(section);
		}
	}
	render() { return this; }
}
const uci = {
	get(pkg, sid, opt) {
		if (pkg === 'network' && sid === 'campus') return opt === 'proto' ? 'pppoe' : {};
		throw Error('Unexpected UCI access');
	},
	async changes() { return changes; }
};
const rpc = {
	async exec(command, args, env) {
		sent.push({command, args, env});
		return { code: 0, stdout: '{"ok":true,"active":false,"message":"saved"}' };
	}
};
const dom = {
	createElement() { return {appendChild() {}, setAttribute() {}}; },
	createTextNode(s) { return s; }
};
const page = new Function('view', 'form', 'uci', 'fs', 'ui', '_', 'document', source)(
	{extend: obj => obj}, {Map: MapStub}, uci, rpc,
	{addNotification(a,b,kind) { notices.push(kind); }}, s => s, dom);
(async () => {
	page.render(null);
	await Promise.all([page.handleSave(), page.handleSaveApply()]);
	assert.equal(sent.length, 1);
	assert.equal(sent[0].command, '/usr/libexec/srun/apply.sh');
	assert.deepEqual(sent[0].args, ['--form']);
	const env = sent[0].env;
	assert.equal(env.SRUN_NEW_PASSWORD, 'test $value');
	assert.equal(env.SRUN_FORM_WAN_IFACE, 'campus');
	assert.equal(env.SRUN_FORM_REBIND_WHITELIST, '1');
	assert.ok(!Object.keys(env).some(k => k.startsWith('SRUN_FORM_RELAY_')));
	assert.equal(formValues.wan_password, '');
	assert.equal(notices[0], 'info');
	const backend = fs.readFileSync(path.join(__dirname, '../files/usr/libexec/srun/apply.sh'), 'utf8');
	const fields = [...new Set(backend.match(/\bSRUN_FORM_[A-Z_]+/g))].filter(k => k !== 'SRUN_FORM_STAGE');
	assert.deepEqual(Object.keys(env).filter(k => k !== 'SRUN_NEW_PASSWORD').sort(), fields.sort());
	await page.handleSave();
	assert.equal(sent[1].env.SRUN_NEW_PASSWORD, undefined);
	changes = {network: [['set','wan','proto','dhcp']]};
	await page.handleSave();
	assert.equal(sent.length, 2);
	assert.equal(notices.at(-1), 'danger');
	console.log('LuCI form / backend fields, double click, credentials and conflict checks passed');
})().catch(e => { console.error(e); process.exitCode = 1; });
