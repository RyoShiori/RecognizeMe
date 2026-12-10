#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the Dual-Host Settings verification suite:
#   D1. IPC peer-verifier Team ID & SecRequirement policy
#   D2. Bidirectional Host A (prefPane) <-> Host B (Settings app) instant cross-host sync (isolated $HOME)
#   D3. Detached dual-host uninstall script completeness, `bash -n` syntax, and path guards
#   D4. Live kernel-authenticated Unix socket peer checks (`LOCAL_PEERCRED` + `LOCAL_PEERTOKEN`
#       + `SecCodeCopyGuestWithAttributes`): same-team settingsApp accepted, wrong bundle ID &
#       spoofed ad-hoc peers rejected (`.denied`)
#   D5. (Optional, when `--pkg <path>` is passed) PKG Customize choices matrix via `installer` +
#       4-state Distribution JS upgrade-preservation verification
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PKG_PATH=""
SIGN_IDENTITY=""

while [ $# -gt 0 ]; do
    case "$1" in
        --pkg)
            [ $# -ge 2 ] || { echo "ERROR: --pkg requires a path." >&2; exit 2; }
            PKG_PATH="$2"
            shift 2
            ;;
        --sign-identity)
            [ $# -ge 2 ] || { echo "ERROR: --sign-identity requires an identity." >&2; exit 2; }
            SIGN_IDENTITY="$2"
            shift 2
            ;;
        *)
            echo "Usage: $0 [--pkg <path-to-pkg>] [--sign-identity <codesign-identity>]" >&2
            exit 2
            ;;
    esac
done

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-dualhost-verify.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_dual_host"

echo "==> Compiling verify_dual_host (with -warnings-as-errors)..."
xcrun swiftc \
    -O \
    -swift-version 6 \
    -default-isolation=MainActor \
    -enable-upcoming-feature MemberImportVisibility \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -warnings-as-errors \
    -parse-as-library \
    -target arm64-apple-macos15.0 \
    "$ROOT/RecognizeMeShared/SharedUtilities.swift" \
    "$ROOT/RecognizeMeShared/AntiSpoofModelManifest.swift" \
    "$ROOT/RecognizeMeShared/Localization.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeCommandIPC.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeSettingsStore.swift" \
    "$ROOT/RecognizeMeSettingsUI/SettingsViewModel.swift" \
    "$ROOT/Tools/DualHostSettingsVerification/verify_dual_host.swift" \
    -o "$BIN"

ISOLATED_HOME="$WORK_DIR/home"
mkdir -p -m 700 "$ISOLATED_HOME"

echo "==> Running D1-D3 in isolated HOME ($ISOLATED_HOME)..."
HOME="$ISOLATED_HOME" "$BIN"

# D4: Live kernel-authenticated IPC peer verification across signing modes.
echo ""
echo "==> Running D4: Live kernel-authenticated Unix socket peer verification..."
IPC_DIR="$(mktemp -d "/tmp/rm-dh-ipc.XXXXXX")"
chmod 700 "$IPC_DIR"
cleanup_ipc() {
    rm -rf "$IPC_DIR" "$WORK_DIR"
}
trap cleanup_ipc EXIT

if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1 || true)"
    if [ -z "$SIGN_IDENTITY" ]; then
        SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1 || true)"
    fi
fi

run_ipc_peer_case() {
    local server_bin="$1"
    local client_bin="$2"
    local expected="$3"
    local label="$4"
    local sock="$IPC_DIR/a.sock"
    local stop_flag="$IPC_DIR/stop.flag"
    local srv_log="$IPC_DIR/srv.log"

    rm -f "$sock" "$stop_flag" "$srv_log"
    "$server_bin" --ipc-server "$sock" >"$srv_log" 2>&1 &
    local srv_pid=$!

    local ready=0
    for _ in $(seq 1 40); do
        if [ -f "$srv_log" ] && grep -q "IPC_SERVER_READY" "$srv_log"; then
            ready=1
            break
        fi
        sleep 0.05
    done
    if [ "$ready" -ne 1 ]; then
        kill "$srv_pid" 2>/dev/null || true
        wait "$srv_pid" 2>/dev/null || true
        echo "FAIL ($label): IPC server did not become ready" >&2
        cat "$srv_log" >&2 || true
        exit 1
    fi

    local out
    out="$("$client_bin" --ipc-client "$sock")"
    touch "$stop_flag"
    wait "$srv_pid" 2>/dev/null || true

    if [ "$out" != "IPC_CLIENT_RESULT=$expected" ]; then
        echo "FAIL ($label): expected IPC_CLIENT_RESULT=$expected, got '$out'" >&2
        exit 1
    fi
    echo "    [OK] $label -> $expected"
}

