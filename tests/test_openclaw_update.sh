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
case "$CASE_NAME" in still-running|plugins-still-running) OPENCLAW_UPDATE_STOP_WAIT=0 ;; esac
case "$CASE_NAME" in
	npm-owner-*|plugins-forwarded)
		npm_package="$OC_GLOBAL/lib/node_modules/openclaw"
		release_dir="$OC_STATE_DIR/git-install"
		mkdir -p "$npm_package" "$release_dir/releases/fixture/openclaw"
		target="releases/fixture/openclaw"
		[ "$CASE_NAME" != npm-owner-restored-package ] || target="$npm_package"
		ln -s "$target" "$release_dir/openclaw"
		touch "$release_dir/openclaw-launcher.mjs"
		marker="$release_dir/openclaw-launcher.mjs"
		[ "$CASE_NAME" != npm-owner-foreign-launcher ] || marker="$OC_HOME/other-launcher.mjs"
		printf "%s\n" "$marker" > "$npm_package/.openclaw-launcher"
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
				rollback) echo "OpenClaw 2026.12.2 (old)"; return 0 ;;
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
		[ "$(oc_update_running)" = yes ] || return 1
		manager=unknown
		root="$release_dir/openclaw"
		case "$CASE_NAME" in
			npm-owner-confirmed) manager=npm ;;
			npm-owner-other-root) root="$OC_HOME" ;;
			npm-owner-status-failed) return 1 ;;
			npm-owner-invalid-status) echo "invalid"; return 0 ;;
		esac
		printf "{\"update\":{\"root\":\"%s\",\"installKind\":\"package\",\"packageManager\":\"%s\"}}\n" "$root" "$manager"
		return 0
	fi
	if [ "$1" = plugins ]; then
		[ "$*" = "plugins update --all" ] && [ "$(oc_update_running)" = no ] || return 99
	fi
	if [ "${2:-}" = --dry-run ]; then
		[ "$(oc_update_running)" = no ] || return 1
		[ "$CASE_NAME" != preview-fail ] || return 1
		if [ "$CASE_NAME" = preview-invalid ]; then echo "invalid";
		elif [ "$CASE_NAME" = preview-skipped ]; then echo "{\"mode\":\"unknown\"}";
		elif [ "$CASE_NAME" = preview-refused ]; then echo "{\"dryRun\":true,\"mode\":\"npm\",\"failures\":[{\"reason\":\"invalid-config\"}]}";
		elif [ "$CASE_NAME" = preview-no-version ]; then echo "{\"dryRun\":true,\"mode\":\"npm\"}";
		else echo "{\"dryRun\":true,\"mode\":\"npm\",\"targetVersion\":\"2026.12.3\"}"; fi
		return 0
	fi
	case "$CASE_NAME" in update-fail|update-cleanup-fail|unresolved|plugins-fail|plugins-unresolved) return 42 ;; signal) kill -TERM $$ ;; esac
}
timeout() {
	[ "$1" = 60 ] || return 99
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
' sh "${3:-latest}" > "$case_dir/log" 2>&1 || case_rc=$?
	[ "$case_rc" = "$2" ] || { cat "$case_dir/log"; echo "FAIL: $1 exited $case_rc, expected $2"; exit 1; }
	grep -q '^unlock$' "$case_dir/events" || { echo "FAIL: lock not released for $1"; exit 1; }
}

run_case success 0
grep -q '^cli update --yes --no-restart --tag latest$' "$TEST_ROOT/success/events"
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
run_case preview-no-version 0
run_case rollback 1
grep -q '^OpenClaw 2026.12.3 did not activate after Gateway recovery$' "$TEST_ROOT/rollback/log"
run_case version-fail 1
grep -q '^Failed to verify the OpenClaw version after the update$' "$TEST_ROOT/version-fail/log"
run_case cleanup-fail 0
run_case update-cleanup-fail 42
grep -q '^service start$' "$TEST_ROOT/cleanup-fail/events"
run_case update-fail 42
grep -q '^service start$' "$TEST_ROOT/update-fail/events"
grep -q 'service recovery does not imply upgrade success' "$TEST_ROOT/update-fail/log"
run_case health-fail 1
run_case preflight-fail 1

assert_no_event() {
	if grep -Eq "$2" "$TEST_ROOT/$1/events"; then
		echo "FAIL: $1 recorded unexpected event matching $2"
		exit 1
	fi
}

assert_no_event preflight-fail '^(service |cli update |cleanup$)'
assert_no_event success '^cli update status '
run_case npm-owner-unknown 1
grep -q '^cli update status --json$' "$TEST_ROOT/npm-owner-unknown/events"
grep -q 'could not identify the npm installation behind the active release' "$TEST_ROOT/npm-owner-unknown/log"
assert_no_event npm-owner-unknown '^(service |cli update --|ownership |cleanup$)'
for owner_case in npm-owner-confirmed npm-owner-other-root npm-owner-restored-package npm-owner-status-failed npm-owner-invalid-status; do
	run_case "$owner_case" 0
	awk '
/^cli update status --json$/ { checked = 1 }
/^service stop$/ { if (!checked) exit 1; stopped = 1 }
/^cli update --yes / { if (!stopped) exit 1; updated = 1 }
END { if (!updated) exit 1 }
' "$TEST_ROOT/$owner_case/events"
done
run_case npm-owner-foreign-launcher 0
assert_no_event npm-owner-foreign-launcher '^cli update status '
run_case plugins-forwarded 0 --plugins-only
grep -q '^cli plugins update --all$' "$TEST_ROOT/plugins-forwarded/events"
assert_no_event plugins-forwarded '^cli update status '

for refused_preview in preview-fail preview-invalid preview-skipped preview-refused; do
	run_case "$refused_preview" 1
	grep -q '^service stop$' "$TEST_ROOT/$refused_preview/events"
	grep -q '^service start$' "$TEST_ROOT/$refused_preview/events"
	grep -q '^health$' "$TEST_ROOT/$refused_preview/events"
	grep -q 'Official update preflight failed' "$TEST_ROOT/$refused_preview/log"
	assert_no_event "$refused_preview" '^(cli update --yes|ownership |cleanup$)'
done
grep -q '^cli update --dry-run --no-restart --json --tag latest$' "$TEST_ROOT/success/events"
# 先由 procd 停服，再通过官方预演，最后才执行正式升级。
awk '
/^service stop$/ { stopped = 1 }
/^cli update --dry-run / { if (!stopped) exit 1; previewed = 1 }
/^cli update --yes / { if (!previewed) exit 1; updated = 1 }
END { if (!updated) exit 1 }
' "$TEST_ROOT/success/events"
run_case stopped 0
assert_no_event stopped '^service start$'
grep -q '^OpenClaw CLI after update command: OpenClaw 2026.12.2 (old)$' "$TEST_ROOT/stopped/log"
grep -q '^Gateway is stopped; any staged update activates on its next start$' "$TEST_ROOT/stopped/log"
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
