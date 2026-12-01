#!/bin/sh
set -eu

fail() { echo "FAIL: $1" >&2; exit 1; }

if command -v node >/dev/null 2>&1; then
	node -e 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' root/usr/share/luci/menu.d/luci-app-openclaw.json
	node -e 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' root/usr/share/rpcd/acl.d/luci-app-openclaw.json
	for file in htdocs/luci-static/resources/openclaw/api.js htdocs/luci-static/resources/view/openclaw/*.js; do
		node --check "$file" >/dev/null || fail "JavaScript syntax: $file"
	done
	node --input-type=module - <<'NODE'
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const init = fs.readFileSync('root/etc/init.d/openclaw', 'utf8');
const [, patch] = init.match(/^patch_modern_iframe_headers\(\) \{[\s\S]*?<<'NODE'\n([\s\S]*?)^NODE$/m);
const workspace = fs.mkdtempSync(path.join(os.tmpdir(), 'openclaw-iframe-test-'));
const file = path.join(workspace, 'control-ui-csp-fixture.mjs');
const patchFile = path.join(workspace, 'patch.mjs');
const formatted = `
function buildControlUiCspHeader(options) {
	const ancestors = options?.frameAncestors;
	return "frame-ancestors " + (ancestors?.length ? ancestors.join(" ") : "'none'");
}
function applyControlUiSecurityHeaders(res, context) {
	if (context?.frameAncestors.length) res.removeHeader("X-Frame-Options");
	else res.setHeader("X-Frame-Options", "DENY");
	res.setHeader("Content-Security-Policy", buildControlUiCspHeader({ frameAncestors: context?.frameAncestors }));
}
export { buildControlUiCspHeader, applyControlUiSecurityHeaders };
`;
const minified = formatted.replaceAll(/\s*\n\s*/g, '')
	.replaceAll(') {', '){').replaceAll(', ', ',').replaceAll('if (', 'if(')
	.replaceAll(/"(X-Frame-Options|DENY|Content-Security-Policy)"/g, '`$1`');
const legacy = formatted
	.replace('function buildControlUiCspHeader(options) {\n', `function buildControlUiCspHeader(options) {\n\toptions = { ...options, frameAncestors: options?.frameAncestors ?? ["http://192.0.2.10"] }; // patched by luci-app-openclaw\n`)
	.replaceAll('context?.frameAncestors', 'luciFrameAncestors')
	.replace('function applyControlUiSecurityHeaders(res, context) {\n', `function applyControlUiSecurityHeaders(res, context) {\n\tconst luciFrameAncestors = context?.frameAncestors ?? ["http://192.0.2.10"]; // patched by luci-app-openclaw\n`);

let revision = 0;
async function applyPatch(addresses, listeners) {
	const previousArgs = process.argv;
	process.argv = [process.execPath, '-', file, addresses, listeners];
	try {
		await import(`${pathToFileURL(patchFile)}?revision=${++revision}`);
	} finally {
		process.argv = previousArgs;
	}
}

function checkPolicy(controlUi, expected, context) {
	const headers = new Map([['X-Frame-Options', 'DENY']]);
	controlUi.applyControlUiSecurityHeaders({
		setHeader: (name, value) => headers.set(name, value),
		removeHeader: name => headers.delete(name)
	}, context);
	const policy = `frame-ancestors ${expected.join(' ') || "'none'"}`;
	assert.equal(headers.get('Content-Security-Policy'), policy);
	assert.equal(headers.get('X-Frame-Options'), expected.length ? undefined : 'DENY');
	assert.equal(controlUi.buildControlUiCspHeader(context), policy);
}

async function checkPatch(addresses, listeners, expected) {
	await applyPatch(addresses, listeners);
	const controlUi = await import(`${pathToFileURL(file)}?revision=${revision}`);
	checkPolicy(controlUi, expected);
	checkPolicy(controlUi, ['https://console.example'], { frameAncestors: ['https://console.example'] });
	checkPolicy(controlUi, [], { frameAncestors: [] });
	return fs.readFileSync(file, 'utf8');
}