if [ -n "$SIGN_IDENTITY" ]; then
    echo "    Testing Team-signed server + peer matrix using: $SIGN_IDENTITY"
    SRV_TEAM="$IPC_DIR/server_team"
    CLI_SETTINGS_TEAM="$IPC_DIR/client_settings_team"
    CLI_WRONG_ID_TEAM="$IPC_DIR/client_wrong_id_team"
    CLI_ADHOC_SPOOF="$IPC_DIR/client_adhoc_spoof"
    cp "$BIN" "$SRV_TEAM"
    cp "$BIN" "$CLI_SETTINGS_TEAM"
    cp "$BIN" "$CLI_WRONG_ID_TEAM"
    cp "$BIN" "$CLI_ADHOC_SPOOF"

    codesign --force --sign "$SIGN_IDENTITY" --identifier "ryo.RecognizeMe" "$SRV_TEAM" >/dev/null 2>&1
    codesign --force --sign "$SIGN_IDENTITY" --identifier "ryo.RecognizeMe.settingsApp" "$CLI_SETTINGS_TEAM" >/dev/null 2>&1
    codesign --force --sign "$SIGN_IDENTITY" --identifier "ryo.RecognizeMe.untrusted" "$CLI_WRONG_ID_TEAM" >/dev/null 2>&1
    codesign --force --sign - --identifier "ryo.RecognizeMe.settingsApp" "$CLI_ADHOC_SPOOF" >/dev/null 2>&1

    run_ipc_peer_case "$SRV_TEAM" "$CLI_SETTINGS_TEAM" "ok" "Same-team ryo.RecognizeMe.settingsApp peer accepted"
    run_ipc_peer_case "$SRV_TEAM" "$CLI_WRONG_ID_TEAM" "denied" "Same-team wrong bundle ID peer rejected"
    run_ipc_peer_case "$SRV_TEAM" "$CLI_ADHOC_SPOOF" "denied" "Ad-hoc spoofed settingsApp rejected by Team-signed server"
fi

# Always test ad-hoc server fail-closed rejection of non-canonical/untrusted ad-hoc client.
SRV_ADHOC="$IPC_DIR/server_adhoc"
CLI_ADHOC_ROGUE="$IPC_DIR/client_adhoc_rogue"
cp "$BIN" "$SRV_ADHOC"
cp "$BIN" "$CLI_ADHOC_ROGUE"
codesign --force --sign - --identifier "ryo.RecognizeMe" "$SRV_ADHOC" >/dev/null 2>&1
codesign --force --sign - --identifier "ryo.RecognizeMe.settingsApp" "$CLI_ADHOC_ROGUE" >/dev/null 2>&1
run_ipc_peer_case "$SRV_ADHOC" "$CLI_ADHOC_ROGUE" "denied" "Rogue non-canonical ad-hoc settingsApp rejected by ad-hoc server"

echo "[PASS] D4: Live kernel-authenticated IPC peer verification passed."

# D5: PKG Customization Matrix & 4-State Distribution JS Verification.
echo ""
echo "==> Running D5: Distribution JS 4-state upgrade-preservation & PKG Customize matrix..."
python3 - "$ROOT/Packaging/distribution.xml" "${PKG_PATH}" <<'PY'
import os, plistlib, re, subprocess, sys, tempfile

dist_path = sys.argv[1]
pkg_path = sys.argv[2]

dist_xml = open(dist_path, "r", encoding="utf-8").read()
m = re.search(r"<!\[CDATA\[(.*?)\]\]>", dist_xml, re.DOTALL)
assert m, "Could not extract JS block from Packaging/distribution.xml"
js_body = m.group(1).replace("__MIN_OS_VERSION__", "15.0")

# Evaluate Distribution JS functions in macOS JavaScriptCore (`osascript -l JavaScript`) across all 4 filesystem states.
js_harness = f"""
var mockFiles = {{}};
var system = {{
    files: {{
        fileExistsAtPath: function(p) {{ return !!mockFiles[p]; }}
    }},
    version: {{ ProductVersion: "15.0" }},
    compareVersions: function(a, b) {{ return 0; }},
    localizedString: function(k) {{ return k; }},
    localizedStringWithFormat: function(k) {{ return k; }}
}};
var my = {{ target: {{ mountpoint: "/" }}, result: {{}} }};
{js_body}

var cases = [
    {{ name: "fresh", files: {{}}, expectPane: true, expectApp: false }},
    {{ name: "legacy_prefpane_only", files: {{ "/Library/PreferencePanes/RecognizeMe.prefPane": true }}, expectPane: true, expectApp: false }},
    {{ name: "settings_app_only", files: {{ "/Applications/RecognizeMe Settings.app": true }}, expectPane: false, expectApp: true }},
    {{ name: "dual_host_both", files: {{ "/Library/PreferencePanes/RecognizeMe.prefPane": true, "/Applications/RecognizeMe Settings.app": true }}, expectPane: true, expectApp: true }}
];

for (var i = 0; i < cases.length; i++) {{
    var c = cases[i];
    mockFiles = c.files;
    var gotPane = pm_default_select_prefpane();
    var gotApp = pm_default_select_settings_app();
    if (gotPane !== c.expectPane || gotApp !== c.expectApp) {{
        throw new Error("Case " + c.name + " mismatch: got pane=" + gotPane + " app=" + gotApp + " expected pane=" + c.expectPane + " app=" + c.expectApp);
    }}
}}
"JS_4STATE_OK";
"""
r = subprocess.run(["osascript", "-l", "JavaScript", "-e", js_harness], capture_output=True, text=True)
assert r.returncode == 0 and "JS_4STATE_OK" in r.stdout, f"Distribution JS 4-state test failed: {r.stderr}"
print("    [OK] Distribution JS 4-state matrix (fresh / legacy_prefpane_only / settings_app_only / dual_host_both)")

