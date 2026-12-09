#!/bin/sh
# 由 procd 管理启停，官方 CLI 负责更新 OpenClaw 核心和插件。
set -u

oc_update_cli() {
	"${OPENCLAW_UPDATE_CLI:-/usr/bin/openclaw}" "$@"
}

oc_update_service() {
	"${OPENCLAW_UPDATE_SERVICE:-/etc/init.d/openclaw}" "$@"
}

oc_update_running() {
	ubus call service list '{"name":"openclaw"}' | "$NODE_BASE/bin/node" -e '
let s="";process.stdin.on("data",c=>s+=c);process.stdin.on("end",()=>{
try { const d=JSON.parse(s); console.log(Object.values(d.openclaw?.instances||{}).some(v=>v.running===true)?"yes":"no"); }
catch { process.exitCode=1; }
});'
}

oc_update_receipt() {
	# 检查器以包属主运行；不改写回执和租约数据库。
	su -s /bin/sh -c 'exec "$@"' -- openclaw sh \
		env "HOME=$OC_HOME" "TMPDIR=$OC_TMP" \
		"$NODE_BASE/bin/node" /usr/libexec/openclaw-update-receipt.mjs \
		"$OC_GLOBAL/lib/node_modules/openclaw" "$@"
}

oc_update_parse_result() {
	# 发行版更新与 npm 原地替换的预演走不同路径，目标由本次官方运行记录提供。
	"$NODE_BASE/bin/node" -e '
const fs = require("node:fs");
const version = /^[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.+-]*$/;
try {
  const run = JSON.parse(fs.readFileSync(0, "utf8"));
  if (typeof run.runId !== "string" || !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(run.runId)) {
    throw new Error("missing valid run ID");
  }
  const pending = run.status === "running" && run.phase === "activating";
  const current = run.status === "skipped" && run.phase === "finished" && run.reason === "already-current";
  const completed = run.status === "succeeded" && run.phase === "finished";
  if (!pending && !current && !completed) {
    const reason = typeof run.reason === "string" && /^[a-z0-9-]{1,80}$/.test(run.reason)
      ? " (" + run.reason + ")" : "";
    throw new Error("official updater did not prepare or complete a release" + reason);
  }
  const target = current ? run.target?.version : run.after?.version;
  if (typeof target !== "string" || !version.test(target) ||
      (current && run.before?.version !== target)) {
    throw new Error("missing or inconsistent target version");
  }
  console.log(run.runId, pending ? "pending" : current ? "current" : "completed", target);
} catch (error) {
  console.error(error instanceof SyntaxError ? "Invalid official update JSON" : error.message);
  process.exitCode = 1;
}'
}

oc_update_health() {
	# 只检查本机网关，不输出健康响应中的渠道和用户资料。
	update_health_json=$(timeout 15 "${OPENCLAW_UPDATE_CLI:-/usr/bin/openclaw}" health --json 2>/dev/null) || return 1
	printf '%s' "$update_health_json" | "$NODE_BASE/bin/node" -e '
let s="";process.stdin.on("data",c=>s+=c);process.stdin.on("end",()=>{
try { if(JSON.parse(s).ok!==true)process.exitCode=1; }catch { process.exitCode=1; }
});'
}

oc_update_restore() {
	[ "$update_was_running" = yes ] || return 0
	# 官方仍保留操作所有权时，不能仅因 CLI 已退出就启动服务。
	if ! oc_update_receipt --check-only; then
		echo "Gateway recovery deferred: unresolved update custody; preserve artifacts and inspect the update report" >&2
		return 1
	fi
	echo "Restoring OpenClaw service through procd..."
	oc_update_service start || return 1
	update_health_deadline=$(( $(date +%s) + ${OPENCLAW_UPDATE_HEALTH_WAIT:-180} ))
	while :; do
		if oc_update_health; then
			echo "Gateway recovery: healthy"
			return 0
		fi
		[ "$(date +%s)" -lt "$update_health_deadline" ] || break
		sleep 3
	done
	echo "Gateway recovery: failed; inspect OpenClaw service logs" >&2
	return 1
}

