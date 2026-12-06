'use strict';
'require view';
'require fs';
'require ui';

/*
 * luci-app-ovpn-kit —— 版本与升级页
 *
 * 升级走 ovpn-kit.sh run update install 拿 job id 再轮询，
 * 不直接 fs.exec：下载加校验最坏要一两分钟，同步调用会被 rpcd 超时掐断。
 */

var SCRIPT = '/usr/share/ovpn-kit/ovpn-kit.sh';

/* 各页面共用的基础样式。三个页面各自内联一份，不跨模块引用：
 * 新版 LuCI 的加载器要求每个 require 的模块都返回 baseclass 子类，
 * 普通对象会被判成 "factory yields invalid constructor" 直接报错。
 * 页面自包含后，加载器怎么变都不影响。 */
var BASE_CSS = [
	'.okv-card{border:1px solid rgba(128,128,128,.25);border-radius:8px;padding:14px 16px;margin-bottom:16px}',
	'.okv-card-fail{border-left:4px solid #e53935}',
	'.okv-card-warn{border-left:4px solid #fb8c00}',
	'.okv-card-ok{border-left:4px solid #43a047}',
	'.okv-card-idle{border-left:4px solid #9e9e9e}',
	'.okv-card-run{border-left:4px solid #1e88e5}',
	'.okv-headline{font-size:16px;font-weight:500}',
	'.okv-log{max-height:280px;overflow:auto;margin:10px 0 0;padding:10px;border-radius:6px;' +
		'background:rgba(128,128,128,.12);font-family:monospace;font-size:12px;line-height:1.55;' +
		'white-space:pre-wrap;word-break:break-all}',
	'.okv-actions{margin-top:12px;display:flex;gap:8px;flex-wrap:wrap}',
	'.okv-foot{margin-top:18px;font-size:11px;opacity:.6;line-height:1.6;word-break:break-all}',
	'.okv-vbanner{display:flex;align-items:center;gap:10px;flex-wrap:wrap;' +
		'padding:10px 14px;margin-bottom:14px;border-radius:8px;' +
		'border:1px solid rgba(30,136,229,.45);background:rgba(30,136,229,.10)}',
	'.okv-vbanner-text{font-size:14px;line-height:1.5}',
	'.okv-vbanner-text+.btn{margin-left:auto}'
];

function byId(id) { return document.getElementById(id); }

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
	try { return JSON.parse(s); } catch (e) { return null; }
}

function prettyTime(s) {
	if (!s) return '';
	var m = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})/.exec(s);
	return m ? (m[1] + '-' + m[2] + '-' + m[3] + ' ' + m[4] + ':' + m[5]) : s;
}

function pollJob(id, onLog) {
	function step() {
		return run([ 'job', 'status', id ]).then(function(res) {
			var st = ((res && res.stdout) || '').trim();
			return run([ 'job', 'log', id ]).then(function(logRes) {
				if (onLog) onLog((logRes && logRes.stdout) || '');
				if (st.indexOf('done:') === 0 || st === 'unknown' || !st)
					return { status: st || 'unknown' };
				return new Promise(function(r) { setTimeout(r, 1200); }).then(step);
			});
		});
	}
	return step();
}

var state = { update: null, job: null, autoChecked: false };

