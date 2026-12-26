#!/usr/bin/env node
/*
 * build-ipk.js -- 不依赖 OpenWrt SDK 的 ipk 打包器
 *
 * ⚠️ 格式很关键（实测踩过）：
 *   OpenWrt 21.02.7 的 opkg（2021-06 版）只认 **tar.gz 容器**：
 *       gzip( tar( ./debian-binary, ./data.tar.gz, ./control.tar.gz ) )
 *   官方 feed 里的 ipk 就是这个结构（content-type: application/x-gzip，解压后第一项
 *   是 ./debian-binary）。传统的 Debian 式 **ar 归档**在这种 opkg 上会直接报
 *       pkg_init_from_file: Malformed package file
 *   所以默认输出 tar.gz 容器；需要老式 ar 时加 --format=ar。
 *
 * 用法：
 *   node package/build-ipk.js                  # 输出到 package/dist/
 *   node package/build-ipk.js --format=ar      # 老式 ar 容器（旧 opkg）
 *   node package/build-ipk.js --verify         # 校验已生成的 ipk
 *   node package/build-ipk.js --out D:/x
 */

'use strict';

var fs = require('fs');
var path = require('path');
var zlib = require('zlib');

var REPO = path.resolve(__dirname, '..');
var OUT = path.join(__dirname, 'dist');
var MTIME = Number(process.env.SOURCE_DATE_EPOCH || Math.floor(Date.now() / 1000));
var FORMAT = 'tar';          // tar | ar
var VERIFY_ONLY = false;
var TARGET_VERSION = '0.2.1-2';

for (var ai = 2; ai < process.argv.length; ai++) {
	var a = process.argv[ai];
	if (a === '--verify') VERIFY_ONLY = true;
	else if (a === '--format') FORMAT = process.argv[++ai];
	else if (a.indexOf('--format=') === 0) FORMAT = a.split('=')[1];
	else if (a === '--out') OUT = path.resolve(process.argv[++ai]);
	else if (a === '--help' || a === '-h') {
		console.log('usage: node package/build-ipk.js [--format=tar|ar] [--verify] [--out DIR]');
		process.exit(0);
	}
}
if (FORMAT !== 'tar' && FORMAT !== 'ar') {
	console.error('--format 只能是 tar 或 ar');
	process.exit(2);
}

// ---------------------------------------------------------------- tar
function pad(n, width) {
	var s = n.toString(8);
	while (s.length < width - 1) s = '0' + s;
	return s + '\0';
}

function tarHeader(name, mode, size, type) {
	var h = Buffer.alloc(512, 0);
	var put = function (str, off, len) { h.write(str, off, len, 'latin1'); };

	put(name.substring(0, 100), 0, 100);
	put(pad(mode, 8), 100, 8);
	put(pad(0, 8), 108, 8);
	put(pad(0, 8), 116, 8);
	put(pad(size, 12), 124, 12);
	put(pad(MTIME, 12), 136, 12);
	for (var i = 148; i < 156; i++) h[i] = 0x20;
	put(type, 156, 1);
	put('ustar  \0', 257, 8);        // GNU tar magic/version，与官方包一致
	put('root', 265, 5);
	put('root', 297, 5);

	var sum = 0;
	for (var j = 0; j < 512; j++) sum += h[j];
	var cs = sum.toString(8);
	while (cs.length < 6) cs = '0' + cs;
	put(cs + '\0 ', 148, 8);
	return h;
}

function tarAdd(bufs, name, mode, content, isDir) {
	if (isDir) {
		bufs.push(tarHeader(name.replace(/\/?$/, '/'), mode, 0, '5'));
		return;
	}
	var data = Buffer.isBuffer(content) ? content : Buffer.from(content, 'utf8');
	bufs.push(tarHeader(name, mode, data.length, '0'), data);
	var padLen = (512 - (data.length % 512)) % 512;
	if (padLen) bufs.push(Buffer.alloc(padLen, 0));
}

function makeTar(entries) {
	var bufs = [];
	entries.forEach(function (e) { tarAdd(bufs, e.name, e.mode, e.content, e.dir); });
	bufs.push(Buffer.alloc(1024, 0));
	return zlib.gzipSync(Buffer.concat(bufs), { level: 9 });
}

// ---------------------------------------------------------------- ar（仅 --format=ar）
function arMember(name, data) {
	var h = Buffer.alloc(60, 0x20);
	var nm = name.length <= 15 ? name + '/' : name;
	h.write(nm.substring(0, 16), 0, 16, 'latin1');
	h.write(String(MTIME).substring(0, 12).padEnd(12, ' '), 16, 12, 'latin1');
	h.write('0'.padEnd(6, ' '), 28, 6, 'latin1');
	h.write('0'.padEnd(6, ' '), 34, 6, 'latin1');
	h.write('100644'.padEnd(8, ' '), 40, 8, 'latin1');
	h.write(String(data.length).padEnd(10, ' '), 48, 10, 'latin1');
	h.write('`\n', 58, 2, 'latin1');
	var padLen = data.length % 2 ? Buffer.from('\n') : Buffer.alloc(0);
	return Buffer.concat([h, data, padLen]);
}

