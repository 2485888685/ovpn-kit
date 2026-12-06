'use strict';
'require view';
'require fs';
'require ui';

/*
 * luci-app-ovpn-kit —— OpenVPN 自愈面板（状态与诊断）
 *
 * 设计要点：
 * 1. 诊断/修复都是几十秒的操作，直接 fs.exec 会被 rpcd 超时掐断，
 *    因此统一走 ovpn-kit.sh run <cmd> 拿 job id，再轮询 job status / log。
 * 2. 首屏优先读缓存（result），没有缓存则自动触发一次后台诊断，避免用户干等。
 * 3. 所有 DOM 用 E() 构造，不用 innerHTML，避免 XSS 和主题样式冲突。
 * 4. 设置与升级各自独立成页（settings.js / upgrade.js）。
 *    三个页面各自内联所需的样式与工具函数，不做跨模块 require：
 *    新版 LuCI 的加载器要求被 require 的模块必须返回 baseclass 子类，
 *    普通对象模块会抛 "factory yields invalid constructor"。
 */

var SCRIPT = '/usr/share/ovpn-kit/ovpn-kit.sh';

var LEVEL = {
	ok:   '正常',
	warn: '注意',
	fail: '故障',
	info: '信息'
};

var state = {
	result: null,
	caps: null,
	update: null,
	autoUpdate: null,
	job: null,
	autoRan: false
};

function byId(id) {
	return document.getElementById(id);
}

function mount(id, node) {
	var el = byId(id);
	if (!el) return;
	while (el.firstChild) el.removeChild(el.firstChild);
	if (node) el.appendChild(node);
}

function run(args) {
	if (typeof fs.exec !== 'function')
		return Promise.resolve({ code: -1, stdout: '', stderr: 'rpcd 不支持 fs.exec' });

	return fs.exec(SCRIPT, args).catch(function(err) {
		return { code: -1, stdout: '', stderr: String((err && err.message) || err) };
	});
}

function parseJSON(res) {
	var s = ((res && res.stdout) || '').trim();
	if (!s) return null;
	try {
		return JSON.parse(s);
	} catch (e) {
		return null;
	}
}

/* 把 "2026-12-06T11:29:45+0800" 变成可读时间 */
function prettyTime(s) {
	if (!s) return '';
	var m = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})/.exec(s);
	return m ? (m[1] + '-' + m[2] + '-' + m[3] + ' ' + m[4] + ':' + m[5]) : s;
}

/*
 * 轮询一个后台任务直到结束。
 * onLog 每次拿到最新日志全文，方便直接替换 <pre> 内容。
 */
function pollJob(id, onLog) {
	function step() {
		return run([ 'job', 'status', id ]).then(function(res) {
			var st = ((res && res.stdout) || '').trim();
			return run([ 'job', 'log', id ]).then(function(logRes) {
				if (onLog) onLog((logRes && logRes.stdout) || '');
				if (st.indexOf('done:') === 0 || st === 'unknown' || !st)
					return { status: st || 'unknown' };
				return new Promise(function(r) {
					setTimeout(r, 1200);
				}).then(step);
			});
		});
	}
	return step();
}

function confirmDialog(title, message, okText) {
	return new Promise(function(resolve) {
		ui.showModal(title, [
			E('p', {}, [ message ]),
			E('div', { class: 'right', style: 'margin-top:16px' }, [
				E('button', {
					class: 'btn cbi-button',
					click: function() { ui.hideModal(); resolve(false); }
				}, [ '取消' ]),
				' ',
				E('button', {
					class: 'btn cbi-button cbi-button-negative',
					click: function() { ui.hideModal(); resolve(true); }
				}, [ okText || '确认' ])
			])
		]);
	});
}

