#!/bin/sh
set -eu
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
TEST_NODE_BASE=$(dirname "$(dirname "$(command -v node)")")
export TEST_ROOT TEST_NODE_BASE

run_case() {
	CASE_NAME="$1" EXPECTED_RC="$2" export CASE_NAME EXPECTED_RC
	case_dir="$TEST_ROOT/$1"
	mkdir "$case_dir"
	case_rc=0
	if [ "$1" = forwarded ]; then
		set --
	elif [ "$#" -ge 3 ]; then
		shift 2
	else
		set -- latest
	fi
	sh -c '
OPENCLAW_UPDATE_LIBRARY_ONLY=1
. ./root/usr/libexec/openclaw-update.sh
events="$TEST_ROOT/$CASE_NAME/events"
event() { echo "$*" >> "$events"; }
update_was_running=no
update_restore_needed=no
update_owns_lock=yes
OC_HOME="$TEST_ROOT/$CASE_NAME"
OC_GLOBAL="$OC_HOME/.npm-global"
OC_STATE_DIR="$OC_HOME/.openclaw"
NODE_BASE="$TEST_NODE_BASE"
OPENCLAW_UPDATE_HEALTH_WAIT=0
OPENCLAW_UPDATE_ACTIVATION_WAIT=0
run_id=11111111-1111-4111-8111-111111111111
case "$CASE_NAME" in still-running|plugins-still-running) OPENCLAW_UPDATE_STOP_WAIT=0 ;; esac
[ "$CASE_NAME" != activation-retry ] || OPENCLAW_UPDATE_ACTIVATION_WAIT=10
case "$CASE_NAME" in
	forwarded|plugins-forwarded)
		npm_package="$OC_GLOBAL/lib/node_modules/openclaw"
		release_dir="$OC_STATE_DIR/git-install"
		mkdir -p "$npm_package" "$release_dir/releases/fixture/openclaw"
		ln -s releases/fixture/openclaw "$release_dir/openclaw"
		touch "$release_dir/openclaw-launcher.mjs"
		printf "%s\n" "$release_dir/openclaw-launcher.mjs" > "$npm_package/.openclaw-launcher"
		printf "{\"version\":\"2026.12.1\"}\n" > "$npm_package/package.json"
		;;