// ---------------------------------------------------------------- 包定义
// postinst：不再无视关键失败。apply --heal 在未启用/未配置时是安全 no-op，
// 只有 enabled=1 且账号/接口有效时才可能写 wrapper；失败会明示并让 opkg 报错。
var POSTINST_CORE = '#!/bin/sh\n' +
	'[ -n "$IPKG_INSTROOT" ] && exit 0\n' +
	'LOG=/tmp/srun-postinst.log\n' +
	'(\n' +
	'  echo "srun postinst: 90_srun"\n' +
	'  if [ ! -x /etc/uci-defaults/90_srun ]; then echo "missing 90_srun"; exit 1; fi\n' +
	'  /etc/uci-defaults/90_srun || exit $?\n' +
	'  echo "srun postinst: apply --heal"\n' +
	'  if [ ! -x /usr/libexec/srun/apply.sh ]; then echo "missing apply.sh"; exit 1; fi\n' +
	'  /usr/libexec/srun/apply.sh --heal || exit $?\n' +
	'  echo "srun postinst: enable init script"\n' +
	'  /etc/init.d/srun enable || exit $?\n' +
	') >"$LOG" 2>&1\n' +
	'rc=$?\n' +
	'if [ "$rc" -ne 0 ]; then echo "srun postinst failed (rc=$rc):" >&2; tail -n 20 "$LOG" >&2; exit $rc; fi\n' +
	'exit 0\n';

// prerm：先验证恢复来源并原子恢复原版 pppd；恢复失败必须阻塞卸载，绝不覆盖。
// 不是 remove（例如 upgrade）时直接放行，升级过程中不提前还回 pppd。
var PRERM_CORE = '#!/bin/sh\n' +
	'[ -n "$IPKG_INSTROOT" ] && exit 0\n' +
	'[ "$1" = "remove" ] || exit 0\n' +
	'if [ ! -x /usr/libexec/srun/uninstall.sh ]; then\n' +
	'  echo "srun prerm: missing uninstall.sh; refuse unsafe removal" >&2; exit 1\n' +
	'fi\n' +
	'/usr/libexec/srun/uninstall.sh --restore-pppd >/tmp/srun-prerm.log 2>&1\n' +
	'rc=$?\n' +
	'if [ "$rc" -ne 0 ]; then echo "srun prerm: safe pppd restore failed (rc=$rc):" >&2; tail -n 20 /tmp/srun-prerm.log >&2; exit $rc; fi\n' +
	'/etc/init.d/srun stop 2>/dev/null || true\n' +
	'/etc/init.d/srun disable 2>/dev/null || true\n' +
	'exit 0\n';

var POSTINST_LUCI = '#!/bin/sh\n' +
	'[ -n "$IPKG_INSTROOT" ] && exit 0\n' +
	'/etc/init.d/rpcd restart 2>/dev/null\n' +
	'rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache* 2>/dev/null\n' +
	'exit 0\n';

var PACKAGES = [
	{
		name: 'srun-core',
		version: TARGET_VERSION,
		section: 'net',
		depends: 'ppp, ppp-mod-pppoe',
		desc: 'Srun (NCHU) campus network PPPoE authentication core',
		longdesc: [
			'Backend: shared account codec, pppd wrapper, explicit legacy migration,',
			'time gate, dial control, campus DNS support and structured diagnostics.'
		],
		conffiles: ['/etc/config/srun'],
		postinst: POSTINST_CORE,
		prerm: PRERM_CORE,
		trees: [{ src: path.join(REPO, 'package/srun-core/files'), prefix: '' }],
		files: [
			{ src: path.join(REPO, 'router/route-a/pppd-wrapper.sh'), dst: '/usr/share/srun/pppd-wrapper.sh', mode: 493 },
			{ src: path.join(REPO, 'router/diagnostics/collect-diag.sh'), dst: '/usr/share/srun/collect-diag.sh', mode: 493 }
		]
	},
	{
		name: 'luci-app-srun',
		version: TARGET_VERSION,
		section: 'luci',
		depends: 'luci-base, srun-core',
		desc: 'LuCI app for Srun (NCHU) campus network authentication',
		longdesc: ['Status / config / diagnostic pages on top of /usr/libexec/srun/*.sh.'],
		conffiles: [],
		postinst: POSTINST_LUCI,
		prerm: '',
		trees: [
			{ src: path.join(REPO, 'package/luci-app-srun/htdocs'), prefix: '/www' },
			{ src: path.join(REPO, 'package/luci-app-srun/root'), prefix: '' }
		],
		files: []
	}
];

