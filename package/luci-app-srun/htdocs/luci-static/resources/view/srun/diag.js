'use strict';
/*
 * Srun 校园网认证 —— 诊断页
 *
 * 后端 /usr/libexec/srun/diag.sh 输出：
 *   {"ok":true,"summary":{"ok":N,"warn":N,"fail":N},
 *    "checks":[{"id","title","status","detail","advice"}], "bundle": "..."}
 *
 * 页面只负责渲染。注意：render() 直接返回自己建的容器即可（这里不涉及
 * form.Map），但**不要**把 LuCI 框架的节点塞进 el()/appendAny 里 —— 见 README 的坑清单。
 */
'require view';
'require fs';
'require ui';

var DIAG_SH = '/usr/libexec/srun/diag.sh';

var COLOR = {
	ok: '#3c763d',
	warn: '#8a6d3b',
	fail: '#a94442'
};
var BG = {
	ok: '#dff0d8',
	warn: '#fcf8e3',
	fail: '#f2dede'
};
var LABEL = {
	ok: '正常',
	warn: '注意',
	fail: '失败'
};

function el(tag, attrs, children) {
	var node = document.createElement(tag);
	var k, v;

	if (attrs) {
		for (k in attrs) {
			if (!Object.prototype.hasOwnProperty.call(attrs, k))
				continue;
			v = attrs[k];
			if (v == null)
				continue;
			if (k === 'class') { node.className = v; }
			else if (k === 'text') { node.textContent = String(v); }
			else if (k === 'style') { node.setAttribute('style', v); }
			else if (typeof v === 'function' && (k === 'click' || k.indexOf('on') === 0)) {
				node.addEventListener(k.indexOf('on') === 0 ? k.substring(2) : k, v);
			}
			else { node.setAttribute(k, String(v)); }
		}
	}

	appendAny(node, children);
	return node;
}

function appendAny(parent, child) {
	var j;

	if (child == null || child === false || child === true)
		return;

	if (Array.isArray(child)) {
		for (j = 0; j < child.length; j++)
			appendAny(parent, child[j]);
		return;
	}

	if (typeof child === 'string' || typeof child === 'number')
		parent.appendChild(document.createTextNode(String(child)));
	else
		parent.appendChild(child);
}

function notify(kind, parts) {
	ui.addNotification(null, el('p', {}, parts), kind);
}

function parseJson(res) {
	var j;
	try {
		j = JSON.parse(res.stdout);
	}
	catch (e) {
		throw new Error(_('后端输出不是合法 JSON：') + String(res.stdout || '').slice(0, 200));
	}
	return j;
}

return view.extend({
	load: function() {
		return null;
	},

	render: function() {
		var self = this;

		this.body = el('div', {});
		this.bundleBox = el('div', { style: 'margin-top:0.5em;color:#666' }, '');

		var btnRun = el('button', { class: 'btn cbi-button cbi-button-action' }, _('运行检查'));
		var btnBundle = el('button', { class: 'btn cbi-button' }, _('运行检查并生成诊断包'));

		this.btnRun = btnRun;
		this.btnBundle = btnBundle;

		btnRun.addEventListener('click', function() { return self.run(false); });
		btnBundle.addEventListener('click', function() { return self.run(true); });

		var root = el('div', {}, [
			el('h2', {}, _('Srun 诊断')),
			el('div', { class: 'cbi-section' }, [
				el('div', { style: 'margin-bottom:0.8em' }, [ btnRun, ' ', btnBundle ]),
				el('p', { style: 'color:#666;margin-top:0' },
					_('检查项：wrapper 完整性、原始账号/身份配置、动态 Name 长度、系统时间、配置下发状态、WAN、DNS 重绑定、AAAA 解析、IPv6 NAT、socat、中继监听、开机服务、最近的失败日志。')),
				this.bundleBox,
				this.body
			])
		]);

		/* 打开页面就跑一次，省得用户还要点 */
		setTimeout(function() { self.run(false); }, 0);

		return root;
	},

	setBusy: function(busy) {
		this.busy = busy;
		if (this.btnRun)
			this.btnRun.disabled = busy;
		if (this.btnBundle)
			this.btnBundle.disabled = busy;
	},

	run: function(withBundle) {
		var self = this;

		if (this.busy)
			return Promise.resolve();

		this.setBusy(true);
		this.body.textContent = '';
		this.body.appendChild(el('p', { style: 'color:#666' },
			withBundle ? _('正在运行检查并生成诊断包（可能需要十几秒）…') : _('正在运行检查…')));

		var args = withBundle ? ['--bundle'] : [];

		return fs.exec(DIAG_SH, args).then(function(res) {
			if (res.code !== 0)
				throw new Error((res.stderr || '').trim() || ('diag.sh exit ' + res.code));
			return parseJson(res);
		}).then(function(j) {
			self.show(j);
		}).catch(function(err) {
			self.body.textContent = '';
			self.body.appendChild(el('div', { class: 'alert-message error' },
				_('诊断失败：') + ((err && err.message) ? err.message : String(err))));
		}).then(function() {
			self.setBusy(false);
		});
	},

	show: function(j) {
		var self = this;
		var sum = j.summary || {};
		var checks = j.checks || [];

		this.body.textContent = '';
		this.bundleBox.textContent = '';

		if (j.bundle) {
			this.bundleBox.appendChild(el('div', { style: 'margin:0.3em 0;color:#3c763d' },
				_('诊断包已生成：') + j.bundle + _('（已脱敏）')));
			this.bundleBox.appendChild(el('div', { style: 'color:#666' },
				_('取回：scp root@<路由器>:') + j.bundle + _(' .')));
		}

		this.body.appendChild(el('div', { style: 'margin:0.8em 0' }, [
			el('span', { style: 'padding:0.2em 0.6em;border-radius:3px;background:' + BG.ok + ';color:' + COLOR.ok },
				_('正常 ') + (sum.ok || 0)),
			' ',
			el('span', { style: 'padding:0.2em 0.6em;border-radius:3px;background:' + BG.warn + ';color:' + COLOR.warn },
				_('注意 ') + (sum.warn || 0)),
			' ',
			el('span', { style: 'padding:0.2em 0.6em;border-radius:3px;background:' + BG.fail + ';color:' + COLOR.fail },
				_('失败 ') + (sum.fail || 0))
		]));

		if (!checks.length) {
			this.body.appendChild(el('p', {}, _('没有检查结果。')));
			return;
		}

		var rows = [];
		var i, c;
		for (i = 0; i < checks.length; i++) {
			c = checks[i];
			rows.push(el('tr', {}, [
				el('td', { style: 'white-space:nowrap' }, [
					el('span', {
						style: 'padding:0.1em 0.5em;border-radius:3px;background:' +
							(BG[c.status] || '#eee') + ';color:' + (COLOR[c.status] || '#666')
					}, _(LABEL[c.status] || c.status))
				]),
				el('td', { style: 'white-space:nowrap' }, c.title || c.id || ''),
				el('td', { style: 'word-break:break-all' }, c.detail || ''),
				el('td', { style: 'color:#666;word-break:break-all' }, c.advice || '')
			]));
		}

		this.body.appendChild(el('table', { class: 'table' }, [
			el('thead', {}, [
				el('tr', {}, [
					el('th', {}, _('结果')),
					el('th', {}, _('检查项')),
					el('th', {}, _('详情')),
					el('th', {}, _('建议'))
				])
			]),
			el('tbody', {}, rows)
		]));
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