try {
	fs.writeFileSync(patchFile, patch);
	for (const source of [minified, formatted, legacy]) {
		fs.writeFileSync(file, source);
		const addresses = '192.0.2.1 2001:db8::1/64';
		const listeners = '0.0.0.0:8080 [::]:80';
		const expected = ['http://192.0.2.1:8080', 'http://[2001:db8::1]'];
		const patched = await checkPatch(addresses, listeners, expected);
		assert.equal(await checkPatch(addresses, listeners, expected), patched);
		assert.doesNotMatch(await checkPatch('192.0.2.2', listeners, ['http://192.0.2.2:8080']), /192\.0\.2\.1:/);
		assert.doesNotMatch(await checkPatch(addresses, '127.0.0.1:80', []), /luci-iframe-|192\.0\.2\./);
	}
	const unknown = minified.replace('if(context?.frameAncestors.length)', 'if(Boolean(context?.frameAncestors.length))');
	fs.writeFileSync(file, unknown);
	await assert.rejects(applyPatch('192.0.2.1', '0.0.0.0:80'), /Unrecognized Control UI frame policy/);
	assert.equal(fs.readFileSync(file, 'utf8'), unknown);
} finally {
	fs.rmSync(workspace, { recursive: true, force: true });
}
NODE
else
	echo "SKIP: node unavailable"
fi

grep -q '"type": "view"' root/usr/share/luci/menu.d/luci-app-openclaw.json || fail "menu must route to JS views"
grep -q '"luci.openclaw"' root/usr/share/rpcd/acl.d/luci-app-openclaw.json || fail "ACL must grant the rpcd object"
grep -q '"read"' root/usr/share/rpcd/acl.d/luci-app-openclaw.json || fail "read ACL missing"
grep -q '"write"' root/usr/share/rpcd/acl.d/luci-app-openclaw.json || fail "write ACL missing"
grep -q "'require baseclass';" htdocs/luci-static/resources/openclaw/api.js || fail "shared LuCI module must require baseclass"
grep -q 'return baseclass.extend({' htdocs/luci-static/resources/openclaw/api.js || fail "shared LuCI module must export a LuCI class"
grep -q "uninstallLog: call('uninstall_log')" htdocs/luci-static/resources/openclaw/api.js || fail "uninstall task log RPC missing"
grep -q 'oc-capacity-grid' htdocs/luci-static/resources/view/openclaw/overview.js || fail "install capacity details missing"
grep -q 'api.upgradeLog()' htdocs/luci-static/resources/view/openclaw/overview.js || fail "upgrade task must use the persistent task panel"
grep -q "'type': 'button'" htdocs/luci-static/resources/view/openclaw/overview.js || fail "overview buttons must not submit forms"
grep -q "'type': 'button'" htdocs/luci-static/resources/view/openclaw/advanced.js || fail "channel/config buttons must not submit forms"
grep -q 'closeButton:' htdocs/luci-static/resources/openclaw/ui.js || fail "synchronous modal close helper must be defined in shared ui.js"
grep -q 'ev.preventDefault()' htdocs/luci-static/resources/openclaw/ui.js || fail "modal close must prevent default submission"
grep -q 'ocui.closeButton' htdocs/luci-static/resources/view/openclaw/overview.js || fail "overview must use shared closeButton from ocui"
grep -q 'api.setupLog().then' htdocs/luci-static/resources/view/openclaw/overview.js || fail "setup submission recovery check missing"
grep -q 'showAcceptedTask' htdocs/luci-static/resources/view/openclaw/overview.js || fail "accepted setup must use the persistent task panel"
if grep -q "button(_('Close')" htdocs/luci-static/resources/view/openclaw/overview.js; then
	fail "modal close buttons must not use the asynchronous action wrapper"
fi
if grep -q 'showTask:' htdocs/luci-static/resources/view/openclaw/overview.js; then
	fail "long-running task logs must not use a modal"
fi

echo ok