esac
oc_update_running() {
	case "$CASE_NAME" in stopped|plugins-stopped) echo no; return ;; esac
	if [ -f "$OC_HOME/stopped" ]; then echo no; else echo yes; fi
}
oc_update_receipt() {
	event "receipt $*"
	case "$CASE_NAME" in
		preflight-fail|plugins-preflight-fail) return 1 ;;
		unresolved|plugins-unresolved) [ "$#" -eq 0 ] || return 1 ;;
	esac
}
oc_update_service() {
	event "service $*"
	if [ "$1" = stop ]; then
		[ "$CASE_NAME" != stop-fail ] || return 1
		case "$CASE_NAME" in still-running|delayed-stop|plugins-still-running|plugins-delayed-stop) ;; *) touch "$OC_HOME/stopped" ;; esac
	fi
}
oc_update_cli() {
	if [ "$1" = --version ]; then
		event version
		if [ -f "$OC_HOME/healthy" ]; then
			case "$CASE_NAME" in
				version-fail) return 1 ;;
				cli-mismatch) echo "OpenClaw 2026.12.4 (other)"; return 0 ;;
			esac
		fi
		if [ "$CASE_NAME" = current ] || [ -f "$OC_HOME/healthy" ]; then
			echo "OpenClaw 2026.12.3 (new)"
		else
			echo "OpenClaw 2026.12.2 (old)"
		fi
		return 0
	fi
	event "cli $*"
	if [ "$*" = "update status --json" ]; then
		[ -f "$OC_HOME/healthy" ] || return 99
		status=succeeded
		phase=committed
		version=2026.12.3
		case "$CASE_NAME" in
			rollback) status=rolled-back; phase=rolled-back; version=2026.12.2 ;;
			wrong-run) run_id=22222222-2222-4222-8222-222222222222 ;;
			wrong-target) version=2026.12.4 ;;
			uncommitted) phase=trial ;;
			activation-retry)
				if [ ! -f "$OC_HOME/status-seen" ]; then
					touch "$OC_HOME/status-seen"
					phase=trial
				fi
				;;
			activation-status-fail) return 1 ;;
		esac
		printf "{\"update\":{\"installKind\":\"package\",\"packageManager\":\"unknown\"},\"lastRun\":{\"runId\":\"%s\",\"phase\":\"finished\",\"status\":\"%s\",\"after\":{\"version\":\"%s\"}},\"releaseStatus\":{\"cli\":{\"version\":\"%s\"},\"selectedRelease\":{\"version\":\"%s\"},\"trial\":{\"runId\":\"%s\",\"phase\":\"%s\",\"version\":\"%s\",\"outcome\":{\"status\":\"%s\"}}}}\n" \
			"$run_id" "$status" "$version" "$version" "$version" "$run_id" "$phase" "$version" "$status"
		return 0
	fi
	if [ "$1" = plugins ]; then
		[ "$*" = "plugins update --all" ] && [ "$(oc_update_running)" = no ] || return 99
		case "$CASE_NAME" in plugins-fail|plugins-unresolved) return 42 ;; esac
		return 0
	fi
	[ "$1 $2 $3 $4" = "update --yes --no-restart --json" ] && [ "$(oc_update_running)" = no ] || return 99
	case "$CASE_NAME" in
		update-fail|update-cleanup-fail|unresolved) return 42 ;;
		signal) kill -TERM $$ ;;
		current)
			printf "{\"runId\":\"%s\",\"status\":\"skipped\",\"phase\":\"finished\",\"reason\":\"already-current\",\"before\":{\"version\":\"2026.12.3\"},\"target\":{\"version\":\"2026.12.3\"}}\n" "$run_id"
			;;
		invalid-result) echo "invalid" ;;
		skipped-result)
			printf "{\"runId\":\"%s\",\"status\":\"skipped\",\"phase\":\"finished\",\"reason\":\"installation-unclassified\"}\n" "$run_id"
			;;
		missing-target)
			printf "{\"runId\":\"%s\",\"status\":\"running\",\"phase\":\"activating\"}\n" "$run_id"
			;;
		*)
			printf "{\"runId\":\"%s\",\"status\":\"running\",\"phase\":\"activating\",\"after\":{\"version\":\"2026.12.3\"}}\n" "$run_id"
			;;
	esac
}
timeout() {
	[ "$1" = 45 ] || return 99
	shift 2
	oc_update_cli "$@"
}
chown() { event "ownership $*"; }
sleep() {
	event wait
	case "$CASE_NAME" in delayed-stop|plugins-delayed-stop) touch "$OC_HOME/stopped" ;; esac
}
rm() { event cache-clear; }
release_operation_lock() { event unlock; }
oc_update_cleanup() {
	event cleanup
	if [ "$CASE_NAME" = cleanup-fail ] || [ "$CASE_NAME" = update-cleanup-fail ]; then return 1; fi
	echo "Retained runtime cleanup: {\"status\":\"ok\",\"removed\":[],\"retained\":[]}"
}
oc_update_health() {
	event health
	[ "$CASE_NAME" != health-fail ] && [ "$CASE_NAME" != plugins-health-fail ] || return 1
	touch "$OC_HOME/healthy"
}
trap oc_update_finish EXIT
trap "exit 143" TERM
oc_update_run "$@"
exit $?
' sh "$@" > "$case_dir/log" 2>&1 || case_rc=$?
	[ "$case_rc" = "$EXPECTED_RC" ] || { cat "$case_dir/log"; echo "FAIL: $CASE_NAME exited $case_rc, expected $EXPECTED_RC"; exit 1; }
	grep -q '^unlock$' "$case_dir/events" || { echo "FAIL: lock not released for $CASE_NAME"; exit 1; }
}

