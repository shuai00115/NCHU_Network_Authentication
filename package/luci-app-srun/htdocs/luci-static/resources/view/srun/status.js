'use strict';
/*
 * Srun 校园网认证 —— 状态页
 *
 * 数据全部来自 /usr/libexec/srun/status.sh（后端做所有判断，这里只渲染）。
 * 轮询用 --fast，手动「刷新」走全量。
 *
 * 为了不依赖 LuCI 的 E()/dom，这里只用原生 DOM 构建节点（最稳）。
 */
'require view';
'require poll';
'require fs';
'require ui';

var STATUS_SH = '/usr/libexec/srun/status.sh';
var APPLY_SH = '/usr/libexec/srun/apply.sh';
var DIAL_SH = '/usr/libexec/srun/dial.sh';
var HANGUP_SH = '/usr/libexec/srun/hangup.sh';
var REDIAL_SH = '/usr/libexec/srun/redial.sh';

var LAMP_COLOR = {
	connected: '#5cb85c',
	unconfirmed: '#f0ad4e',
	dialing: '#f0ad4e',
	time_wait: '#f0ad4e',
	unauth: '#999999',
	unconfigured: '#999999',
	disabled: '#cccccc',
	broken: '#d9534f'
};

function el(tag, attrs, children) {
	var node = document.createElement(tag);
	var i, k, v;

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

/* 把任意东西安全地放进 DOM：
 *   null/false/true -> 忽略；数组 -> 递归；字符串/数字 -> 文本节点；
 *   其它 -> 当 Node（含 DocumentFragment / 元素）直接 append。
 *
 * 为什么需要这个：LuCI 的 form.Map.render() 在不同版本里返回的可能是
 * 单个元素，也可能是数组或 DocumentFragment。原来的写法直接把返回值当
 * 子节点 append，碰上数组就在浏览器里抛
 *   TypeError: Failed to execute 'appendChild' on 'Node':
 *              parameter 1 is not of type 'Node'
 */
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

function runScript(path, args) {
	return fs.exec(path, args || []).then(function(res) {
		if (res.code !== 0) {
			var msg = (res.stderr || '').trim() || (path + ' exit ' + res.code);
			throw new Error(msg);
		}
		return res;
	});
}

function runJson(path, args) {
	/* 动作脚本即使失败/超时也输出一行 JSON（退出码 1）；先解析 JSON，
	 * 让页面能展示明确的 code/message，不要把真实错误吞成 "exit 1"。 */
	return fs.exec(path, args).then(function(res) {
		var text = String(res.stdout || '').trim();
		if (text) {
			try {
				var r = JSON.parse(text);
				if (r.ok == null) r.ok = (res.code === 0);
				return r;
			}
			catch (e) {
				throw new Error(_('后端输出不是合法 JSON：') + text.slice(0, 200));
			}
		}
		throw new Error((res.stderr || '').trim() || (path + ' exit ' + res.code));
	});
}

function loadStatus(fast) {
	return runScript(STATUS_SH, fast ? ['--fast'] : []).then(function(res) {
		try { return JSON.parse(res.stdout); }
		catch (e) { throw new Error(_('status.sh 输出不是合法 JSON：') + String(res.stdout || '').slice(0, 200)); }
	});
}

function fmtBool(v) { return v ? _('是') : _('否'); }
function dash(v) { return (v == null || v === '') ? '—' : String(v); }

/* 一行「标签 : 值」 */
function row(label, value) {
	return el('tr', { 'class': 'tr' }, [
		el('td', { 'class': 'td', style: 'width:34%;white-space:nowrap;color:#666' }, label),
		el('td', { 'class': 'td', style: 'word-break:break-all' }, value)
	]);
}

function table(rows) {
	return el('table', { 'class': 'table' }, [ el('tbody', {}, rows) ]);
}

return view.extend({
	load: function() {
		return loadStatus(false).catch(function(err) {
			return { _error: err.message || String(err) };
		});
	},

	render: function(status) {
		var self = this;

		this.lastJson = null;
		this.busy = false;
		this.canHangup = false;

		this.buttons = {
			dial: el('button', { 'class': 'btn cbi-button cbi-button-action' }, _('立即拨号')),
			hangup: el('button', { 'class': 'btn cbi-button cbi-button-reset' }, _('断开')),
			redial: el('button', { 'class': 'btn cbi-button cbi-button-apply' }, _('重拨')),
			heal: el('button', { 'class': 'btn cbi-button cbi-button-action' }, _('一键自愈')),
			refresh: el('button', { 'class': 'btn cbi-button' }, _('刷新'))
		};

		this.buttons.hangup.disabled = true;
		this.buttons.dial.addEventListener('click', function() { return self.act(DIAL_SH, [], _('拨号')); });
		this.buttons.hangup.addEventListener('click', function() { return self.act(HANGUP_SH, [], _('断开')); });
		this.buttons.redial.addEventListener('click', function() { return self.redial(); });
		this.buttons.heal.addEventListener('click', function() {
			return self.act(APPLY_SH, ['--heal'], _('一键自愈'));
		});
		this.buttons.refresh.addEventListener('click', function() { return self.refresh(true); });

		this.body = el('div', {});

		var root = el('div', {}, [
			el('h2', {}, _('Srun 校园网认证')),
			el('div', { 'class': 'cbi-section' }, [
				el('div', { style: 'margin-bottom:1em' }, [
					this.buttons.dial, ' ', this.buttons.hangup, ' ',
					this.buttons.redial, ' ', this.buttons.heal, ' ',
					this.buttons.refresh
				]),
				el('div', { 'class': 'alert-message warning', style: 'margin-bottom:1em' },
					_('操作按钮调用 /usr/libexec/srun/*.sh；拨号前会检查 wrapper / 原始账号与身份 / 对时闸门，失败原因会直接显示。'))
			]),
			this.body
		]);

		if (status && status._error) {
			this.body.appendChild(el('div', { 'class': 'alert-message error' },
				_('读取状态失败：') + status._error));
		}
		else {
			this.update(status);
		}

		poll.add(function() {
			return self.refresh(false);
		}, 5);

		return root;
	},

	refresh: function(full) {
		var self = this;
		return loadStatus(!full).then(function(st) {
			self.update(st);
			return st;
		}).catch(function(err) {
			self.body.textContent = '';
			self.body.appendChild(el('div', { 'class': 'alert-message error' },
				_('读取状态失败：') + (err.message || String(err))));
		});
	},

	act: function(path, args, label) {
		var self = this;
		if (this.busy)
			return Promise.resolve();
		this.setBusy(true);

		return runJson(path, args).then(function(r) {
			if (r.ok)
				ui.addNotification(null, el('p', {}, label + '：' + (r.message || _('完成'))), 'info');
			else
				ui.addNotification(null, el('p', {}, label + '失败：' + (r.message || _('未知错误'))), 'danger');
			return self.refresh(true);
		}).catch(function(err) {
			ui.addNotification(null, el('p', {}, label + '失败：' + (err.message || String(err))), 'danger');
		}).then(function() {
			self.setBusy(false);
		});
	},

	redial: function() {
		var self = this;
		if (this.busy)
			return Promise.resolve();
		this.setBusy(true);
		ui.addNotification(null, el('p', {}, _('正在断开旧会话（等待确认旧会话消失）…')), 'info');

		return runJson(REDIAL_SH, ['--phase', 'down', '--wait', '4']).then(function(r) {
			if (!r.ok) {
				ui.addNotification(null, el('p', {}, _('断开失败：') + (r.message || _('未知错误'))), 'danger');
				return null;
			}
			ui.addNotification(null, el('p', {}, _('正在连接新会话（等待连接确认）…')), 'info');
			return runJson(REDIAL_SH, ['--phase', 'up', '--wait', '5']);
		}).then(function(r) {
			if (!r) return;
			if (r.ok)
				ui.addNotification(null, el('p', {}, _('重拨成功：') + (r.message || '')), 'info');
			else if (r.code === 'IFUP_FAILED')
				ui.addNotification(null, el('p', {}, _('拨号失败：') + (r.message || _('未知错误'))), 'danger');
			else if (r.code === 'TIMEOUT')
				ui.addNotification(null, el('p', {}, _('等待连接超时：') + (r.message || _('未知错误'))), 'danger');
			else
				ui.addNotification(null, el('p', {}, _('重拨失败：') + (r.message || _('未知错误'))), 'danger');
		}).catch(function(err) {
			ui.addNotification(null, el('p', {}, _('重拨失败：') + (err.message || String(err))), 'danger');
		}).then(function() {
			self.setBusy(false);
			return self.refresh(true);
		});
	},

	setBusy: function(busy) {
		var k;
		this.busy = busy;
		for (k in this.buttons)
			this.buttons[k].disabled = busy || (k === 'hangup' && !this.canHangup);
	},

	update: function(st) {
		var self = this;
		this.canHangup = !!(st.enabled && (st.active || st.setup_state === 'legacy_pending') &&
			st.wan && st.wan.iface_valid && st.wan.pppoe_session);
		this.buttons.hangup.disabled = this.busy || !this.canHangup;
		var json = JSON.stringify(st);

		if (json === this.lastJson)
			return;
		this.lastJson = json;

		this.body.textContent = '';

		var color = LAMP_COLOR[st.state] || '#999999';
		var lamp = el('span', {
			style: 'display:inline-block;width:0.85em;height:0.85em;border-radius:50%;' +
				'margin-right:0.5em;vertical-align:middle;background:' + color
		});

		var warnCount = (st.warnings || []).length;

		/* ---------- 头部：状态灯 ---------- */
		this.body.appendChild(el('div', { 'class': 'cbi-section' }, [
			el('h3', {}, [ lamp, (st.state_text || st.state || '') ]),
			el('p', { style: 'color:#666;margin-top:0' }, dash(st.state_reason)),
			el('p', { style: 'color:#666;margin-top:0' },
				_('采集时间：') + dash(st.ts) + _('（status.sh ' + dash(st.version) + '）') +
				(warnCount ? _('　警告 ') + warnCount + _(' 项') : _('　无警告')))
		]));

		/* ---------- 认证核心：counter 与本地时间并排 ---------- */
		this.body.appendChild(el('div', { 'class': 'cbi-section' }, [
			el('h3', {}, _('认证')),
			table([
				row(_('状态'), (st.state_text || '') + ' (' + dash(st.state) + ')'),
				row(_('配置阶段'), dash(st.setup_state) + '　' + (st.active ? _('已生效') : _('未生效')) +
					(st.state_code ? _('（') + st.state_code + _('）') : '')),
				row(_('认证状态'), _('尚未确认：本版本不查询认证服务器；仅展示接口、PPPoE 会话和 IPv4 的网络层结果')),
				el('tr', { 'class': 'tr' }, [
					el('td', { 'class': 'td', style: 'width:34%;color:#666' }, _('当前 counter')),
					el('td', { 'class': 'td' }, [
						el('code', {}, dash((st.auth || {}).counter)),
						el('span', { style: 'color:#666' }, '　←→　'),
						el('span', {}, _('本地时间：') + dash((st.time || {}).now))
					])
				]),
				row(_('Name 长度（实际 / 动态期望）'),
					dash((st.auth || {}).name_len) + ' / ' + dash((st.auth || {}).expected_len) + _(' 字节') +
					((st.auth || {}).name_len_ok ? _('　✔') : _('　✘'))),
				row(_('counter 位数 / encoded 长度'),
					dash((st.auth || {}).counter_hex_len) + ' / ' + dash((st.auth || {}).encoded_len) + _(' 字节（值不显示）')),
				row(_('模型'), dash(st.model)),
				row(_('身份 / realm'),
					dash((st.config || {}).identity) + ' / ' + dash((st.config || {}).realm) +
					((st.config || {}).realm_override ? _('（realm_override 覆盖）') : '')),
				row(_('原始账号'),
					(st.config || {}).account_configured
						? (_('已配置：') + dash((st.config || {}).account_len) + _(' 字节（内容不显示）'))
						: _('未配置')),
				row(_('账号编码'),
					(st.auth || {}).ok ? _('可用（仅按 codec 动态推导）') : (_('不可用：') + dash((st.auth || {}).reason))),
				row(_('拨号模式'),
					(st.dial_mode === 'auto' ? _('自动') : _('手动')) +
					(_('（autodial=') + fmtBool((st.config || {}).autodial) + '）')),
				row(_('上次拨号'),
					(st.auth || {}).last_attempt
						? (dash((st.auth || {}).last_attempt) + '　counter=' + dash((st.auth || {}).last_counter) +
							'　name_len=' + dash((st.auth || {}).last_name_len) +
							((st.time || {}).last_attempt_age_s != null
								? (_('（') + (st.time || {}).last_attempt_age_s + _(' 秒前）'))
								: ''))
						: _('无记录')),
				row(_('wrapper'),
					((st.wrapper || {}).installed ? _('在位') : _('缺失')) +
					'（' + dash((st.wrapper || {}).how) + '）' +
					((st.wrapper || {}).real_exists ? '' : _('　pppd.real 缺失'))),
				row(_('apply 差异'),
					(st.apply || {}).needed
						? (_('有 ') + ((st.apply || {}).reasons || []).length + _(' 项（去「配置」页保存一次即可）'))
						: _('无'))
			])
		]));

		/* ---------- WAN ---------- */
		var wan = st.wan || {};
		this.body.appendChild(el('div', { 'class': 'cbi-section' }, [
			el('h3', {}, _('WAN')),
			table([
				row(_('接口 / 设备'), dash(wan.iface) + ' → ' + dash(wan.l3dev) +
					'　' + (wan.interface_up ? _('接口 up') : _('接口 down')) + (wan.pending ? _('（拨号中）') : '')),
				row(_('分层网络状态'), _('接口已启动：') + fmtBool(wan.interface_up) + _('；PPPoE 会话已建立：') + fmtBool(wan.pppoe_session) +
					_('；IPv4 已获取：') + fmtBool(wan.ipv4_obtained) + _('；认证状态已确认：') + fmtBool(wan.auth_confirmed)),
				row(_('接口校验'), wan.iface_valid ? _('有效（proto=pppoe）') : (dash(wan.iface_code) + ' ' + dash(wan.iface_reason))),
				row(_('IPv4'), dash(wan.ipv4)),
				row(_('对端'), dash(wan.peer)),
				row(_('DNS'), dash(wan.dns)),
				row(_('在线时长'), dash(wan.uptime_h) + '（' + dash(wan.uptime) + _(' 秒）'))
			]),
			el('p', { style: 'color:#666;margin-top:0.3em' }, _('以上只说明 netifd/接口/IPv4 的网络层状态；未向校园网认证服务器确认账号在线。'))
		]));

		/* ---------- IPv6 ---------- */
		var ip6 = st.ipv6 || {};
		this.body.appendChild(el('div', { 'class': 'cbi-section' }, [
			el('h3', {}, _('IPv6')),
			table([
				row(_('WAN GUA'), dash(ip6.wan_gua)),
				row(_('LAN RA / DHCPv6'), dash(ip6.lan_ra) + ' / ' + dash(ip6.lan_dhcpv6)),
				row(_('forwarding'), dash(ip6.forwarding))
			])
		]));

		/* ---------- 校园 DNS ---------- */
		var compat = st.compat || {};
		var dnsRows = [ row(_('rebind 白名单'),
			dash(compat.rebind_domain) + '（' + _('保护开启：') + fmtBool(compat.rebind_protection) +
			'，' + _('覆盖当前 realm：') + (compat.rebind_ok ? _('是') : _('否')) +
			'，' + _('自动维护：') + fmtBool(compat.rebind_whitelist) +
			'，' + _('可维护域：') + dash(compat.rebind_candidate || '—') +
			'，' + _('插件记录：') + dash(compat.rebind_managed || '—') + '）') ];

		this.body.appendChild(el('div', { 'class': 'cbi-section' }, [
			el('h3', {}, _('校园 DNS')),
			table(dnsRows)
		]));

		/* ---------- 最近日志 ---------- */
		var logs = st.logs || {};
		var recent = logs.recent || [];
		var pre = el('pre', { style: 'margin:0;white-space:pre-wrap;word-break:break-all;font-size:90%' },
			recent.length ? recent.join('\n') : _('（logread 里没有 srun 记录）'));

		this.body.appendChild(el('div', { 'class': 'cbi-section' }, [
			el('h3', {}, _('最近日志')),
			pre
		]));

		/* ---------- 警告 ---------- */
		var warns = st.warnings || [];
		var warnBox = el('div', { 'class': 'cbi-section' }, [ el('h3', {}, _('警告（') + warns.length + '）') ]);
		if (warns.length) {
			var ul = el('ul', {});
			for (var j = 0; j < warns.length; j++)
				ul.appendChild(el('li', {}, warns[j]));
			warnBox.appendChild(ul);
		}
		else {
			warnBox.appendChild(el('p', { style: 'color:#666' }, _('无')));
		}
		this.body.appendChild(warnBox);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
