'use strict';

// 在独立目录构建安装包，用替身检查核心包 postinst 的退出码和执行顺序。
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');

const root = fs.mkdtempSync(path.resolve('.tmp-srun-ipk-'));
const windows = process.platform === 'win32';
function member(input, name) {
	const args = ['-xOzf', '-', './' + name];
	return windows ? execFileSync('busybox', ['tar', ...args], { input })
		: execFileSync('tar', args, { input });
}

try {
	// 只复制发行源码。仓库中的 router、archive 和旧 dist 都不能参与构建。
	const src = path.resolve(__dirname, '../..');
	const isolated = path.join(root, 'package');
	for (const rel of ['build-ipk.js', 'srun-core/files', 'luci-app-srun/htdocs', 'luci-app-srun/root']) {
		fs.cpSync(path.join(src, rel), path.join(isolated, rel), {recursive: true});
	}
	execFileSync(process.execPath, ['package/build-ipk.js', '--out', root], {cwd: root});
	const packages = fs.readdirSync(root).filter(f => f.endsWith('.ipk'));
	assert.equal(packages.length, 2);
	const core = fs.readFileSync(path.join(root, packages.find(f => f.startsWith('srun-core_'))));
	const payload = member(core, 'data.tar.gz');
	for (const script of ['pppd-wrapper.sh', 'collect-diag.sh']) {
		const rel = 'usr/share/srun/' + script;
		assert.deepEqual(member(payload, rel), fs.readFileSync(path.join(src, 'srun-core/files', rel)), rel);
	}
	// Both archives must be free of the retired script, LuCI fields and RPC grants.
	for (const file of packages) {
		const ipk = fs.readFileSync(path.join(root, file));
		for (const part of ['control.tar.gz', 'data.tar.gz']) {
			const data = require('node:zlib').gunzipSync(member(ipk, part)).toString('utf8');
			assert.doesNotMatch(data, /relay\.sh|relay_(enabled|domain|base_ip|resolver|iface|ports)|\bsocat\b|SRUN_FORM_RELAY_|\bnat66\b/i);
			if (part === 'data.tar.gz') assert.match(data, /rebind_whitelist/);
		}
	}
	const post = member(member(core, 'control.tar.gz'), 'postinst').toString()
		.replaceAll('/etc/uci-defaults/90_srun', './init')
		.replaceAll('/usr/libexec/srun/apply.sh', './apply')
		.replaceAll('/etc/init.d/srun', './enable')
		.replaceAll('/tmp/srun-postinst.log', './log');
	assert.doesNotMatch(post, /\/(etc|tmp|usr)\//);
	const commands = ['init', 'apply', 'enable'];
	for (const failure of [...commands, 'none', 'image']) {
		for (const name of commands) {
			const stub = '#!/bin/sh\necho ' + name + ' >> calls\necho executed-' +
				name + '\nexit ' + (failure === name ? 9 : 0) + '\n';
			fs.writeFileSync(path.join(root, name), stub, {mode: 0o755});
		}
		const calls = path.join(root, 'calls');
		fs.writeFileSync(calls, '');
		const res = spawnSync(windows ? 'busybox' : 'sh', windows ? ['sh', '-c', post] : ['-c', post], {
			cwd: root, encoding: 'utf8', env: {...process.env, IPKG_INSTROOT: failure === 'image' ? root : ''}
		});
		if (res.error) throw res.error;
		const index = commands.indexOf(failure);
		assert.equal(res.status, index < 0 ? 0 : 9, res.stderr);
		if (index >= 0) assert.ok(res.stderr.includes('executed-' + failure), res.stderr);
		const expected = failure === 'image' ? [] : commands.slice(0, index < 0 ? commands.length : index + 1);
		assert.deepEqual(fs.readFileSync(calls, 'utf8').split(/\r?\n/).filter(Boolean), expected);
	}
	console.log('IPK core postinst exit status, logs and execution order passed');
} finally {
	fs.rmSync(root, {recursive: true, force: true});
}
