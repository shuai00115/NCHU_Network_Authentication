'use strict';
/*
 * Srun 校园网认证 —— 配置页
 *
 * 保存流程（按需求刻意不自动重拨）：
 *   save()  ->  uci apply()  ->  /usr/libexec/srun/apply.sh
 *           ->  弹窗说明「需要重拨才生效」并给一个「立即重拨」按钮
 *
 * token 只写不回显：输入框永远是空的，留空 = 不修改；
 * 值直接写 /etc/srun.token（0600），不落到 uci，也不出现在任何输出里。
 */
'require view';
'require form';
'require uci';
'require fs';
'require ui';

var APPLY_SH = '/usr/libexec/srun/apply.sh';
var DIAL_SH = '/usr/libexec/srun/dial.sh';
var HANGUP_SH = '/usr/libexec/srun/hangup.sh';
var TOKEN_PATH = '/etc/srun.token';
var TOKEN_MODE = 384; /* 0600 */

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

function notify(kind, parts) {
	ui.addNotification(null, el('p', {}, parts), kind);
}

function parseResult(res) {
	var r;
	try {
		r = JSON.parse(res.stdout);
	}
	catch (e) {
		r = {
			ok: (res.code === 0),
			message: String(res.stdout || res.stderr || '').trim()
		};
	}
	if (r.ok == null)
		r.ok = (res.code === 0);
	return r;
}

/* 接口/设备名：允许字母、数字、下划线、连字符、点。
 * 不能用 LuCI 的 'uciname' —— 它只接受 [A-Za-z0-9_]，'br-lan' 会被判为非法，
 * 而 LuCI 一旦有非法字段就会拒绝保存整个表单。 */
function ifaceName(section_id, value) {
	if (!value)
		return true;
	if (!/^[A-Za-z0-9_.-]+$/.test(value))
		return _('接口名只能包含字母、数字、下划线、连字符和点');
	return true;
}

function setDisabled(nodes, disabled) {
	for (var i = 0; i < nodes.length; i++)
		nodes[i].disabled = disabled;
}

/* 断开 -> 等 2 秒 -> 拨号。进度和结果都用通知给出（模态框已经关了）。 */
function doRedial(btns) {
	setDisabled(btns || [], true);
	notify('info', [ _('正在断开现有会话，然后重新拨号（约 10 秒）…') ]);

	return fs.exec(HANGUP_SH, ['--wait', '4']).then(function() {
		return new Promise(function(resolve) { setTimeout(resolve, 2000); });
	}).then(function() {
		return fs.exec(DIAL_SH, ['--wait', '5']);
	}).then(function(res) {
		var r = parseResult(res);
		notify(r.ok ? 'info' : 'danger', [ _('重拨：'), (r.message || '') ]);
	}).catch(function(err) {
		notify('danger', [ _('重拨失败：'), (err && err.message) ? err.message : String(err) ]);
	}).then(function() {
		setDisabled(btns || [], false);
	});
}

/* 保存成功后的提示框：改了哪些文件、有什么警告、要不要现在重拨。
 *
 * 这里用 ui.showModal 是安全的：保存流程已经改走 uci.apply()，
 * 不再触发 LuCI 自己的「配置正在被应用」模态框（之前就是它把这个框盖掉的）。 */
function showRedialModal(r) {
	var i, ul, parts = [];

	parts.push(el('p', {}, r.message || _('已保存')));

	if (r.changed && r.changed.length) {
		ul = el('ul', { style: 'margin:0.3em 0 0.3em 1.2em' });
		for (i = 0; i < r.changed.length; i++)
			ul.appendChild(el('li', {}, r.changed[i]));
		parts.push(el('p', {}, _('改动的运行期文件：')), ul);
	}

	if (r.warnings && r.warnings.length) {
		ul = el('ul', { style: 'margin:0.3em 0 0.3em 1.2em;color:#b87333' });
		for (i = 0; i < r.warnings.length; i++)
			ul.appendChild(el('li', {}, r.warnings[i]));
		parts.push(el('p', { style: 'color:#b87333' }, _('注意：')), ul);
	}

	parts.push(el('p', {},
		_('配置已经写到 /etc/srun.*，但当前 PPPoE 会话仍在使用旧参数，需要重新拨号才会生效。')));
	parts.push(el('p', { style: 'color:#666;margin-top:0.3em' },
		_('关掉这个框也可以：稍后到「状态」页点「重拨」是等效的。')));

	var btnRedial = el('button', { class: 'btn cbi-button cbi-button-apply' }, _('立即重拨'));
	var btnLater = el('button', { class: 'btn' }, _('稍后自己重拨'));
	var btns = [ btnRedial, btnLater ];

	btnLater.addEventListener('click', function() { ui.hideModal(); });
	btnRedial.addEventListener('click', function() {
		ui.hideModal();
		return doRedial(btns);
	});

	parts.push(el('div', { class: 'right', style: 'margin-top:1em' }, [ btnRedial, ' ', btnLater ]));

	ui.showModal(_('保存成功'), parts);
}