return view.extend({
	load: function() {
		return Promise.all([
			run([ 'update', 'status' ]),
			run([ 'update', 'auto', 'status', '--json' ]),
			run([ 'capabilities', '--json' ])
		]);
	},

	render: function(data) {
		var self = this;

		state.update = parseJSON(data[0]) || {};
		state.autoUpdate = parseJSON(data[1]) || {};
		state.caps = parseJSON(data[2]) || {};

		var nodes = [
			E('h2', {}, [ 'OpenVPN 自愈 · 版本与升级' ]),
			E('div', { class: 'cbi-map-descr' }, [
				'从 GitHub Release 检查并安装新版本。升级只替换程序文件，' +
				'不会动 /etc/config/ovpn-kit 和你的私有配置。'
			]),
			this.style(),
			E('div', { class: 'okv-tabs' }, this.renderTabs()),
			E('div', { id: 'okv-update' }, [ this.renderUpdate() ]),
			E('div', { id: 'okv-progress', style: 'display:none' }),
			E('div', { class: 'okv-foot' }, [ this.renderCapsText() ])
		];

		/* 缓存过期就在后台静默查一次，打开页面即可看到有没有新版本 */
		if (self.cacheStale()) {
			setTimeout(function() { self.silentCheck(); }, 300);
		}

		return E('div', { class: 'cbi-map' }, nodes);
	},

	style: function() {
		var base = BASE_CSS;
		var css = base.concat([
			'.okv-actions{margin-top:16px}',
			'.okv-tabs{display:flex;gap:4px;margin-bottom:16px;border-bottom:1px solid rgba(128,128,128,.25);flex-wrap:wrap}',
			'.okv-tab{padding:8px 16px;text-decoration:none;color:inherit;opacity:.7;' +
				'border-bottom:2px solid transparent;margin-bottom:-1px;font-size:14px}',
			'.okv-tab:hover{opacity:1}',
			'.okv-tab-on{opacity:1;font-weight:600;border-bottom-color:#1e88e5;color:#1e88e5}',
			'.okv-spin{display:inline-block;width:14px;height:14px;border:2px solid rgba(128,128,128,.35);' +
				'border-top-color:#1e88e5;border-radius:50%;animation:okv-rot .8s linear infinite}',
			'@keyframes okv-rot{to{transform:rotate(360deg)}}',
			'@media (prefers-reduced-motion: reduce){.okv-spin{animation:none}}',
			'.okv-verbig{font-size:22px;font-weight:600;letter-spacing:.3px}',
			'.okv-arrow{opacity:.5;margin:0 8px}'
		]).join('\n');
		return E('style', {}, [ css ]);
	},

	renderTabs: function() {
		var base = 'admin/services/ovpn-kit';

		function tab(path, label, active) {
			return E('a', {
				class: 'okv-tab' + (active ? ' okv-tab-on' : ''),
				href: L.url(base + (path ? '/' + path : ''))
			}, [ label ]);
		}

		return [
			tab('', '状态与诊断', false),
			tab('settings', '设置', false),
			tab('upgrade', '版本与升级', true)
		];
	},

	/* 缓存是否过期。解析不了当作新鲜，避免反复触发请求 */
	cacheStale: function() {
		var u = state.update || {};
		if (!u.checked_at) return true;

		var m = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})([+-])(\d{2})(\d{2})$/.exec(u.checked_at);
		if (!m) return false;

		var asUTC = Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]);
		var offMin = (m[7] === '-' ? -1 : 1) * (parseInt(m[8], 10) * 60 + parseInt(m[9], 10));
		var age = Date.now() - (asUTC - offMin * 60000);

		if (age < 0) return true;
		return age > 6 * 3600 * 1000;
	},

	renderUpdate: function() {
		var u = state.update || {};
		var a = state.autoUpdate || {};
		var hasNew = u.update_available === 1 || u.update_available === true;

		var versionBlock;
		if (hasNew) {
			versionBlock = E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '版本' ]),
				E('div', { class: 'cbi-value-field' }, [
					E('span', { class: 'okv-verbig' }, [ u.current || '—' ]),
					E('span', { class: 'okv-arrow' }, [ '→' ]),
					E('span', { class: 'okv-verbig', style: 'color:#1e88e5' }, [ u.latest || '—' ]),
					E('div', { style: 'margin-top:6px;color:#1e88e5;font-size:13px' }, [ '有新版本可用' ])
				])
			]);
		} else {
			versionBlock = E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '当前版本' ]),
				E('div', { class: 'cbi-value-field' }, [
					E('span', { class: 'okv-verbig' }, [ u.current || '—' ])
				])
			]);
		}

		var statusRow;
		if (u.error) {
			statusRow = E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '检查结果' ]),
				E('div', { class: 'cbi-value-field' }, [
					E('span', { style: 'color:#c00' }, [ u.error ]),
					E('div', { class: 'cbi-value-description', style: 'margin-top:6px' }, [
						'仓库地址在「设置」页面修改。'
					])
				])
			]);
		} else if (u.latest) {
			statusRow = E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '检查结果' ]),
				E('div', { class: 'cbi-value-field' }, [
					E('span', { style: hasNew ? 'color:#c00' : 'color:#080' },
						[ hasNew ? '有新版本' : '已是最新' ]),
					u.checked_at ? E('span', { class: 'cbi-value-description' },
						[ '　检查于 ' + prettyTime(u.checked_at) ]) : ''
				])
			]);
		} else {
			statusRow = E('div', { class: 'cbi-value' }, [
				E('label', { class: 'cbi-value-title' }, [ '检查结果' ]),
				E('div', { class: 'cbi-value-field' }, [
					E('span', { class: 'cbi-value-description' }, [ '尚未检查过，点下面的「检查更新」' ])
				])
			]);
		}

		var autoRow = E('div', { class: 'cbi-value' }, [
			E('label', { class: 'cbi-value-title' }, [ '自动更新' ]),
			E('div', { class: 'cbi-value-field' }, [
				E('span', {}, [
					a.enabled
						? ('已开启（' + (a.mode === 'install' ? '每天自动安装' : '每天只检查') + '，04:17）')
						: '未开启'
				]),
				E('div', { class: 'cbi-value-description', style: 'margin-top:6px' }, [
					'开关在「设置」页面的「升级源」一节。'
				])
			])
		]);

		return E('div', { class: 'cbi-section' }, [
			E('h3', {}, [ '版本' ]),
			versionBlock,
			statusRow,
			autoRow,
			E('div', { class: 'okv-actions' }, [
				E('button', {
					class: 'btn cbi-button',
					click: function(ev) { this.handleCheck(ev); }.bind(this)
				}, [ '检查更新' ]),
				' ',
				E('button', {
					class: 'btn cbi-button cbi-button-apply',
					disabled: hasNew ? null : true,
					click: function(ev) { this.handleInstall(ev); }.bind(this)
				}, [ hasNew ? '升级到 ' + (u.latest || '新版本') : '已是最新' ])
			])
		]);
	},

	renderCapsText: function() {
		var c = state.caps || {};
		var parts = [];
		if (c.firmware) parts.push(c.firmware);
		if (c.pkgmgr) parts.push('包管理 ' + c.pkgmgr);
		if (c.luci_desc) parts.push(c.luci_desc);
		if (c.tunnel || c.tun) parts.push('接口 ' + (c.tun || c.tunnel));
		return parts.join(' · ');
	},

	showProgress: function(title) {
		var box = byId('okv-progress');
		if (!box) return null;

		var pre = E('pre', { class: 'okv-log' }, [ '（准备中…）' ]);

		while (box.firstChild) box.removeChild(box.firstChild);
		box.style.display = '';
		box.appendChild(E('div', { class: 'okv-card okv-card-run' }, [
			E('div', { style: 'display:flex;align-items:center;gap:8px' }, [
				E('span', { class: 'okv-spin' }),
				E('span', { class: 'okv-headline' }, [ title || '执行中…' ])
			]),
			pre
		]));

		return pre;
	},

	finishProgress: function(text) {
		var box = byId('okv-progress');
		if (!box) return;
		var head = box.querySelector('.okv-headline');
		var spin = box.querySelector('.okv-spin');
		if (head) head.textContent = text || '已结束';
		if (spin) spin.style.display = 'none';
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
			this.finishProgress(code === '0' ? '完成' : '已结束（退出码 ' + (code || '未知') + '）');
			return out;
		}.bind(this), function(err) {
			state.job = null;
			this.finishProgress('启动失败');
			throw err;
		}.bind(this));
	},

	refresh: function() {
		var self = this;
		return run([ 'update', 'status' ]).then(function(res) {
			state.update = parseJSON(res) || {};
			mount('okv-update', self.renderUpdate());
		});
	},

	handleCheck: function(ev) {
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
				mount('okv-update', this.renderUpdate());
			}.bind(this))
			.catch(function(err) {
				ui.addNotification(null, E('p', {}, [ '检查失败：' + ((err && err.message) || err) ]), 'danger');
			})
			.then(function() {
				if (btn) btn.disabled = false;
			});
	},

	handleInstall: function(ev) {
		var btn = ev && ev.target;
		var self = this;

		if (state.job) {
			ui.addNotification(null, E('p', {}, [ '已有任务在执行，请稍候。' ]), 'info');
			return;
		}

		return new Promise(function(resolve) {
			ui.showModal('确认升级', [
				E('p', {}, [
					'将从 GitHub 下载最新版本，校验结构与 SHA256 后交给 opkg 安装。' +
					'校验不通过会中止，现有安装不受影响。'
				]),
				E('div', { class: 'right' }, [
					E('button', {
						class: 'btn',
						click: function() { ui.hideModal(); resolve(false); }
					}, [ '取消' ]),
					' ',
					E('button', {
						class: 'btn cbi-button cbi-button-apply',
						click: function() { ui.hideModal(); resolve(true); }
					}, [ '开始升级' ])
				])
			]);
		}).then(function(ok) {
			if (!ok) return;

			if (btn) btn.disabled = true;

			return self.startJob('update install', '正在升级…')
				.then(function() { return run([ 'update', 'status' ]); })
				.then(function(res) {
					state.update = parseJSON(res) || {};
					mount('okv-update', self.renderUpdate());
					ui.addNotification(null, E('p', {}, [
						'升级任务已结束。若版本号没变，说明已是最新或校验未通过，可重新「检查更新」确认。'
					]), 'info');
				})
				.catch(function(err) {
					ui.addNotification(null, E('p', {}, [ '升级失败：' + ((err && err.message) || err) ]), 'danger');
				})
				.then(function() {
					if (btn) btn.disabled = false;
				});
		});
	},

	/* 静默检查：不占进度条、不弹错误框。自动触发的失败不该打扰用户 */
	silentCheck: function() {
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
				if (byId('okv-update')) mount('okv-update', self.renderUpdate());
			})
			.catch(function() { /* 静默忽略 */ });
	},

	handleSaveApply: function() { return this.refresh(); },
	handleReset: function() { location.reload(); }
});
