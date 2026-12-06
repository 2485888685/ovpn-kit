'use strict';
'require fs';

/*
 * luci-app-ovpn-kit 的公共部分。
 *
 * 三个页面（状态 / 设置 / 升级）都要调引擎、解析 JSON、局部刷新，
 * 这里统一收口，避免同一段逻辑在三个文件里各写一遍出现分叉。
 *
 * 注意：模块路径里的 ovpn-kit 含连字符，个别 LuCI 版本对点分依赖声明
 * 的标识符校验较严。各视图文件都保留了一份同名兜底实现，
 * 本模块加载失败时页面仍能工作，只是少了共享。
 */

var SCRIPT = '/usr/share/ovpn-kit/ovpn-kit.sh';

var LEVEL = {
	ok:   '正常',
	warn: '注意',
	fail: '故障',
	info: '信息'
};

function byId(id) {
	return document.getElementById(id);
}

/* 清空容器后放入新节点，用于局部刷新，避免整页重绘 */
function mount(id, node) {
	var el = byId(id);
	if (!el) return;
	while (el.firstChild) el.removeChild(el.firstChild);
	if (node) el.appendChild(node);
}

/*
 * 调引擎。fs.exec 走 rpcd 的 file.exec，参数以 argv 传递不过 shell，
 * 因此这里不需要转义；含空格的参数也能原样送达。
 */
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
 * 轮询后台任务直到结束。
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

/* 各页面共用的基础样式，页面自己的样式在此基础上追加 */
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

return {
	SCRIPT: SCRIPT,
	LEVEL: LEVEL,
	BASE_CSS: BASE_CSS,
	byId: byId,
	mount: mount,
	run: run,
	parseJSON: parseJSON,
	prettyTime: prettyTime,
	pollJob: pollJob
};