/* 保存 = 表单写入 rpcd 的 uci 暂存区 -> apply.sh --commit（在路由器上 commit + 下发）
 *        -> 弹「需要重拨」框
 *
 * 为什么不在浏览器里 uci apply：部分固件上该 RPC 会回 ubus code 5 (NO_DATA)，
 * 例如 "RPC call to uci/apply failed with ubus code 5: 未收到数据"。
 * 把 commit 交给 apply.sh 还有一个好处：commit 与「读配置 -> 写下发文件」
 * 在同一个进程里连续完成，不会出现读到的还是旧值。 */
function saveAndApply(map) {
	return map.save().then(function() {
		return fs.exec(APPLY_SH, ['--commit']);
	}).then(function(res) {
		var r = parseResult(res);
		if (!r.ok)
			throw new Error(r.message || _('apply.sh 执行失败'));
		try {
			showRedialModal(r);
		}
		catch (e) {
			/* 提示框渲染失败也不能让「保存成功」变成裸 TypeError */
			notify('info', [ (r.message || _('已保存')), _('　请到「状态」页点「重拨」使新配置生效。') ]);
		}
	}).catch(function(err) {
		notify('danger', [ _('保存失败：'), (err && err.message) ? err.message : String(err) ]);
	});
}

return view.extend({
	load: function() {
		return uci.load('srun');
	},

	render: function() {
		var self = this;
		var m = new form.Map('srun', _('Srun 校园网认证'),
			_('这里改的是 /etc/config/srun；保存时会调用 apply.sh 同步到 /etc/srun.token|realm|offset|enabled|manual。' +
			  '保存不会自动重拨，需要重拨后新参数才会对当前会话生效。'));

		/* ------------------------------------------------ 基本 */
		var s = m.section(form.NamedSection, 'main', 'srun', _('基本'));
		s.anonymous = true;
		s.addremove = false;

		var o;

		o = s.option(form.Flag, 'enabled', _('启用'),
			_('关闭后 pppd 不会改写 CHAP Name（等价于删除 /etc/srun.enabled），认证必然失败'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'token', _('token（只写不回显）'),
			_('16 位小写十六进制，写入后自动 chmod 600。留空表示不修改；也可以从文件里复制粘贴。'));
		o.password = true;
		o.rmempty = true;
		o.default = '';
		o.placeholder = _('不修改请留空');
		o.cfgvalue = function() { return ''; };
		o.validate = function(section_id, value) {
			var v = (value || '').replace(/\s+/g, '');
			if (!v)
				return true;
			if (!/^[0-9a-f]{16}$/.test(v))
				return _('必须是 16 位小写十六进制（0-9a-f）');
			return true;
		};
		o.write = function(section_id, value) {
			var v = (value || '').replace(/\s+/g, '');
			if (!v)
				return Promise.resolve();
			return fs.write(TOKEN_PATH, v + '\n', TOKEN_MODE).catch(function(err) {
				throw new Error(_('写入 ') + TOKEN_PATH + _(' 失败：') +
					((err && err.message) ? err.message : String(err)) +
					_('（检查 rpcd ACL 是否允许写这个文件）'));
			});
		};
		o.remove = function() { return Promise.resolve(); };

		o = s.option(form.Value, 'realm', _('认证域 realm'), _('CHAP Name 的 @realm 部分。它的长度决定 Name 的总字节数（默认 15 字节 → Name 43 字节）'));
		o.default = 'stu.nchu.edu.cn';
		o.rmempty = false;
		o.datatype = 'hostname';

		o = s.option(form.Value, 'counter_offset', _('counter 偏移'), _('十进制整数 0~961176，不要写前导零（ash 会按八进制解析）'));
		o.default = '411';
		o.rmempty = false;
		o.datatype = 'range(0,961176)';

		o = s.option(form.Flag, 'autodial', _('对时完成后自动拨号'),
			_('关闭 = 手动模式（等价于存在 /etc/srun.manual），由状态页的按钮触发拨号'));
		o.default = '0';

		o = s.option(form.Value, 'wait_seconds', _('等待对时上限（秒）'));
		o.default = '900';
		o.datatype = 'range(0,3600)';

		o = s.option(form.Flag, 'require_time', _('时间未就绪时禁止拨号'),
			_('无 RTC 的板子冷启动时间不对，拨号必然 E2531；建议保持开启'));
		o.default = '1';

		o = s.option(form.Flag, 'verify_name_length', _('强制 Name 长度 43 字节'),
			_('apply.sh 会按 realm 长度反推 Name 长度并校验'));
		o.default = '1';

		o = s.option(form.Value, 'wan_iface', _('WAN 接口名'), _('PPPoE 所在的 network 接口，默认 wan'));
		o.default = 'wan';
		o.validate = ifaceName;

		/* ------------------------------------------------ 兼容项 */
		var c = m.section(form.NamedSection, 'compat', 'compat', _('兼容项'));
		c.anonymous = true;
		c.addremove = false;

		o = c.option(form.Flag, 'rebind_whitelist', _('自动维护 dnsmasq rebind_domain'),
			_('校内域名会解析到 10.1.x，被 DNS 重绑定保护拦掉；这里负责把 realm 后缀加进白名单'));
		o.default = '1';

		o = c.option(form.Flag, 'relay_enabled', _('启用 IPv4 → IPv6 中继'),
			_('给「只有 AAAA 没有 A」的校内站点做 TCP 中继（socat）'));
		o.default = '1';

		o = c.option(form.Value, 'relay_base_ip', _('中继地址块基址'),
			_('第 i 个域名占用 base+(i-1)；必须避开 DHCP 池'));
		o.default = '192.168.1.53';
		o.datatype = 'ipaddr';

		o = c.option(form.Value, 'relay_iface', _('中继绑定接口'));
		o.default = 'br-lan';
		o.validate = ifaceName;

		o = c.option(form.Value, 'relay_ports', _('中继监听端口'), _('空格分隔，默认 80 443'));
		o.placeholder = '80 443';

		o = c.option(form.Value, 'relay_resolver', _('解析 AAAA 用的 DNS'),
			_('建议填校内 DNS，绕开本机 dnsmasq 的 address= 覆盖'));
		o.default = '10.1.1.1';
		o.datatype = 'ipaddr';

		o = c.option(form.DynamicList, 'relay_domain', _('中继域名'),
			_('只放「只有 AAAA、没有 A」的校内站点，一行一个'));
		o.datatype = 'hostname';

		/* ------------------------------------------------ 按钮处理器
		 * 「保存」与「保存并应用」都走同一条「保存 + commit + apply.sh」链路：
		 * 只保存不 commit 的话 apply.sh 读到的还是旧配置，会造成假象。
		 *
		 * 不同 LuCI 版本取按钮处理器的位置不一致（有的看 view.handleSave，
		 * 有的用 form.Map 实例自己的），所以两处都挂上，避免出现「没有按钮」
		 * 或「按钮点了没反应」。 */
		m.handleSave = function() { return saveAndApply(m); };
		m.handleSaveApply = function() { return saveAndApply(m); };
		this.map = m;

		/* 直接返回 form.Map 的渲染结果：这个返回值由 LuCI 框架负责挂载，
		 * 页面本来就能正常显示。**不要**自己再包一层 el() 容器 ——
		 * m.render() 的返回类型不保证是单个 Node（实测不是），
		 * 包一层会在浏览器里抛
		 *   TypeError: Failed to execute 'appendChild' on 'Node'...
		 * 需要页面内的额外提示时，用 ui.showModal / addNotification，而不是改这里。 */
		return m.render();
	},

	handleSave: function(ev) {
		return this.map ? saveAndApply(this.map) : Promise.resolve();
	},

	handleSaveApply: function(ev) {
		return this.map ? saveAndApply(this.map) : Promise.resolve();
	},

	handleReset: function(ev) {
		/* 重置 = 丢掉未提交的改动，直接重载页面最直观 */
		if (typeof window !== 'undefined' && window.location)
			window.location.reload();
		return Promise.resolve();
	}
});