return view.extend({
	load: function() {
		return Promise.all([
			run([ 'result' ]),
			run([ 'capabilities', '--json' ]),
			run([ 'update', 'status' ])
		]);
	},

	render: function(data) {
		var self = this;

		state.result = parseJSON(data[0]);
		state.caps = parseJSON(data[1]) || {};
		state.update = parseJSON(data[2]) || {};

		var nodes = [
			E('h2', {}, [ 'OpenVPN 自愈' ]),
			E('div', { class: 'cbi-map-descr' }, [
				'诊断并修复 OpenWrt 上 OpenVPN 客户端的连接故障。所有修改前自动备份，可回滚。'
			]),
			this.style(),
			E('div', { class: 'okv-tabs' }, this.renderTabs()),
			E('div', { id: 'okv-ver-banner' }, [ this.renderVersionBanner() ]),
			E('div', { id: 'okv-status' }, [ this.renderStatus() ]),
			E('div', { id: 'okv-progress', style: 'display:none' }),
			E('div', { id: 'okv-groups' }, [ this.renderGroups() ]),
			E('div', { class: 'okv-foot' }, [ this.renderCapsText() ])
		];

		/* 没有缓存结果时自动跑一次诊断，用户不用先点按钮 */
		var r = state.result;
		if (!state.autoRan && (!r || !(r.items || []).length)) {
			state.autoRan = true;
			setTimeout(function() { self.handleDiagnose(null); }, 150);
		}

		return E('div', { class: 'cbi-map' }, nodes);
	},

	/*
	 * 三个页面之间跳转。LuCI 的路由是整页加载，
	 * 这里用普通链接而不是模拟 tab 切换，避免和主题的路由逻辑打架。
	 */
	renderTabs: function() {
		var base = 'admin/services/ovpn-kit';
		var self = this;

		function tab(path, label, active) {
			var url = L.url(base + (path ? '/' + path : ''));
			return E('a', {
				class: 'okv-tab' + (active ? ' okv-tab-on' : ''),
				href: url
			}, [ label ]);
		}

		return [
			tab('', '状态与诊断', true),
			tab('settings', '设置', false),
			tab('upgrade', '版本与升级', false)
		];
	},

	/*
	 * 版本提示：总览页只做「有新版本」的入口，具体操作在升级页。
	 */
	renderVersionBanner: function() {
		var u = state.update || {};
		var hasNew = u.update_available === 1 || u.update_available === true;

		if (!hasNew) return E('div', { style: 'display:none' });

		return E('div', { class: 'okv-vbanner' }, [
			E('span', { class: 'okv-vbanner-text' }, [
				'有新版本可用：',
				E('strong', {}, [ u.latest || '—' ]),
				'（当前 ' + (u.current || '—') + '）'
			]),
			E('a', {
				class: 'btn cbi-button cbi-button-apply',
				href: L.url('admin/services/ovpn-kit/upgrade')
			}, [ '前往升级' ])
		]);
	},

	/* ---------------- 样式 ---------------- */

	style: function() {
		var css = [
			'.okv-card{border:1px solid rgba(128,128,128,.25);border-radius:8px;padding:14px 16px;margin-bottom:16px}',
			'.okv-card-fail{border-left:4px solid #e53935}',
			'.okv-card-warn{border-left:4px solid #fb8c00}',
			'.okv-card-ok{border-left:4px solid #43a047}',
			'.okv-card-idle{border-left:4px solid #9e9e9e}',
			'.okv-card-run{border-left:4px solid #1e88e5}',
			'.okv-card-head{display:flex;align-items:center;gap:10px;flex-wrap:wrap}',
			'.okv-headline{font-size:16px;font-weight:500}',
			'.okv-counters{margin-left:auto;display:flex;gap:6px;flex-wrap:wrap}',
			'.okv-cnt{font-size:12px;padding:2px 9px;border-radius:10px;border:1px solid currentColor;white-space:nowrap}',
			'.okv-cnt.n-ok{color:#43a047}',
			'.okv-cnt.n-warn{color:#ef6c00}',
			'.okv-cnt.n-fail{color:#e53935}',
			'.okv-meta{font-size:12px;opacity:.72;margin-top:8px;word-break:break-all}',
			'.okv-actions{margin-top:14px;display:flex;gap:8px;flex-wrap:wrap}',
			'.okv-group h3{display:flex;align-items:center;gap:8px;flex-wrap:wrap}',
			'.okv-list{list-style:none;margin:8px 0 0;padding:0}',
			'.okv-item{display:flex;gap:8px;align-items:flex-start;padding:5px 0;border-bottom:1px solid rgba(128,128,128,.12);line-height:1.5}',
			'.okv-item:last-child{border-bottom:none}',
			'.okv-tag{flex:0 0 auto;font-size:11px;line-height:1.6;padding:1px 7px;border-radius:4px;color:#fff;background:#78909c;white-space:nowrap}',
			'.okv-tag.lv-ok{background:#43a047}',
			'.okv-tag.lv-warn{background:#ef6c00}',
			'.okv-tag.lv-fail{background:#e53935}',
			'.okv-tag.lv-info{background:#78909c}',
			'.okv-text{flex:1 1 auto;font-size:13px;word-break:break-word}',
			'.okv-pill{font-size:11px;padding:1px 8px;border-radius:9px;color:#fff}',
			'.okv-pill.p-fail{background:#e53935}',
			'.okv-pill.p-warn{background:#ef6c00}',
			'.okv-log{max-height:280px;overflow:auto;margin:10px 0 0;padding:10px;border-radius:6px;' +
				'background:rgba(128,128,128,.12);font-family:monospace;font-size:12px;line-height:1.55;' +
				'white-space:pre-wrap;word-break:break-all}',
			'.okv-spin{display:inline-block;width:14px;height:14px;border:2px solid rgba(128,128,128,.35);' +
				'border-top-color:#1e88e5;border-radius:50%;animation:okv-rot .8s linear infinite}',
			'@keyframes okv-rot{to{transform:rotate(360deg)}}',
			'@media (prefers-reduced-motion: reduce){.okv-spin{animation:none}}',
			'.okv-vbanner{display:flex;align-items:center;gap:10px;flex-wrap:wrap;' +
				'padding:10px 14px;margin-bottom:14px;border-radius:8px;' +
				'border:1px solid rgba(30,136,229,.45);background:rgba(30,136,229,.10)}',
			'.okv-vbanner-text{font-size:14px;line-height:1.5}',
			'.okv-vbanner .btn{margin-left:0}',
			'.okv-vbanner-text+.btn{margin-left:auto}',
			'.okv-tabs{display:flex;gap:4px;margin-bottom:16px;border-bottom:1px solid rgba(128,128,128,.25);flex-wrap:wrap}',
			'.okv-tab{padding:8px 16px;text-decoration:none;color:inherit;opacity:.7;' +
				'border-bottom:2px solid transparent;margin-bottom:-1px;font-size:14px}',
			'.okv-tab:hover{opacity:1}',
			'.okv-tab-on{opacity:1;font-weight:600;border-bottom-color:#1e88e5;color:#1e88e5}',
			'.okv-foot{margin-top:18px;font-size:11px;opacity:.6;line-height:1.6;word-break:break-all}'
		].join('\n');

		return E('style', {}, [ css ]);
	},

	/* ---------------- 顶部状态 ---------------- */

	renderStatus: function() {
		var r = state.result || {};
		var s = r.summary || { ok: 0, warn: 0, fail: 0 };
		var has = (r.items && r.items.length) ? true : false;

		var level, label;
		if (!has) {
			level = 'idle'; label = '尚未诊断';
		} else if (s.fail > 0) {
			level = 'fail'; label = '存在故障';
		} else if (s.warn > 0) {
			level = 'warn'; label = '需要注意';
		} else {
			level = 'ok'; label = '运行正常';
		}

		var env = r.env || {};
		var meta = [];
		if (env.firmware) meta.push('固件 ' + env.firmware);
		if (env.tun) meta.push('隧道 ' + env.tun);
		if (env.remote) meta.push('远端 ' + env.remote + (env.port ? ':' + env.port : ''));
		if (r.generated_at) meta.push('诊断于 ' + prettyTime(r.generated_at));

		var self = this;

		var counters = E('span', { class: 'okv-counters' }, [
			E('span', { class: 'okv-cnt n-ok' }, [ s.ok + ' 正常' ]),
			E('span', { class: 'okv-cnt n-warn' }, [ s.warn + ' 注意' ]),
			E('span', { class: 'okv-cnt n-fail' }, [ s.fail + ' 故障' ])
		]);

		return E('div', { class: 'okv-card okv-card-' + level }, [
			E('div', { class: 'okv-card-head' }, [
				E('span', { class: 'okv-headline' }, [ label ]),
				counters
			]),
			meta.length ? E('div', { class: 'okv-meta' }, [ meta.join('   ·   ') ]) : '',
			E('div', { class: 'okv-actions' }, [
				E('button', {
					class: 'btn cbi-button cbi-button-action',
					click: function(ev) { self.handleDiagnose(ev); }
				}, [ '重新诊断' ]),
				E('button', {
					class: 'btn cbi-button cbi-button-negative',
					click: function(ev) { self.handleFix(ev); }
				}, [ '一键修复' ])
			])
		]);
	},

	/* ---------------- 分组结果 ---------------- */

	renderGroups: function() {
		var r = state.result || {};
		var items = r.items || [];

		if (!items.length) {
			return E('div', { class: 'cbi-section' }, [
				E('p', { class: 'cbi-section-descr' }, [
					'还没有诊断结果。点上面的「重新诊断」开始检查，或稍等自动诊断完成。'
				])
			]);
		}

		var map = {};
		items.forEach(function(it) {
			if (!map[it.g]) map[it.g] = [];
			map[it.g].push(it);
		});

		var order = (r.groups || '').split('|').filter(function(g) {
			return g && g !== '结论';
		});
		if (!order.length) order = Object.keys(map);

		return E('div', {}, order.map(function(g) {
			var list = map[g] || [];
			var nf = 0, nw = 0;

			list.forEach(function(i) {
				if (i.l === 'fail') nf++;
				else if (i.l === 'warn') nw++;
			});

			var badges = [ g ];
			if (nf) badges.push(E('span', { class: 'okv-pill p-fail' }, [ nf + ' 故障' ]));
			else if (nw) badges.push(E('span', { class: 'okv-pill p-warn' }, [ nw + ' 注意' ]));

			var body;
			if (list.length) {
				body = E('ul', { class: 'okv-list' }, list.map(function(it) {
					return E('li', { class: 'okv-item' }, [
						E('span', { class: 'okv-tag lv-' + it.l }, [ LEVEL[it.l] || it.l ]),
						E('span', { class: 'okv-text' }, [ it.t ])
					]);
				}));
			} else {
				body = E('p', { class: 'cbi-section-descr' }, [ '当前环境下本组没有检查项。' ]);
			}

			return E('div', { class: 'cbi-section okv-group' }, [
				E('h3', {}, badges),
				body
			]);
		}));
	},

	/* ---------------- 看门狗配置 ---------------- */

	renderCapsText: function() {
		var c = state.caps || {};
		var parts = [];
		if (c.firmware) parts.push('固件 ' + c.firmware);
		if (c.pkgmgr && c.pkgmgr !== 'none') parts.push('包管理器 ' + c.pkgmgr);
		if (c.luci_desc) parts.push(c.luci_desc);
		parts.push('引擎 ' + (c.version || '未知'));
		return parts.join('   ·   ');
	},

	/* ---------------- 任务执行 ---------------- */

	showProgress: function(title) {
		var pre = E('pre', { class: 'okv-log' }, [ '' ]);
		mount('okv-progress', E('div', { class: 'okv-card okv-card-run' }, [
			E('div', { class: 'okv-card-head' }, [
				E('span', { class: 'okv-spin' }),
				E('span', { class: 'okv-headline' }, [ title ])
			]),
			pre
		]));

		var box = byId('okv-progress');
		if (box) box.style.display = '';

		return pre;
	},

	finishProgress: function(text) {
		var box = byId('okv-progress');
		if (!box || !box.firstChild) return;
		var pre = box.querySelector('.okv-log');
		if (pre && text) pre.appendChild(E('div', { class: 'okv-meta' }, [ text ]));
	},

	startJob: function(cmd, title) {
		var pre = this.showProgress(title);

		return run([ 'run', cmd ]).then(function(res) {
			var id = ((res && res.stdout) || '').trim();

			if (!/^\d+$/.test(id))
				throw new Error('无法启动任务：' + (((res && res.stderr) || '').trim() || '无返回'));

			state.job = id;

			return pollJob(id, function(log) {
				if (pre) {
					pre.textContent = log || '（等待输出…）';
					pre.scrollTop = pre.scrollHeight;
				}
			});
		}).then(function(out) {
			state.job = null;
			var code = ((out && out.status) || '').replace('done:', '');
			this.finishProgress(code === '0' ? '完成（退出码 0）' : '已结束（退出码 ' + (code || '未知') + '）');
			return out;
		}.bind(this), function(err) {
			state.job = null;
			this.finishProgress('启动失败');
			throw err;
		}.bind(this));
	},

	refreshResult: function() {
		var self = this;
		return run([ 'result' ]).then(function(res) {
			var r = parseJSON(res);
			if (!r) return;
			state.result = r;
			mount('okv-status', self.renderStatus());
			mount('okv-groups', self.renderGroups());
		});
	},

	handleDiagnose: function(ev) {
		var self = this;
		var btn = ev && ev.target;

		if (state.job) {
			ui.addNotification(null, E('p', {}, [ '已有任务在执行，请稍候。' ]), 'info');
			return;
		}

		if (btn) btn.disabled = true;

		return this.startJob('doctor', '正在诊断…')
			.then(function() { return self.refreshResult(); })
			.catch(function(err) {
				ui.addNotification(null, E('p', {}, [ '诊断失败：' + err ]), 'danger');
			})
			.then(function() {
				if (btn) btn.disabled = false;
			});
	},

	handleFix: function(ev) {
		var self = this;
		var btn = ev && ev.target;

		if (state.job) {
			ui.addNotification(null, E('p', {}, [ '已有任务在执行，请稍候。' ]), 'info');
			return;
		}

		return confirmDialog(
			'确认修复',
			'将自动修改防火墙、DNS 与 OpenVPN 配置，并重启相关服务。修改前会自动备份到 /etc/ovpn-kit/backup-<时间戳>/。确定继续？',
			'开始修复'
		).then(function(ok) {
			if (!ok) return;

			if (btn) btn.disabled = true;

			return self.startJob('fix', '正在修复…')
				.then(function() { return self.startJob('doctor', '正在刷新诊断…'); })
				.then(function() { return self.refreshResult(); })
				.then(function() {
					ui.addNotification(null, E('p', {}, [ '修复流程结束，请查看下方最新诊断结果。' ]), 'info');
				})
				.catch(function(err) {
					ui.addNotification(null, E('p', {}, [ '修复失败：' + err ]), 'danger');
				})
				.then(function() {
					if (btn) btn.disabled = false;
				});
		});
	},

	/* 本页没有配置项，LuCI 的「保存并应用」改为重新诊断 */
	handleSaveApply: function() {
		return this.handleDiagnose(null);
	},

	handleReset: function() {
		window.location.reload();
	}
});