// ---------------------------------------------------------------- 收集
function walk(dir, rel, out) {
	fs.readdirSync(dir, { withFileTypes: true }).forEach(function (e) {
		var full = path.join(dir, e.name);
		var r = rel ? rel + '/' + e.name : e.name;
		if (e.isDirectory()) walk(full, r, out);
		else out.push({ full: full, rel: r });
	});
}

function modeFor(dst) {
	// 原始账号属于个人信息：/etc/config/srun 不允许 world-readable。
	if (dst === '/etc/config/srun') return 384; /* 0600 */
	if (/\.sh$/.test(dst)) return 493;
	if (/^\/etc\/(uci-defaults|init\.d)\//.test(dst)) return 493;
	return 420;
}

function collect(pkg) {
	var files = [];
	pkg.trees.forEach(function (t) {
		var list = [];
		walk(t.src, '', list);
		list.forEach(function (f) {
			var dst = (t.prefix + '/' + f.rel).replace(/\/+/g, '/');
			files.push({ src: f.full, dst: dst, mode: modeFor(dst) });
		});
	});
	pkg.files.forEach(function (f) { files.push({ src: f.src, dst: f.dst, mode: f.mode || 420 }); });
	files.sort(function (a, b) { return a.dst < b.dst ? -1 : a.dst > b.dst ? 1 : 0; });
	return files;
}

function buildDataTar(files) {
	var entries = [{ name: './', mode: 493, dir: true }];
	var seen = { '/': 1 };

	files.forEach(function (f) {
		var parts = f.dst.split('/').filter(Boolean);
		var acc = '';
		for (var i = 0; i < parts.length - 1; i++) {
			acc += '/' + parts[i];
			if (seen[acc]) continue;
			seen[acc] = 1;
			entries.push({ name: './' + parts.slice(0, i + 1).join('/'), mode: 493, dir: true });
		}
	});
	entries.sort(function (a, b) { return a.name < b.name ? -1 : a.name > b.name ? 1 : 0; });

	files.forEach(function (f) {
		entries.push({ name: '.' + f.dst, mode: f.mode, content: fs.readFileSync(f.src) });
	});
	return makeTar(entries);
}

function buildControl(pkg, files) {
	var kb = Math.max(1, Math.round(files.reduce(function (s, f) { return s + fs.statSync(f.src).size; }, 0) / 1024));

	var lines = [
		'Package: ' + pkg.name,
		'Version: ' + pkg.version,
		'Depends: ' + pkg.depends,
		'Section: ' + pkg.section,
		'Priority: optional',
		'Maintainer: NCHU Network Authentication contributors',
		'Architecture: all',
		'Installed-Size: ' + kb,
		'Description: ' + pkg.desc
	];
	pkg.longdesc.forEach(function (l) { lines.push(' ' + l); });
	lines.push('');

	var entries = [{ name: './', mode: 493, dir: true }];
	entries.push({ name: './control', mode: 420, content: lines.join('\n') });
	if (pkg.conffiles.length)
		entries.push({ name: './conffiles', mode: 420, content: pkg.conffiles.join('\n') + '\n' });
	if (pkg.postinst)
		entries.push({ name: './postinst', mode: 493, content: pkg.postinst });
	if (pkg.prerm)
		entries.push({ name: './prerm', mode: 493, content: pkg.prerm });
	return makeTar(entries);
}

// ---------------------------------------------------------------- 容器
function buildContainer(dataGz, controlGz) {
	if (FORMAT === 'ar') {
		var parts = [Buffer.from('!<arch>\n', 'latin1')];
		parts.push(arMember('debian-binary', Buffer.from('2.0\n')));
		parts.push(arMember('control.tar.gz', controlGz));
		parts.push(arMember('data.tar.gz', dataGz));
		return Buffer.concat(parts);
	}
	// OpenWrt 21.02 的 opkg 认这个：gzip(tar(./debian-binary, ./data.tar.gz, ./control.tar.gz))
	return makeTar([
		{ name: './debian-binary', mode: 420, content: '2.0\n' },
		{ name: './data.tar.gz', mode: 420, content: dataGz },
		{ name: './control.tar.gz', mode: 420, content: controlGz }
	]);
}

// ---------------------------------------------------------------- 校验
function readAr(buf) {
	var members = [], off = 8;
	while (off + 60 <= buf.length) {
		var h = buf.subarray(off, off + 60);
		var raw = h.toString('latin1', 0, 16);
		if (raw === ' '.repeat(16)) break;
		var size = parseInt(h.toString('latin1', 48, 58).trim(), 10) || 0;
		members.push({ name: raw.replace(/\/$/, '').trim(), data: buf.subarray(off + 60, off + 60 + size) });
		off += 60 + size + (size % 2);
	}
	return members;
}

function readTar(buf) {
	var out = [], off = 0;
	while (off + 512 <= buf.length) {
		var h = buf.subarray(off, off + 512);
		if (h.every(function (b) { return b === 0; })) break;
		var name = h.toString('latin1', 0, 100).replace(/\0.*$/, '');
		var mode = parseInt(h.toString('latin1', 100, 108).trim(), 8) || 0;
		var size = parseInt(h.toString('latin1', 124, 136).trim(), 8) || 0;
		out.push({ name: name, mode: mode, size: size, type: h.toString('latin1', 156, 157),
			data: buf.subarray(off + 512, off + 512 + size) });
		off += 512 + Math.ceil(size / 512) * 512;
	}
	return out;
}

function readContainer(buf) {
	if (buf[0] === 0x1f && buf[1] === 0x8b) {
		var map = {};
		readTar(zlib.gunzipSync(buf)).forEach(function (e) {
			map[e.name.replace(/^\.\//, '')] = e.data;
		});
		return { kind: 'tar.gz', map: map };
	}
	if (buf.toString('latin1', 0, 8) === '!<arch>\n') {
		var m = {};
		readAr(buf).forEach(function (e) { m[e.name] = e.data; });
		return { kind: 'ar', map: m };
	}
	throw new Error('既不是 gzip 也不是 ar');
}

function verify(file) {
	console.log('\n== ' + path.basename(file) + ' (' + fs.statSync(file).size + ' 字节) ==');
	var c = readContainer(fs.readFileSync(file));
	console.log('  容器格式: ' + c.kind);
	console.log('  成员: ' + Object.keys(c.map).join(', '));

	var db = c.map['debian-binary'];
	if (!db || db.toString().trim() !== '2.0') throw new Error('debian-binary 缺失或不是 2.0');
	if (!c.map['control.tar.gz']) throw new Error('缺 control.tar.gz');
	if (!c.map['data.tar.gz']) throw new Error('缺 data.tar.gz');

	console.log('  debian-binary = ' + JSON.stringify(db.toString('latin1')));
	console.log('  -- control.tar.gz --');
	readTar(zlib.gunzipSync(c.map['control.tar.gz'])).forEach(function (e) {
		console.log('     ' + (e.type === '5' ? 'd' : '-') + ' ' + e.mode.toString(8) + ' ' + e.name);
		if (e.name === './control' || e.name === 'control')
			e.data.toString().split('\n').forEach(function (l) { if (l) console.log('        | ' + l); });
	});
	var data = readTar(zlib.gunzipSync(c.map['data.tar.gz']));
	console.log('  -- data.tar.gz (' + data.length + ' 项) --');
	data.forEach(function (e) {
		if (e.type !== '5') console.log('     - ' + e.mode.toString(8) + ' ' + e.name);
	});
}

// ---------------------------------------------------------------- main
if (VERIFY_ONLY) {
	if (!fs.existsSync(OUT)) { console.error('输出目录不存在'); process.exit(1); }
	var found = fs.readdirSync(OUT).filter(function (f) { return /\.ipk$/.test(f); });
	if (!found.length) { console.error('没有找到 ipk'); process.exit(1); }
	found.forEach(function (f) { verify(path.join(OUT, f)); });
	process.exit(0);
}

fs.mkdirSync(OUT, { recursive: true });
console.log('容器格式: ' + FORMAT + '   输出: ' + OUT);

PACKAGES.forEach(function (pkg) {
	var files = collect(pkg);
	if (pkg.name === 'srun-core') {
		var required = ['/usr/libexec/srun/codec.sh', '/usr/libexec/srun/migrate.sh', '/usr/libexec/srun/redial.sh', '/usr/libexec/srun/uninstall.sh', '/usr/share/srun/pppd-wrapper.sh', '/etc/uci-defaults/90_srun'];
		required.forEach(function (dst) {
			if (!files.some(function (f) { return f.dst === dst; })) throw new Error('srun-core 缺少必需文件: ' + dst);
		});
		var cfg = files.filter(function (f) { return f.dst === '/etc/config/srun'; })[0];
		if (!cfg || cfg.mode !== 384) throw new Error('/etc/config/srun 必须是 0600');
	}
	var ipk = buildContainer(buildDataTar(files), buildControl(pkg, files));
	var file = path.join(OUT, pkg.name + '_' + pkg.version + '_all.ipk');
	fs.writeFileSync(file, ipk);
	console.log('  ' + path.basename(file) + '  ' + ipk.length + 'B  ' + files.length + ' 个文件');
});

console.log('\n校验:');
PACKAGES.forEach(function (pkg) {
	verify(path.join(OUT, pkg.name + '_' + pkg.version + '_all.ipk'));
});
