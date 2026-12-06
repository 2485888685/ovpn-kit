'use strict';
'require view';
'require fs';
'require ui';

/*
 * luci-app-ovpn-kit —— 设置页
 *
 * 这一页刻意不用 LuCI 的 uci JS 模块读写配置。
 * 原因：各固件的 uci 模块 API 不一致，有的版本没有 uci.commit()，
 * 页面里调它会直接抛 "uci.commit is not a function"，设置根本存不下去。
 * 读写统一走 ovpn-kit.sh config show/get/set，只依赖 uci 命令本身。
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

var cfg = {};

return view.extend({
	load: function() {
		return Promise.all([
			run([ 'config', 'show', '--json' ]),
			run([ 'update', 'auto', 'status', '--json' ]),
			run([ 'watchdog', 'status', '--json' ])
		]);
	},

	render: function(data) {
		cfg = parseJSON(data[0]) || {};
		var auto = parseJSON(data[1]) || {};
		var wd = parseJSON(data[2]) || {};

		return E('div', { class: 'cbi-map' }, [
			E('h2', {}, [ 'OpenVPN 自愈 · 设置' ]),
			E('div', { class: 'cbi-map-descr' }, [
				'看门狗按间隔巡检隧道，判定同时满足三项才算健康：进程存在、接口拿到地址、家里网关 ping 通。' +
				'任一不满足即自动重启，并跟踪 DDNS 前缀变化。'
			]),
			this.style(),
			E('div', { class: 'okv-tabs' }, this.renderTabs()),
			E('div', { class: 'cbi-section' }, [
				E('h3', {}, [ '看门狗（自动修复）' ]),
				this.row('启用看门狗', [
					this.checkbox('okv-wd-enabled', cfg.enabled === '1'),
					this.descr('自动巡检并自愈')
				]),
				this.row('监控模式', [ this.modeSelect(cfg.mode || 'cron') ]),
				this.row('巡检间隔', [
					this.numInput('okv-wd-interval', cfg.watchdog_interval || '5', 70),
					this.descr('分钟（定时模式）'),
					E('span', { style: 'display:inline-block;width:14px' }, [ '' ]),
					this.numInput('okv-wd-dinterval', cfg.daemon_interval || '30', 70),
					this.descr('秒（常驻模式，最小 5）')
				]),
				this.row('家里网关', [
					this.textInput('okv-home-probe', cfg.home_probe || '', 170, '如 192.168.1.1'),
					E('button', {
						class: 'btn cbi-button',
						style: 'margin-left:6px',
						click: function(ev) { this.handleProbeScan(ev); }.bind(this)
					}, [ '自动探测' ]),
					this.descr('隧道对端内网的网关地址，用来判断「隧道真的通了」而不是只有进程在。' +
						'留空则只按「进程 + 接口」判定，不会因为内网改网段而误判。' +
						'改了家里网段后点「自动探测」重新定位。', true)
				])
			]),
			E('div', { class: 'cbi-section' }, [
				E('h3', {}, [ '升级源' ]),
				this.row('仓库地址', [
					this.textInput('okv-update-repo', cfg.update_repo || '', 300, 'owner/repo'),
					this.descr('GitHub 仓库，格式 owner/repo，例如 2485888685/ovpn-kit。' +
						'「版本与升级」页面按它查询新版本；fork 后改成你自己的地址。', true)
				]),
				this.row('自动更新', [
					this.autoSelect(auto),
					this.descr('每天 04:17 执行一次；开关状态以 cron 为准，改完立即生效', true)
				])
			]),
			E('div', { class: 'cbi-section' }, [
				E('h3', {}, [ '高级' ]),
				this.row('每小时最多重启', [
					this.numInput('okv-max-restarts', cfg.max_restarts || '6', 70),
					this.descr('滑动窗口限流，防止服务端故障时反复重启；恢复健康后计数清零')
				]),
				this.row('连续失败阈值', [
					this.numInput('okv-fail-threshold', cfg.fail_threshold || '2', 70),
					this.descr('连续几次判定失败才触发重启，容忍单次网络抖动')
				]),
				this.row('OpenClash 联动', [
					this.checkbox('okv-openclash', cfg.openclash === '1'),
					this.descr('修复时一并处理 fake-ip 过滤与 DNS 上游')
				]),
				this.row('强制上游切 DoH', [
					this.checkbox('okv-force-doh', cfg.force_doh === '1'),
					this.descr('避免运营商 DNS 污染导致域名解析到错误地址')
				])
			]),
			E('div', { class: 'okv-actions' }, [
				E('button', {
					class: 'btn cbi-button cbi-button-save',
					click: function(ev) { this.handleSave(ev); }.bind(this)
				}, [ '保存设置' ])
			]),
			E('div', { class: 'okv-foot' }, [
				'看门狗当前状态：' + (wd.enabled ? ('已启用（' + (wd.mode || 'cron') + '）') : '未启用')
			])
		]);
	},

	style: function() {
		var base = BASE_CSS;
		var css = base.concat([
			'.okv-actions{margin-top:18px}',
			'.okv-tabs{display:flex;gap:4px;margin-bottom:16px;border-bottom:1px solid rgba(128,128,128,.25);flex-wrap:wrap}',
			'.okv-tab{padding:8px 16px;text-decoration:none;color:inherit;opacity:.7;' +
				'border-bottom:2px solid transparent;margin-bottom:-1px;font-size:14px}',
			'.okv-tab:hover{opacity:1}',
			'.okv-tab-on{opacity:1;font-weight:600;border-bottom-color:#1e88e5;color:#1e88e5}',
			'.cbi-value-description{display:block;margin-top:4px;font-size:12px;opacity:.7;line-height:1.6;max-width:640px}'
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
			tab('settings', '设置', true),
			tab('upgrade', '版本与升级', false)
		];
	},

	row: function(title, children) {
		return E('div', { class: 'cbi-value' }, [
			E('label', { class: 'cbi-value-title' }, [ title ]),
			E('div', { class: 'cbi-value-field' }, children)
		]);
	},

	descr: function(text, block) {
		return E('span', {
			class: 'cbi-value-description',
			style: block ? 'display:block;margin-top:6px;max-width:640px' : ''
		}, [ text ]);
	},

	checkbox: function(id, checked) {
		var cb = E('input', { id: id, type: 'checkbox', style: 'margin-right:8px' });
		cb.checked = !!checked;
		return cb;
	},

	textInput: function(id, value, width, placeholder) {
		var el = E('input', {
			id: id, type: 'text', class: 'cbi-input-text',
			style: 'width:' + width + 'px', placeholder: placeholder || ''
		});
		el.value = value;
		return el;
	},

	numInput: function(id, value, width) {
		var el = E('input', {
			id: id, type: 'text', class: 'cbi-input-text',
			style: 'width:' + width + 'px;text-align:center'
		});
		el.value = value;
		return el;
	},

	modeSelect: function(value) {
		var sel = E('select', { id: 'okv-wd-mode', class: 'cbi-input-select' }, [
			E('option', { value: 'cron' }, [ '定时巡检（分钟级，占用最低）' ]),
			E('option', { value: 'daemon' }, [ '常驻守护（秒级，掉线即响应）' ])
		]);
		sel.value = value;
		return sel;
	},

	autoSelect: function(a) {
		var sel = E('select', { id: 'okv-auto-mode', class: 'cbi-input-select' }, [
			E('option', { value: 'off' }, [ '关闭' ]),
			E('option', { value: 'check' }, [ '每天检查，发现新版本只写日志' ]),
			E('option', { value: 'install' }, [ '每天检查并自动安装' ])
		]);
		sel.value = a && a.enabled ? (a.mode === 'install' ? 'install' : 'check') : 'off';
		return sel;
	},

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
		var hpEl = byId('okv-home-probe');
		var repoEl = byId('okv-update-repo');
		var mrEl = byId('okv-max-restarts');
		var ftEl = byId('okv-fail-threshold');
		var ocEl = byId('okv-openclash');
		var dohEl = byId('okv-force-doh');
		var autoEl = byId('okv-auto-mode');

		var enabled = cb && cb.checked ? '1' : '0';
		var interval = iv ? (iv.value || '5').replace(/\D/g, '') : '5';
		var dInterval = dv ? (dv.value || '30').replace(/\D/g, '') : '30';
		var mode = sm ? sm.value : 'cron';
		var homeProbe = hpEl ? (hpEl.value || '').trim() : '';
		var repo = repoEl ? (repoEl.value || '').trim() : '';
		var maxRestarts = mrEl ? (mrEl.value || '6').replace(/\D/g, '') : '6';
		var failThreshold = ftEl ? (ftEl.value || '2').replace(/\D/g, '') : '2';
		var openclash = ocEl && ocEl.checked ? '1' : '0';
		var forceDoh = dohEl && dohEl.checked ? '1' : '0';
		var autoMode = autoEl ? autoEl.value : 'off';

		if (!interval || interval === '0') interval = '5';
		/* 常驻间隔过小会让 ping 探测互相叠加，低于 5 秒一律按 30 处理 */
		if (!dInterval || parseInt(dInterval, 10) < 5) dInterval = '30';
		if (!maxRestarts || maxRestarts === '0') maxRestarts = '6';
		if (failThreshold === '') failThreshold = '2';

		/* 留空是合法状态：表示只用「进程 + 接口」两维判定，避免内网改网段后误判 */
		if (homeProbe && !/^\d{1,3}(\.\d{1,3}){3}$/.test(homeProbe)) {
			ui.addNotification(null, E('p', {}, [
				'「家里网关」需要填 IPv4 地址，或者留空表示不做可达性探测。'
			]), 'warning');
			return;
		}

		if (repo && !/^[\w.-]+\/[\w.-]+$/.test(repo)) {
			ui.addNotification(null, E('p', {}, [
				'「仓库地址」要写成 owner/repo，例如 2485888685/ovpn-kit。'
			]), 'warning');
			return;
		}

		if (btn) btn.disabled = true;

		var kv = [
			'enabled=' + enabled,
			'mode=' + mode,
			'watchdog_interval=' + interval,
			'daemon_interval=' + dInterval,
			'home_probe=' + homeProbe,
			'update_repo=' + repo,
			'max_restarts=' + maxRestarts,
			'fail_threshold=' + failThreshold,
			'openclash=' + openclash,
			'force_doh=' + forceDoh
		];

		return run([ 'config', 'set' ].concat(kv))
			.then(function(res) {
				var code = (res && res.code);
				if (code !== 0) {
					var msg = ((res && res.stderr) || (res && res.stdout) || '').trim();
					throw new Error(msg || ('引擎返回 ' + code));
				}
				/* 配置写完后按最新值重排 cron / procd */
				return run(enabled === '1' ? [ 'watchdog', 'on', mode ] : [ 'watchdog', 'off' ]);
			})
			.then(function() {
				if (autoMode === 'off')
					return run([ 'update', 'auto', 'off' ]);
				return run([ 'update', 'auto', 'on', autoMode ]);
			})
			.then(function() {
				var parts = [];
				if (enabled === '1') {
					parts.push(mode === 'daemon'
						? '看门狗已启用：常驻守护，每 ' + dInterval + ' 秒巡检'
						: '看门狗已启用：定时巡检，每 ' + interval + ' 分钟');
				} else {
					parts.push('看门狗已停止');
				}
				parts.push(autoMode === 'off' ? '自动更新已关闭' : '自动更新已开启');
				ui.addNotification(null, E('p', {}, [ parts.join('；') ]), 'info');
			})
			.catch(function(err) {
				ui.addNotification(null, E('p', {}, [ '保存失败：' + ((err && err.message) || err) ]), 'danger');
			})
			.then(function() {
				if (btn) btn.disabled = false;
			});
	},

	handleSaveApply: function() { return this.handleSave(); },
	handleReset: function() { location.reload(); }
});
