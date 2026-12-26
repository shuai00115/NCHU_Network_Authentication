'use strict';
/*
 * Srun 校园网认证 —— 配置页
 *
 * 保存流程（按需求刻意不自动重拨）：
 *   parse() -> 固定字段 -> /usr/libexec/srun/apply.sh --form
 *           ->  弹窗说明「需要重拨才生效」并给一个「立即重拨」按钮
 *
 * 原始账号与身份在 UCI（/etc/config/srun，0600）中维护；apply.sh 把它派生为
 * /etc/srun.account、/etc/srun.realm、/etc/srun.identity。编码公式只在 codec.sh。
 * 旧 token/offset 现场只通过 migrate.sh --check/--confirm 显式迁移，绝不在这里自动改写。
 */
'require view';
'require form';
'require uci';
'require fs';
'require ui';

var APPLY_SH = '/usr/libexec/srun/apply.sh';
var REDIAL_SH = '/usr/libexec/srun/redial.sh';
var MIGRATE_SH = '/usr/libexec/srun/migrate.sh';

var redialBusy = false;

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

/* 原始账号本地部分：由后端 codec 做权威校验；这里只挡明显的输入错误。 */
function validAccountLocal(section_id, value) {
	if (!value)
		return true;
	if (!/^[\x21-\x7e]+$/.test(value))
		return _('账号本地部分只能包含可打印 ASCII，不能有空白或控制字符');
	if (/[@#]/.test(value))
		return _('只填本地部分，不要包含 @/# 分隔符或 realm');
	return true;
}

function validRealmOverride(section_id, value) {
	var parts, i;
	if (!value)
		return true;
	if (!/^[A-Za-z0-9.-]+$/.test(value))
		return _('realm 只能包含字母、数字、点、连字符');
	parts = value.split('.');
	for (i = 0; i < parts.length; i++) {
		if (!parts[i] || parts[i].charAt(0) === '-' || parts[i].charAt(parts[i].length - 1) === '-')
			return _('realm 的标签不能为空，也不能以连字符开头/结尾');
	}
	return true;
}

/* --check / --confirm 是只读/显式两步；load 只做 --check。 */
function parseMaybeJson(res) {
	var j;
	try { j = JSON.parse(res.stdout || '{}'); }
	catch (e) { return null; }
	return j;
}

function checkLegacyMigration() {
	return fs.exec(MIGRATE_SH, ['--check']).then(parseMaybeJson).catch(function() { return null; });
}

function offerLegacyMigration(mig) {
	var parts, btnLater, btnConfirm;
	if (!mig || !mig.ready)
		return;
	parts = [
		el('p', {}, _('检测到可确认的旧 token/offset 配置。确认后才会切换为原始账号模型；切换前不会改动旧文件，切换前也不会自动重拨。')),
		el('p', {}, _('候选：账号长度 ') + mig.account_len + _(' 字节；identity=') + mig.identity + _('；realm=') + mig.realm),
		el('p', {}, _('旧 byte_sum=') + mig.byte_sum + _('，old_offset=') + mig.old_offset + _('（已校验一致，不显示账号/token/encoded）')),
		el('p', { style: 'color:#666' }, _('确认前可先备份；迁移后 migrate.sh --rollback 可恢复旧配置。'))
	];
	btnConfirm = el('button', { class: 'btn cbi-button cbi-button-apply' }, _('确认迁移并切换'));
	btnLater = el('button', { class: 'btn' }, _('稍后，保持旧配置'));
	btnLater.addEventListener('click', function() { ui.hideModal(); });
	btnConfirm.addEventListener('click', function() {
		btnConfirm.disabled = true;
		fs.exec(MIGRATE_SH, ['--confirm']).then(function(res) {
			var r = parseMaybeJson(res);
			if (!r || !r.ok)
				throw new Error((r && r.message) || (res.stderr || '').trim() || _('迁移失败'));
			ui.hideModal();
			notify('info', [ r.message || _('迁移完成') ]);
			window.setTimeout(function() { window.location.reload(); }, 300);
		}).catch(function(err) {
			btnConfirm.disabled = false;
			notify('danger', [ _('迁移失败：'), (err && err.message) ? err.message : String(err) ]);
		});
	});
	parts.push(el('div', { class: 'right', style: 'margin-top:1em' }, [ btnConfirm, ' ', btnLater ]));
	ui.showModal(_('发现可确认迁移的旧配置'), parts);
}


/* WAN 接口：必须存在于 /etc/config/network 且 proto=pppoe。
 * 与后端 apply/srun_iface_check 的口径一致；防止表面可填、实际不能拨号的接口。 */
function validWanIface(section_id, value) {
	if (!value)
		return _('必须填写 WAN 接口名');
	if (!/^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$/.test(value))
		return _('接口名须以字母/数字开头，只能含字母、数字、下划线、连字符和点，最长 32 字符');
	var enabled = this.map.srunEnabled.formvalue('main');
	if (enabled !== '1' && !this.map.srunPassword.formvalue('main'))
		return true;
	if (!uci.get('network', value))
		return _('network 配置中不存在这个接口：') + value;
	var proto = uci.get('network', value, 'proto');
	if (proto !== 'pppoe')
		return _('只支持 proto=pppoe 的接口；该接口 proto=') + (proto || _('空'));
	return true;
}


function setDisabled(nodes, disabled) {
	for (var i = 0; i < nodes.length; i++)
		nodes[i].disabled = disabled;
}

/* 重拨：后端 redial.sh 分两阶段确认。
 * down：校验配置 + ifdown + 等旧会话真正消失；
 * up：再次确认没有旧会话 + ifup + 等新会话/IPv4。
 * 阶段分开是为了让页面明确显示“正在断开”→“正在连接”；逻辑仍在 redial.sh。
 * 旧会话没消失、ifdown/ifup 失败或超时都按失败展示，不报告成功。 */
function redialPhase(phase, wait) {
	return fs.exec(REDIAL_SH, ['--phase', phase, '--wait', String(wait)]).then(parseResult);
}

function redialErrorMessage(r) {
	if (!r) return _('重拨失败：未知错误');
	if (r.message) return r.message;
	if (r.code === 'TIMEOUT') return _('超时：未确认旧会话断开或新连接建立');
	return _('重拨失败：') + (r.code || _('未知错误'));
}

function doRedial(btns) {
	if (redialBusy)
		return Promise.resolve();
	redialBusy = true;
	setDisabled(btns || [], true);
	notify('info', [ _('正在断开旧会话（等待确认旧会话消失）…') ]);

	return redialPhase('down', 4).then(function(r) {
		if (r.ok) {
			notify('info', [ _('正在连接新会话（等待连接确认）…') ]);
			return redialPhase('up', 5);
		}
		return r;
	}).then(function(r) {
		if (r.ok)
			notify('info', [ _('重拨成功：'), redialErrorMessage(r) ]);
		else if (r.code === 'IFDOWN_FAILED' || (r.code === 'TIMEOUT' && r.timeout_phase === 'down'))
			notify('danger', [ _('断开失败：'), redialErrorMessage(r) ]);
		else if (r.code === 'IFUP_FAILED')
			notify('danger', [ _('拨号失败：'), redialErrorMessage(r) ]);
		else if (r.code === 'TIMEOUT')
			notify('danger', [ _('等待连接超时：'), redialErrorMessage(r) ]);
		else
			notify('danger', [ _('重拨失败：'), redialErrorMessage(r) ]);
	}).catch(function(err) {
		notify('danger', [ _('重拨失败：'), (err && err.message) ? err.message : String(err) ]);
	}).then(function() {
		redialBusy = false;
		setDisabled(btns || [], false);
	});
}

/* 保存成功后由用户决定是否重拨。 */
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

/* 只用 LuCI 表单做本地校验。浏览器不写 rpcd 的暂存目录，
 * 后端也不接收 session id 或路径。固定字段与密码在同一次请求中提交。 */
function bindFormFields(map, section, id) {
	section.children.forEach(function(field) {
		field.write = field.remove = function() {};
		map.srunFields.push({ field: field, section: id });
	});
}

function saveAndApply(map) {
	if (map.saving) return map.saving;
	map.checkDepends();
	map.saving = map.parse().then(function() {
		var env = {};
		map.srunFields.forEach(function(entry) {
			var value = entry.field.formvalue(entry.section);
			var name = entry.field.option;
			if (name === 'wan_password') {
				if (value) env.SRUN_NEW_PASSWORD = String(value);
			}
			else {
				env['SRUN_FORM_' + name.toUpperCase()] = value == null ? '' : String(value);
			}
		});
		return uci.changes().then(function(changes) {
			if ((changes.srun || []).length || (changes.network || []).length)
				throw new Error(_('请先应用或撤销 LuCI 中待处理的 srun 和 network 改动，再刷新页面。'));
			return fs.exec(APPLY_SH, ['--form'], env);
		});
	}).then(function(res) {
		var r = parseResult(res);
		if (!r.ok)
			throw new Error(r.message || _('apply.sh 执行失败'));
		var pw = map.srunPassword.getUIElement('main');
		if (pw) pw.setValue('');
		try {
			if (r.active === false)
				notify('info', [ r.message, (r.warnings || []).join(' ') ]);
			else
				showRedialModal(r);
		}
		catch (e) {
			/* 提示框渲染失败也不能让「保存成功」变成裸 TypeError */
			notify('info', [ (r.message || _('已保存')), _('　请到「状态」页点「重拨」使新配置生效。') ]);
		}
	}).catch(function(err) {
		notify('danger', [ _('保存失败：'), (err && err.message) ? err.message : String(err) ]);
	}).then(function() { map.saving = null; });
	return map.saving;
}

return view.extend({
	load: function() {
		return Promise.all([ uci.load('srun'), uci.load('network') ]).then(checkLegacyMigration);
	},

	render: function(migration) {
		var self = this;
		var m = new form.Map('srun', _('Srun 校园网认证'),
			_('这里改的是 /etc/config/srun（含原始账号，权限 0600）与所选 WAN 接口的宽带密码；保存时会调用 apply.sh 校验并同步运行期文件。' +
			  '全新安装默认停用，未填写有效账号并启用前不会接管原 pppd；保存不会自动重拨，需要重拨后新参数才会对当前会话生效。'));

		/* ------------------------------------------------ 基本 */
		var s = m.section(form.NamedSection, 'main', 'srun', _('基本'));
		s.anonymous = true;
		s.addremove = false;

		var o;

		o = s.option(form.Flag, 'enabled', _('启用'),
			_('默认关闭。启用并保存后会校验账号/WAN 接口再安装 wrapper；关闭后 wrapper 只透传原 pppd，不影响其它连接。未配置时不会接管网络。'));
		o.default = '0';
		o.rmempty = false;
		m.srunEnabled = o;

		o = s.option(form.Value, 'account', _('原始账号（本地部分，不含 @realm）'),
			_('只填 @ 前原始账号；不是 token，也不填 realm。后端 codec 会从它动态派生 encoded/counter；UI 不回显状态里的账号。'));
		o.default = '';
		o.rmempty = true;
		o.placeholder = _('例如你自己的学号/账号本地部分');
		o.validate = validAccountLocal;

		o = s.option(form.Value, 'wan_password', _('宽带密码（所选 WAN 接口）'),
			_('留空保留目标接口原密码。填写后会更新当前所选 WAN 接口的密码，请确认该接口 username 为空。'));
		o.password = true;
		o.default = '';
		o.rmempty = true;
		o.placeholder = _('留空表示不修改已保存的密码');
		o.cfgvalue = function() { return ''; };
		m.srunPassword = o;

		o = s.option(form.ListValue, 'identity', _('身份'));
		o.value('student', _('学生'));
		o.value('teacher', _('教师'));
		o.value('other', _('其他'));
		o.default = 'student';
		o.rmempty = false;
		o.description = _('学生/教师/其他对应不同 realm；映射只由 /usr/libexec/srun/codec.sh 维护。');

		o = s.option(form.Value, 'realm_override', _('realm 覆盖（高级，可留空）'),
			_('留空 = 按 identity 映射；非空时优先用这个 realm。仅用于需要自定义认证域的高级场景。'));
		o.default = '';
		o.rmempty = true;
		o.placeholder = _('留空按身份派生');
		o.validate = validRealmOverride;

		o = s.option(form.Flag, 'autodial', _('启动时自动拨号一次（不是持续重连）'),
			_('开启 = 服务启动且对时闸门通过时调用一次 dial.sh；不影响开机后手动断开的状态。关闭 = 手动模式，由状态页按钮拨号。本版本没有常驻断线重连。'));
		o.default = '0';

		o = s.option(form.Value, 'wait_seconds', _('等待对时上限（秒）'));
		o.default = '900';
		o.datatype = 'range(0,3600)';

		o = s.option(form.Flag, 'require_time', _('时间未通过可信范围时禁止拨号'),
			_('无 RTC 板冷启动时间不对，拨号可能 E2531；建议保持开启。检查的是完整日期/epoch 范围，不等于证明 NTP 已同步。'));
		o.default = '1';

		o = s.option(form.Value, 'wan_iface', _('WAN 接口名'), _('必须是 /etc/config/network 中存在且 proto=pppoe 的接口。wrapper 按 pppd 的 ipparam 精确匹配（OpenWrt 21.02 ppp.sh 提供），只影响该接口；其它 PPP/PPPoE/VPN 连接原样透传。'));
		o.default = 'wan';
		o.rmempty = false;
		o.validate = validWanIface;

		/* ------------------------------------------------ 兼容项 */
		var c = m.section(form.NamedSection, 'compat', 'compat', _('校园 DNS'));
		c.anonymous = true;
		c.addremove = false;

		o = c.option(form.Flag, 'rebind_whitelist', _('自动维护 dnsmasq rebind_domain'),
			_('只自动维护校园官方域 nchu.edu.cn（不信任任意 realm，不关闭重绑定保护）。关闭只删除插件自己记录并添加的条目，保留用户已有配置；无变化不重载 dnsmasq。'));
		o.default = '1';

		m.srunFields = [];
		bindFormFields(m, s, 'main');
		bindFormFields(m, c, 'compat');
		m.handleSave = function() { return saveAndApply(m); };
		m.handleSaveApply = function() { return saveAndApply(m); };
		this.map = m;

		/* 直接返回 form.Map 的渲染结果：这个返回值由 LuCI 框架负责挂载，
		 * 页面本来就能正常显示。**不要**自己再包一层 el() 容器 ——
		 * m.render() 的返回类型不保证是单个 Node（实测不是），
		 * 包一层会在浏览器里抛
		 *   TypeError: Failed to execute 'appendChild' on 'Node'...
		 * 需要页面内的额外提示时，用 ui.showModal / addNotification，而不是改这里。 */
		if (migration && migration.ready)
			window.setTimeout(function() { offerLegacyMigration(migration); }, 0);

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