oc_update_cleanup() {
	# 恢复流程结束后以 root 读取 /proc；清理结果写入现有 LuCI 升级日志。
	update_cleanup_json=$("$NODE_BASE/bin/node" /usr/libexec/openclaw-update-cleanup.mjs \
		"$OC_GLOBAL/lib/node_modules/openclaw" "$OC_TMP")
	update_cleanup_rc=$?
	if [ -n "$update_cleanup_json" ]; then
		printf 'Retained runtime cleanup: %s\n' "$update_cleanup_json"
	else
		echo 'Retained runtime cleanup: {"status":"warning","removed":[],"retained":[],"reason":"cleanup helper returned no result"}'
	fi
	if [ "$update_cleanup_rc" -ne 0 ]; then
		echo "Runtime cleanup warning: helper exited $update_cleanup_rc; update outcome is preserved" >&2
	fi
	return 0
}

oc_update_confirm_activation() {
	local activation_deadline activation_json activation_rc
	activation_deadline=$(( $(date +%s) + ${OPENCLAW_UPDATE_ACTIVATION_WAIT:-180} ))
	while :; do
		if activation_json=$(timeout 45 "${OPENCLAW_UPDATE_CLI:-/usr/bin/openclaw}" update status --json 2>/dev/null); then
			# 只接受本次升级的记录，健康的旧版或以前成功的记录不能证明本次激活。
			activation_rc=0
			printf '%s' "$activation_json" | "$NODE_BASE/bin/node" -e '
const fs = require("node:fs");
const [runId, target, expected] = process.argv.slice(1);
try {
  const status = JSON.parse(fs.readFileSync(0, "utf8"));
  const run = status.lastRun;
  const release = status.releaseStatus;
  const trial = release?.trial;
  const matchingTrial = trial?.runId === runId;
  if ((matchingTrial && trial.phase === "rolled-back") ||
      (run?.runId === runId && run.status === "rolled-back")) {
    console.error("Official OpenClaw update " + runId + " rolled back");
    process.exitCode = 1;
  } else if (run?.runId === runId && ["failed", "skipped"].includes(run.status)) {
    process.exitCode = 1;
  } else if (run?.runId !== runId || run.status !== "succeeded" || run.phase !== "finished") {
    process.exitCode = 2;
  } else if (run.after?.version && run.after.version !== target) {
    process.exitCode = 1;
  } else {
    const committed = matchingTrial && trial.phase === "committed" &&
      trial.outcome?.status === "succeeded" && trial.version === target &&
      release.selectedRelease?.version === target;
    process.exitCode = run.after?.version === target && release?.cli?.version === target &&
      (expected !== "pending" || committed) ? 0 : 2;
  }
} catch { process.exitCode = 2; }
' "$update_run_id" "$update_target_version" "$update_result_kind" || activation_rc=$?
			case "$activation_rc" in
				0) return 0 ;;
				1) break ;;
			esac
		fi
		[ "$(date +%s)" -lt "$activation_deadline" ] || break
		sleep 3
	done
	return 1
}

oc_update_report_version() {
	local update_after update_after_version
	if [ "$update_was_running" = no ] && [ "$update_result_kind" = pending ]; then
		echo "OpenClaw $update_target_version is prepared; it activates the next time the Gateway starts"
		return 0
	fi
	if [ "$update_result_kind" != current ] && ! oc_update_confirm_activation; then
		echo "OpenClaw $update_target_version did not activate for update $update_run_id" >&2
		return 1
	fi
	update_after=$(oc_update_cli --version) || {
		echo "Failed to verify the OpenClaw version after the update" >&2
		return 1
	}
	update_after_version=$(printf '%s\n' "$update_after" | awk '/^OpenClaw / { print $2; exit }')
	if [ "$update_after_version" != "$update_target_version" ]; then
		echo "Expected OpenClaw $update_target_version after update $update_run_id; found $update_after" >&2
		return 1
	fi
	echo "Installed after update: $update_after"
}

oc_update_finish() {
	update_exit=$?
	trap - EXIT INT TERM
	if [ "$update_restore_needed" = yes ]; then
		if ! oc_update_restore; then
			[ "$update_exit" -ne 0 ] || update_exit=1
		fi
	fi
	if [ "$update_exit" -eq 0 ] && [ "${update_package_ready:-no}" = yes ]; then
		oc_update_report_version || update_exit=1
	fi
	# 仅在核心更新实际运行过之后清理；仍持有 LuCI 操作锁。
	if [ "${update_attempted:-no}" = yes ]; then
		oc_update_cleanup || echo "Runtime cleanup warning: recovery and update outcome are preserved" >&2
	fi
	[ "$update_owns_lock" = no ] || release_operation_lock
	rm -f /tmp/luci-openclaw-status.*
	exit "$update_exit"
}