run_case success 0
grep -q '^cli update --yes --no-restart --json --tag latest$' "$TEST_ROOT/success/events"
grep -q '^service start$' "$TEST_ROOT/success/events"
grep -q '^health$' "$TEST_ROOT/success/events"
grep -q '^ownership -hR openclaw:openclaw ' "$TEST_ROOT/success/events"
grep -q '^Installed before update: OpenClaw 2026.12.2 (old)$' "$TEST_ROOT/success/log"
grep -q '^Installed after update: OpenClaw 2026.12.3 (new)$' "$TEST_ROOT/success/log"
# 清理在恢复和健康检查之后、释放操作锁之前，且不会改写升级结果。
awk '
/^health$/ { healthy = 1 }
/^version$/ && healthy { verified = 1 }
/^cleanup$/ { if (!verified) exit 1; cleaned = 1 }
/^unlock$/ { if (!cleaned) exit 1 }
' "$TEST_ROOT/success/events"
grep -q '^Retained runtime cleanup: ' "$TEST_ROOT/success/log"
run_case current 0
run_case rollback 1
grep -q '^Official OpenClaw update .* rolled back$' "$TEST_ROOT/rollback/log"
grep -q '^OpenClaw 2026.12.3 did not activate for update ' "$TEST_ROOT/rollback/log"
run_case version-fail 1
grep -q '^Failed to verify the OpenClaw version after the update$' "$TEST_ROOT/version-fail/log"
run_case cli-mismatch 1
grep -q 'found OpenClaw 2026.12.4' "$TEST_ROOT/cli-mismatch/log"
run_case cleanup-fail 0
run_case update-cleanup-fail 42
grep -q '^service start$' "$TEST_ROOT/cleanup-fail/events"
run_case update-fail 42
grep -q '^service start$' "$TEST_ROOT/update-fail/events"
grep -q 'CLI exit 42' "$TEST_ROOT/update-fail/log"
run_case health-fail 1
run_case preflight-fail 1

assert_no_event() {
	if grep -Eq "$2" "$TEST_ROOT/$1/events"; then
		echo "FAIL: $1 recorded unexpected event matching $2"
		exit 1
	fi
}

assert_no_event preflight-fail '^(service |cli update |cleanup$)'
assert_no_event current '^cli update status '
# 转发入口的版本落后且官方状态不识别 npm，仍可通过 LuCI 无参数路径完成升级。
run_case forwarded 0
grep -q '^cli update --yes --no-restart --json$' "$TEST_ROOT/forwarded/events"
grep -Fq '"version":"2026.12.1"' "$TEST_ROOT/forwarded/.npm-global/lib/node_modules/openclaw/package.json"
run_case plugins-forwarded 0 --plugins-only
grep -q '^cli plugins update --all$' "$TEST_ROOT/plugins-forwarded/events"
assert_no_event plugins-forwarded '^cli update status '

for refused_result in invalid-result skipped-result missing-target; do
	run_case "$refused_result" 1
	grep -q '^service start$' "$TEST_ROOT/$refused_result/events"
	grep -q '^health$' "$TEST_ROOT/$refused_result/events"
	grep -q 'Failed to read a successful OpenClaw update result' "$TEST_ROOT/$refused_result/log"
	assert_no_event "$refused_result" '^cli update status '
done
for activation_failure in wrong-run wrong-target uncommitted activation-status-fail; do
	run_case "$activation_failure" 1
	grep -q '^Gateway recovery: healthy$' "$TEST_ROOT/$activation_failure/log"
	grep -q '^OpenClaw 2026.12.3 did not activate for update ' "$TEST_ROOT/$activation_failure/log"
done
run_case activation-retry 0
[ "$(grep -c '^cli update status --json$' "$TEST_ROOT/activation-retry/events")" -eq 2 ]
# 先确认停服，再交给官方更新器；恢复后按本次运行确认激活。
for core_case in success forwarded; do
	assert_no_event "$core_case" '^cli update --dry-run '
	awk '