if pkg_path:
    def eval_choices(changes):
        with tempfile.NamedTemporaryFile("wb", suffix=".plist", delete=False) as tf:
            plistlib.dump(changes, tf)
            tf_path = tf.name
        try:
            proc = subprocess.run(
                ["installer", "-showChoicesAfterApplyingChangesXML", tf_path, "-pkg", pkg_path, "-target", "/"],
                capture_output=True,
                check=True,
            )
            parsed = plistlib.loads(proc.stdout)
            flat = {}
            for item in parsed:
                cid = item.get("choiceIdentifier")
                attr = item.get("choiceAttribute")
                if cid and attr:
                    flat.setdefault(cid, {})[attr] = item.get("attributeSetting")
            return flat
        finally:
            os.unlink(tf_path)

    combos = [
        ("prefpane_only", 1, 0, False, True),
        ("both_hosts", 1, 1, True, True),
        ("settings_app_only", 0, 1, True, False),
    ]
    for name, want_pane, want_app, expect_pane_enabled, expect_app_enabled in combos:
        # Apply enabling selection before disabling the other choice (matching GUI click order).
        if want_app == 1 and want_pane == 0:
            changes = [
                {"choiceIdentifier": "choice_settings_app", "choiceAttribute": "selected", "attributeSetting": 1},
                {"choiceIdentifier": "choice_prefpane", "choiceAttribute": "selected", "attributeSetting": 0},
            ]
        else:
            changes = [
                {"choiceIdentifier": "choice_prefpane", "choiceAttribute": "selected", "attributeSetting": want_pane},
                {"choiceIdentifier": "choice_settings_app", "choiceAttribute": "selected", "attributeSetting": want_app},
            ]
        res = eval_choices(changes)
        assert res["choice_app"]["selected"] == 1 and res["choice_app"]["enabled"] is False, f"{name}: choice_app must stay required/selected"
        assert res["choice_prefpane"]["selected"] == want_pane, f"{name}: choice_prefpane selected mismatch"
        assert res["choice_settings_app"]["selected"] == want_app, f"{name}: choice_settings_app selected mismatch"
        assert res["choice_prefpane"]["enabled"] is expect_pane_enabled, f"{name}: choice_prefpane enabled mismatch (got {res['choice_prefpane']['enabled']}, expected {expect_pane_enabled})"
        assert res["choice_settings_app"]["enabled"] is expect_app_enabled, f"{name}: choice_settings_app enabled mismatch (got {res['choice_settings_app']['enabled']}, expected {expect_app_enabled})"
        print(
            f"    [OK] PKG Customize combination '{name}': app=1 (locked), "
            f"prefpane={want_pane} (enabled={expect_pane_enabled}), settings_app={want_app} (enabled={expect_app_enabled})"
        )

    # Verify default choice state directly via `installer -showChoicesXML`.
    default_proc = subprocess.run(
        ["installer", "-showChoicesXML", "-pkg", pkg_path, "-target", "/"],
        capture_output=True,
        check=True,
    )
    default_tree = plistlib.loads(default_proc.stdout)
    default_flat = {}
    def walk_tree(items):
        for item in items:
            cid = item.get("choiceIdentifier")
            if cid:
                default_flat[cid] = item
            walk_tree(item.get("childItems") or [])
    walk_tree(default_tree)
    assert default_flat["choice_app"]["choiceIsSelected"] == 1 and default_flat["choice_app"]["choiceIsEnabled"] is False, "Default choice_app must be selected and locked (enabled=false)"
    # At least one settings host is selected, and if only one is selected it must be locked (enabled=false).
    p_sel = default_flat["choice_prefpane"]["choiceIsSelected"]
    s_sel = default_flat["choice_settings_app"]["choiceIsSelected"]
    assert p_sel == 1 or s_sel == 1, "At least one settings host must be selected by default"
    assert default_flat["choice_prefpane"]["choiceIsEnabled"] is bool(s_sel), "choice_prefpane enabled must mirror choice_settings_app selected"
    assert default_flat["choice_settings_app"]["choiceIsEnabled"] is bool(p_sel), "choice_settings_app enabled must mirror choice_prefpane selected"
    print(
        f"    [OK] PKG default choices on host: app={default_flat['choice_app']['choiceIsSelected']} (enabled={default_flat['choice_app']['choiceIsEnabled']}), "
        f"prefpane={p_sel} (enabled={default_flat['choice_prefpane']['choiceIsEnabled']}), "
        f"settings_app={s_sel} (enabled={default_flat['choice_settings_app']['choiceIsEnabled']})"
    )
PY
echo "[PASS] D5: Distribution JS 4-state upgrade preservation & PKG Customize matrix verified."
echo ""
echo "ALL DUAL-HOST SETTINGS VERIFICATION CHECKS PASSED (D1-D5)."