oc_update_stop() {
	update_restore_needed=yes
	if ! oc_update_service stop; then
		echo "Failed to stop OpenClaw; update was not started" >&2
		return 1
	fi
	# procd 异步停服；确认网关退出后再交给更新命令。
	update_stop_deadline=$(( $(date +%s) + ${OPENCLAW_UPDATE_STOP_WAIT:-60} ))
	while :; do
		update_running=$(oc_update_running) || return 1
		case "$update_running" in
			no) return 0 ;;
			yes) ;;
			*) return 1 ;;
		esac
		if [ "$(date +%s)" -ge "$update_stop_deadline" ]; then
			echo "OpenClaw is still running after stop timeout; update was not started" >&2
			return 1
		fi
		sleep 2
	done
}

oc_update_plugins() {
	if [ "$update_was_running" = yes ]; then
		oc_update_stop || return 1
	fi
	echo "Running official OpenClaw plugin update..."
	oc_update_cli plugins update --all
	update_rc=$?
	if [ "$update_rc" -ne 0 ]; then
		echo "OpenClaw plugin update failed (exit $update_rc)" >&2
		return "$update_rc"
	fi
	echo "Plugin update completed"
}

oc_update_run() {
	local update_json update_details
	update_was_running=$(oc_update_running) || return 1
	case "$update_was_running" in yes|no) ;; *) return 1 ;; esac
	# 在停服前拒绝未完成或无法确认的回执，减少无效停机。
	oc_update_receipt || return 1
	if [ "${1:-}" = --plugins-only ]; then
		if [ "$#" -ne 1 ]; then
			echo "Plugin update does not accept additional arguments" >&2
			return 1
		fi
		oc_update_plugins
		return $?
	fi
	update_before=$(oc_update_cli --version) || return 1
	echo "Installed before update: $update_before"
	oc_update_stop || return 1
	# 历史备份可能含失效软链接；修正链接本身，避免越过运行目录修改目标。
	chown -hR openclaw:openclaw "$OC_HOME" || return 1
	update_attempted=yes
	echo "Running official OpenClaw update..."
	update_rc=0
	if [ "$#" -gt 0 ]; then
		update_json=$(oc_update_cli update --yes --no-restart --json --tag "$1") || update_rc=$?
	else
		update_json=$(oc_update_cli update --yes --no-restart --json) || update_rc=$?
	fi
	update_details=$(printf '%s' "$update_json" | oc_update_parse_result) || {
		echo "Failed to read a successful OpenClaw update result (CLI exit $update_rc)" >&2
		[ "$update_rc" -ne 0 ] || update_rc=1
		return "$update_rc"
	}
	if [ "$update_rc" -ne 0 ]; then
		echo "OpenClaw update failed (exit $update_rc); inspect the official update report" >&2
		return "$update_rc"
	fi
	read -r update_run_id update_result_kind update_target_version <<EOF
$update_details
EOF
	echo "Official OpenClaw update $update_run_id selected version $update_target_version"
	update_package_ready=yes
}

[ "${OPENCLAW_UPDATE_LIBRARY_ONLY:-0}" != 1 ] || return 0
[ "$(id -u)" = 0 ] || { echo "Run OpenClaw upgrade as root through LuCI or procd" >&2; exit 1; }
OPENCLAW_RPC_LIBRARY_ONLY=1
. /usr/libexec/openclaw-rpc.sh
oc_load_paths "${OPENCLAW_INSTALL_PATH:-$(uci -q get openclaw.main.install_path || echo /opt)}" || fail "Invalid install path"
[ -x "$NODE_BASE/bin/node" ] || fail "OpenClaw Node.js is not installed"
id openclaw >/dev/null 2>&1 || fail "The openclaw system user does not exist"
update_owns_lock=no
if [ "${OPENCLAW_UPDATE_LOCK_HELD:-0}" != 1 ]; then
	acquire_operation_lock openclaw-env-upgrade
	update_owns_lock=yes
fi
update_restore_needed=no
update_attempted=no
update_package_ready=no
trap oc_update_finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# 凭据仅用于本机健康检查，不写入日志或命令参数。
OPENCLAW_GATEWAY_TOKEN=$(uci -q get openclaw.main.token 2>/dev/null || true)
export OPENCLAW_GATEWAY_TOKEN
oc_update_run "$@"
exit $?
