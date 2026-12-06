'use strict';
'require view';
'require fs';
'require uci';
'require ui';

/*
 * luci-app-ovpn-kit —— OpenVPN 自愈面板
 *
 * 设计要点：
 * 1. 诊断/修复都是几十秒的操作，直接 fs.exec 会被 rpcd 超时掐断，
 *    因此统一走 ovpn-kit.sh run <cmd> 拿 job id，再轮询 job status / log。
 * 2. 首屏优先读缓存（result），没有缓存则自动触发一次后台诊断，避免用户干等。
 * 3. 所有 DOM 用 E() 构造，不用 innerHTML，避免 XSS 和主题样式冲突。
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
			uci.load('ovpn-kit').catch(function() { return null; }),
			run([ 'result' ]),
			run([ 'capabilities', '--json' ]),
			run([ 'update', 'status' ]),
			run([ 'update', 'auto', 'status', '--json' ])
		]);
	},

	render: function(data) {
		var self = this;

		state.result = parseJSON(data[1]);
		state.caps = parseJSON(data[2]) || {};
		state.update = parseJSON(data[3]) || {};
		state.autoUpdate = parseJSON(data[4]) || {};

		var nodes = [
			E('h2', {}, [ 'OpenVPN 自愈' ]),
			E('div', { class: 'cbi-map-descr' }, [
				'诊断并修复 OpenWrt 上 OpenVPN 客户端的连接故障。所有修改前自动备份，可回滚。'
			]),
			this.style(),
			E('div', { id: 'okv-ver-banner' }, [ this.renderVersionBanner() ]),
			E('div', { id: 'okv-status' }, [ this.renderStatus() ]),
			E('div', { id: 'okv-progress', style: 'display:none' }),
			E('div', { id: 'okv-groups' }, [ this.renderGroups() ]),
			E('div', { id: 'okv-update' }, [ this.renderUpdate() ]),
			E('div', { id: 'okv-config' }, [ this.renderConfig() ]),
			E('div', { class: 'okv-foot' }, [ this.renderCapsText() ])
		];

		/* 没有缓存结果时自动跑一次诊断，用户不用先点按钮 */
		var r = state.result;
		if (!state.autoRan && (!r || !(r.items || []).length)) {
			state.autoRan = true;
			setTimeout(function() { self.handleDiagnose(null); }, 150);
		}

		/* 版本缓存过期就后台静默检查一次；不占进度条、不阻塞首屏 */
		if (self.updateCacheStale()) {
			setTimeout(function() { self.silentUpdateCheck(); }, 600);
		}

		return E('div', { class: 'cbi-map' }, nodes);
	},

	/* ---------------- 版本提示 ---------------- */

	/*
	 * 解析引擎写出的时间戳，形如 2026-12-06T15:46:39+0800。
	 * 解析不了就返回 0，调用方按「未知」处理，不会因此反复触发检查。
	 */
	updateCacheStale: function() {
		var u = state.update || {};
		if (!u.checked_at) return true;

		var m = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})([+-])(\d{2})(\d{2})$/.exec(u.checked_at);
		if (!m) return false;

		var asUTC = Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]);
		var offMin = (m[7] === '-' ? -1 : 1) * (parseInt(m[8], 10) * 60 + parseInt(m[9], 10));
		var age = Date.now() - (asUTC - offMin * 60000);

		/* 时钟回拨导致的负值一律当作过期，避免永远不检查 */
		if (age < 0) return true;
		return age > 6 * 3600 * 1000;
	},

	renderVersionBanner: function() {
		var u = state.update || {};
		var hasNew = u.update_available === 1 || u.update_available === true;
		var self = this;

		if (!hasNew) return E('div', { style: 'display:none' });

		return E('div', { class: 'okv-vbanner' }, [
			E('span', { class: 'okv-vbanner-text' }, [
				'有新版本可用：',
				E('strong', {}, [ u.latest || '—' ]),
				'（当前 ' + (u.current || '—') + '）'
			]),
			E('button', {
				class: 'btn cbi-button cbi-button-apply',
				click: function(ev) { self.handleUpdateInstall(ev); }
			}, [ '立即升级' ]),
			E('button', {
				class: 'btn cbi-button',
				click: function() {
					var el = document.getElementById('okv-update');
					if (el && el.scrollIntoView) el.scrollIntoView({ behavior: 'smooth', block: 'center' });
				}
			}, [ '查看详情' ])
		]);
	},

	/*
	 * 静默检查：不占进度条、不弹错误框。
	 * 自动触发的检查失败不该打扰用户——网络不通时他们并没有主动操作。
	 */
	silentUpdateCheck: function() {
		var self = this;

		try {
			if (window.sessionStorage.getItem('okv-autocheck') === '1')
				return Promise.resolve();
			window.sessionStorage.setItem('okv-autocheck', '1');
		} catch (e) { /* 隐私模式禁用 storage 时照常检查 */ }

		return run([ 'run', 'update check' ])
			.then(function(res) {
				var id = ((res && res.stdout) || '').trim();
				if (!/^\d+$/.test(id)) throw new Error('无法启动检查');
				return pollJob(id, null);
			})
			.then(function() { return run([ 'update', 'status' ]); })
			.then(function(res) {
				state.update = parseJSON(res) || {};
				/* 元素还没挂载时 mount 会抛错，先确认存在再局部刷新 */
				if (document.getElementById('okv-update'))
					mount('okv-update', self.renderUpdate());
				if (document.getElementById('okv-ver-banner'))
					mount('okv-ver-banner', self.renderVersionBanner());
			})
			.catch(function() { /* 静默忽略 */ });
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

	renderConfig: function() {
		var self = this;
		var enabled = uci.get('ovpn-kit', 'main', 'enabled') === '1';
		var interval = uci.get('ovpn-kit', 'main', 'watchdog_interval') || '5';
		var mode = uci.get('ovpn-kit', 'main', 'mode') || 'cron';
		var dInterval = uci.get('ovpn-kit', 'main', 'daemon_interval') || '30';

		var cb = E('input', { id: 'okv-wd-enabled', type: 'checkbox', style: 'margin-right:8px' });
		cb.checked = enabled;

		var sel = E('select', { id: 'okv-wd-mode', class: 'cbi-input-select' }, [
			E('option', { value: 'cron' }, [ '定时巡检（分钟级，占用最低）' ]),
			E('option', { value: 'daemon' }, [ '常驻守护（秒级，掉线即响应）' ])
		]);
		sel.value = mode;

		var iv = E('input', {
			id: 'okv-wd-interval', type: 'text', class: 'cbi-input-text',
			style: 'width:70px;text-align:center'
		});
		iv.value = interval;

		var dv = E('input', {
			id: 'okv-wd-dinterval', type: 'text', class: 'cbi-input-text',
			style: 'width:70px;text-align:center'
		});
		dv.value = dInterval;

		var hp = E('input', {
			id: 'okv-home-probe', type: 'text', class: 'cbi-input-text',
			style: 'width:170px', placeholder: '如 192.168.1.1'
		});
		hp.value = uci.get('ovpn-kit', 'main', 'home_probe') || '';

		var hpBtn = E('button', {
			class: 'btn cbi-button',
			style: 'margin-left:6px',
			click: function(ev) { self.handleProbeScan(ev); }
		}, [ '自动探测' ]);

		return E('div', { class: 'cbi-section' }, [
			E('h3', {}, [ '看门狗（自动修复）' ]),
			E('p', { class: 'cbi-section-descr' }, [
				'开启后持续巡检隧道，判定同时满足三项才算健康：进程存在、接口拿到地址、家里网关 ping 通。任一不满足即自动重启，并跟踪 DDNS 前缀变化。'
			]),
			E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '启用看门狗' ]),
				E('div', { class: 'cbi-value-field' }, [
					cb,
					E('span', { class: 'cbi-value-description' }, [ '自动巡检并自愈' ])
				])
			]),
			E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '家里网关' ]),
				E('div', { class: 'cbi-value-field' }, [
					hp,
					hpBtn,
					E('div', { class: 'cbi-value-description', style: 'margin-top:6px' }, [
						'隧道对端内网的网关地址，用来判断「隧道真的通了」而不是只有进程在。' +
						'留空则只按「进程 + 接口」判定，不会因为内网改网段而误判。' +
						'改了家里网段后点「自动探测」重新定位。'
					])
				])
			]),
			E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '监控模式' ]),
				E('div', { class: 'cbi-value-field' }, [ sel ])
			]),
			E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '巡检间隔' ]),
				E('div', { class: 'cbi-value-field' }, [
					iv,
					E('span', { class: 'cbi-value-description' }, [ '分钟（定时模式）' ]),
					E('span', { style: 'display:inline-block;width:16px' }, [ '' ]),
					dv,
					E('span', { class: 'cbi-value-description' }, [ '秒（常驻模式，最小 5）' ])
				])
			]),
			E('div', { class: 'okv-actions' }, [
				E('button', {
					class: 'btn cbi-button cbi-button-save',
					click: function(ev) { self.handleSave(ev); }
				}, [ '保存设置' ])
			])
		]);
	},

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

	renderUpdate: function() {
		var self = this;
		var u = state.update || {};
		var a = state.autoUpdate || {};
		var cur = u.current || (state.result && state.result.version) || '—';

		var lines = [];

		lines.push(E('div', { class: 'cbi-value' }, [
			E('label', { class: 'cbi-value-title' }, [ '当前版本' ]),
			E('div', { class: 'cbi-value-field' }, [ E('strong', {}, [ cur ]) ])
		]));

		if (u.error) {
			lines.push(E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '检查结果' ]),
				E('div', { class: 'cbi-value-field' }, [
					E('span', { style: 'color:#c00' }, [ u.error ])
				])
			]));
		} else if (u.latest) {
			var hasNew = u.update_available === 1 || u.update_available === true;
			lines.push(E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '最新版本' ]),
				E('div', { class: 'cbi-value-field' }, [
					E('strong', {}, [ u.latest ]),
					' ',
					E('span', { style: hasNew ? 'color:#c00' : 'color:#080' },
						[ hasNew ? '（有新版本）' : '（已是最新）' ]),
					u.checked_at ? E('span', { class: 'cbi-value-description' },
						[ '检查于 ' + prettyTime(u.checked_at) ]) : ''
				])
			]));
		} else {
			lines.push(E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '检查结果' ]),
				E('div', { class: 'cbi-value-field' }, [
					E('span', { class: 'cbi-value-description' }, [ '尚未检查过' ])
				])
			]));
		}

		var sel = E('select', { id: 'okv-auto-mode', class: 'cbi-input-select' }, [
			E('option', { value: 'off' }, [ '关闭' ]),
			E('option', { value: 'check' }, [ '每天检查，发现新版本只写日志' ]),
			E('option', { value: 'install' }, [ '每天检查并自动安装' ])
		]);
		sel.value = a.enabled ? (a.mode === 'install' ? 'install' : 'check') : 'off';

		return E('div', { class: 'cbi-section' }, [
			E('h3', {}, [ '版本与升级' ]),
			E('p', { class: 'cbi-section-descr' }, [
				'从 GitHub Release 检查并安装新版本。升级只替换程序文件，',
				'不会动 /etc/config/ovpn-kit 和你的私有配置。'
			]),
			E('div', {}, lines),
			E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '自动更新' ]),
				E('div', { class: 'cbi-value-field' }, [
					sel,
					E('span', { class: 'cbi-value-description' }, [ '每天 04:17 执行一次' ])
				])
			]),
			E('div', { class: 'okv-actions' }, [
				E('button', {
					class: 'btn cbi-button',
					click: function(ev) { self.handleUpdateCheck(ev); }
				}, [ '检查更新' ]),
				' ',
				E('button', {
					class: 'btn cbi-button cbi-button-apply',
					click: function(ev) { self.handleUpdateInstall(ev); }
				}, [ '立即升级' ]),
				' ',
				E('button', {
					class: 'btn cbi-button cbi-button-save',
					click: function(ev) { self.handleAutoSave(ev); }
				}, [ '保存自动更新设置' ])
			])
		]);
	},

	handleUpdateCheck: function(ev) {
		var self = this;
		var btn = ev && ev.target;

		if (state.job) {
			ui.addNotification(null, E('p', {}, [ '已有任务在执行，请稍候。' ]), 'info');
			return;
		}

		if (btn) btn.disabled = true;

		return this.startJob('update check', '正在检查更新…')
			.then(function() { return run([ 'update', 'status' ]); })
			.then(function(res) {
				state.update = parseJSON(res) || {};
				mount('okv-update', self.renderUpdate());
				mount('okv-ver-banner', self.renderVersionBanner());
			})
			.catch(function(err) {
				ui.addNotification(null, E('p', {}, [ '检查失败：' + err ]), 'danger');
			})
			.then(function() {
				if (btn) btn.disabled = false;
			});
	},

	handleUpdateInstall: function(ev) {
		var self = this;
		var btn = ev && ev.target;

		if (state.job) {
			ui.addNotification(null, E('p', {}, [ '已有任务在执行，请稍候。' ]), 'info');
			return;
		}

		return confirmDialog(
			'确认升级',
			'将从 GitHub 下载最新版本，校验结构与 SHA256 后交给 opkg 安装。' +
			'校验不通过会中止，现有安装不受影响。确定继续？',
			'开始升级'
		).then(function(ok) {
			if (!ok) return;

			if (btn) btn.disabled = true;

			return self.startJob('update install', '正在升级…')
				.then(function() { return run([ 'update', 'status' ]); })
				.then(function(res) {
					state.update = parseJSON(res) || {};
					mount('okv-update', self.renderUpdate());
					mount('okv-ver-banner', self.renderVersionBanner());
					ui.addNotification(null, E('p', {},
						[ '升级任务已结束。若版本号未变，说明已是最新或校验被拒，可重新「检查更新」确认。' ]), 'info');
				})
				.catch(function(err) {
					ui.addNotification(null, E('p', {}, [ '升级失败：' + err ]), 'danger');
				})
				.then(function() {
					if (btn) btn.disabled = false;
				});
		});
	},

	handleAutoSave: function(ev) {
		var self = this;
		var btn = ev && ev.target;
		var sel = byId('okv-auto-mode');
		var mode = sel ? sel.value : 'off';
		var args = (mode === 'off')
			? [ 'update', 'auto', 'off' ]
			: [ 'update', 'auto', 'on', mode ];

		if (btn) btn.disabled = true;

		return run(args)
			.then(function() { return run([ 'update', 'auto', 'status', '--json' ]); })
			.then(function(res) {
				state.autoUpdate = parseJSON(res) || {};
				mount('okv-update', self.renderUpdate());
				ui.addNotification(null, E('p', {}, [
					mode === 'off' ? '已关闭自动更新' : '自动更新已开启（每天 04:17）'
				]), 'info');
			})
			.catch(function(err) {
				ui.addNotification(null, E('p', {}, [ '保存失败：' + err ]), 'danger');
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

	/* 从隧道路由与 ovpn 配置反推候选网关，逐个 ping，取第一个可达的填入 */
	handleProbeScan: function(ev) {
		var btn = ev && ev.target;
		var input = byId('okv-home-probe');

		if (btn) btn.disabled = true;

		return run([ 'probe-scan', '--json' ]).then(function(res) {
			var d = parseJSON(res) || {};
			var list = d.reachable || [];

			if (!list.length) {
				ui.addNotification(null, E('p', {}, [
					'没有探测到可达的内网网关。隧道可能未建连，或网关不在网段的 .1 上，这种情况直接手填。'
				]), 'warning');
				return;
			}

			if (input) input.value = list[0];

			ui.addNotification(null, E('p', {}, [
				'探测到 ' + list.length + ' 个可达地址（' + list.join('、') + '），已填入 ' + list[0] +
				'。点「保存设置」后生效。'
			]), 'info');
		}).catch(function(err) {
			ui.addNotification(null, E('p', {}, [ '探测失败：' + err ]), 'danger');
		}).then(function() {
			if (btn) btn.disabled = false;
		});
	},

	handleSave: function(ev) {
		var btn = ev && ev.target;
		var cb = byId('okv-wd-enabled');
		var iv = byId('okv-wd-interval');
		var dv = byId('okv-wd-dinterval');
		var sm = byId('okv-wd-mode');

		var enabled = cb && cb.checked ? '1' : '0';
		var interval = iv ? (iv.value || '5').replace(/\D/g, '') : '5';
		var dInterval = dv ? (dv.value || '30').replace(/\D/g, '') : '30';
		var mode = sm ? sm.value : 'cron';
		var hpEl = byId('okv-home-probe');
		var homeProbe = hpEl ? (hpEl.value || '').trim() : '';

		if (!interval || interval === '0') interval = '5';
		/* 常驻间隔过小会让 ping 探测互相叠加，低于 5 秒一律按 30 处理 */
		if (!dInterval || parseInt(dInterval, 10) < 5) dInterval = '30';

		/* 留空是合法状态：表示只用「进程 + 接口」两维判定，避免内网改网段后误判 */
		if (homeProbe && !/^\d{1,3}(\.\d{1,3}){3}$/.test(homeProbe)) {
			ui.addNotification(null, E('p', {}, [
				'「家里网关」需要填 IPv4 地址，或者留空表示不做可达性探测。'
			]), 'warning');
			return;
		}

		if (btn) btn.disabled = true;

		uci.set('ovpn-kit', 'main', 'enabled', enabled);
		uci.set('ovpn-kit', 'main', 'watchdog_interval', interval);
		uci.set('ovpn-kit', 'main', 'mode', mode);
		uci.set('ovpn-kit', 'main', 'daemon_interval', dInterval);
		uci.set('ovpn-kit', 'main', 'home_probe', homeProbe);

		var args = (enabled === '1') ? [ 'watchdog', 'on', mode ] : [ 'watchdog', 'off' ];

		return uci.save()
			.then(function() { return uci.commit('ovpn-kit'); })
			.then(function() { return run(args); })
			.then(function(res) {
				var out = ((res && res.stdout) || '').trim();
				var msg;
				if (enabled === '1') {
					msg = (mode === 'daemon')
						? '看门狗已启用：常驻守护，每 ' + dInterval + ' 秒巡检'
						: '看门狗已启用：定时巡检，每 ' + interval + ' 分钟';
				} else {
					msg = '看门狗已停止';
				}
				ui.addNotification(null, E('p', {}, [ msg ]), 'info');
				return out;
			})
			.catch(function(err) {
				ui.addNotification(null, E('p', {}, [ '保存失败：' + err ]), 'danger');
			})
			.then(function() {
				if (btn) btn.disabled = false;
			});
	},

	handleSaveApply: function(ev, mode) {
		return this.handleSave(ev);
	},

	handleReset: function() {
		window.location.reload();
	}
});