/^service stop$/ { stopped = 1 }
/^cli update --yes / { if (!stopped) exit 1; updated = 1 }
/^health$/ { if (!updated) exit 1; healthy = 1 }
/^cli update status --json$/ { if (!healthy) exit 1; verified = 1 }
END { if (!verified) exit 1 }
' "$TEST_ROOT/$core_case/events"
done
run_case stopped 0
assert_no_event stopped '^(service start$|cli update status )'
grep -q '^OpenClaw 2026.12.3 is prepared; it activates the next time the Gateway starts$' "$TEST_ROOT/stopped/log"
run_case stop-fail 1
assert_no_event stop-fail '^cli update '
run_case still-running 1
assert_no_event still-running '^cli update '
run_case delayed-stop 0
grep -q '^wait$' "$TEST_ROOT/delayed-stop/events"
grep -q '^cli update' "$TEST_ROOT/delayed-stop/events"
run_case unresolved 42
! grep -q '^service start$' "$TEST_ROOT/unresolved/events"
run_case signal 143
grep -q '^service start$' "$TEST_ROOT/signal/events"

run_case plugins-delayed-stop 0 --plugins-only
awk '
/^service stop$/ { stopped = 1 }
/^wait$/ { if (!stopped) exit 1; waited = 1 }
/^cli plugins update --all$/ { if (!waited) exit 1; updated = 1 }
/^service start$/ { if (!updated) exit 1; started = 1 }
/^health$/ { if (!started) exit 1; healthy = 1 }
/^unlock$/ { if (!healthy) exit 1 }
END { if (!healthy) exit 1 }
' "$TEST_ROOT/plugins-delayed-stop/events"
run_case plugins-still-running 1 --plugins-only
assert_no_event plugins-still-running '^cli '
grep -q 'OpenClaw is still running after stop timeout' "$TEST_ROOT/plugins-still-running/log"
run_case plugins-preflight-fail 1 --plugins-only
assert_no_event plugins-preflight-fail '^(service |cli )'
run_case plugins-stopped 0 --plugins-only
grep -q '^cli plugins update --all$' "$TEST_ROOT/plugins-stopped/events"
assert_no_event plugins-stopped '^(service |health$)'
run_case plugins-fail 42 --plugins-only
grep -q 'OpenClaw plugin update failed (exit 42)' "$TEST_ROOT/plugins-fail/log"
grep -q '^service start$' "$TEST_ROOT/plugins-fail/events"
grep -q '^health$' "$TEST_ROOT/plugins-fail/events"
run_case plugins-unresolved 42 --plugins-only
assert_no_event plugins-unresolved '^(service start$|health$)'
run_case plugins-health-fail 1 --plugins-only
grep -q 'Gateway recovery: failed' "$TEST_ROOT/plugins-health-fail/log"
for plugin_case in plugins-delayed-stop plugins-stopped plugins-fail plugins-unresolved plugins-health-fail; do
	assert_no_event "$plugin_case" '^(cli update |ownership |cleanup$)'
done

NODE_NO_WARNINGS=1 node tests/test_openclaw_update.mjs
# 构建入口必须同时安装 shell 编排器与 Node.js 检查器。
for builder in scripts/build_ipk.sh scripts/build_apk.sh scripts/build_run.sh; do
	grep -Fq 'root/usr/libexec/openclaw-update-receipt.mjs' "$builder"
	grep -Fq 'root/usr/libexec/openclaw-update-cleanup.mjs' "$builder"
done
grep -Fq 'root/usr/libexec/openclaw-update.sh' Makefile
grep -Fq 'root/usr/libexec/openclaw-update-receipt.mjs' Makefile
grep -Fq 'root/usr/libexec/openclaw-update-cleanup.mjs' Makefile
grep -Fq 'sh tests/test_openclaw_update.sh' .github/workflows/build.yml
echo 'ok: upgrade execution and procd recovery cases'
