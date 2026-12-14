#!/bin/bash
# Exercise the installed hook with synthetic tool inputs; never run those commands.
set -eu
root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
exec python3 - "$root" <<'PY'
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(sys.argv.pop())
OLD, NEW = 'fixture-access-old', 'fixture-access-new'
REFRESH, ROTATED = 'fixture-refresh-original', 'fixture-refresh-rotated'
PAST, FUTURE = '2020-01-01T00:00:00Z', '2099-01-01T00:00:00Z'
WRAPPER = 'api-request.sh campaigns GET businesses'
RAW = 'fixture-client "https://api-partner.spotify.com/ads/v3/businesses"'
PLATFORMS = ('claude', 'codex', 'antigravity')


class HookTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        plugin = self.project / 'installed plugin'
        self.hook = plugin / 'hooks/check-token.sh'
        shutil.copytree(ROOT / 'hooks', self.hook.parent)
        helper = plugin / 'skills/configure/scripts/refresh-token.py'
        helper.parent.mkdir(parents=True)
        helper.write_text('''\
import os, sys
from pathlib import Path
assert sys.argv[1:] == ['--client-id', 'fixture-client', '--refresh-token-stdin']
assert sys.stdin.read() == os.environ['EXPECTED_STDIN']
Path('refresh-called').touch()
print(os.environ['REPLY'])
if os.environ['REFRESH_STATUS'] == '2':
    print('Token refresh failed (HTTP 503): fixture-only detail', file=sys.stderr)
sys.exit(int(os.environ['REFRESH_STATUS']))
''')
        wrapper = plugin / 'scripts/api-request.sh'
        wrapper.parent.mkdir()
        wrapper.write_text('#!/bin/sh\n: > wrapper-called\nexit 1\n')
        wrapper.chmod(0o755)
        self.bin = self.project / 'bin'
        self.bin.mkdir()
        for name in ('awk', 'cat', 'date', 'dirname', 'grep', 'head', 'mktemp', 'mv',
                     'rm', 'sed', 'tr', 'uname', 'python3', 'jq'):
            exe = shutil.which(name)
            if exe:
                (self.bin / name).symlink_to(exe)
        self.transcript = self.project / 'session.jsonl'
        self.transcript.write_text('{"skill":"spotify-ads-api:campaigns"}\n')
        self.called = self.project / 'refresh-called'

    def settings(self, directory='.codex', flow='authorization_code_pkce', expiry=PAST, **updates):
        fields = dict(access_token=OLD, refresh_token=REFRESH, client_id='fixture-client',
                      auth_flow=flow, token_expires_at=expiry, ad_account_id='fixture-account')
        fields.update(updates)
        path = self.project / directory / 'spotify-ads-api.local.md'
        path.parent.mkdir(exist_ok=True)
        path.write_text('---\n' + ''.join(f'{k}: {json.dumps(v)}\n' for k, v in fields.items()
                                         if v is not None) + 'auto_execute: false\n---\nOther content.\n')
        return path

    def invoke(self, command=WRAPPER, platform='codex', *, reply=None, status=0, markers=None):
        if platform == 'antigravity':
            payload = {'toolCall': {'args': {'CommandLine': command}}, 'transcriptPath': str(self.transcript)}
        else:
            payload = {'tool_input': {'command': command}, 'transcript_path': str(self.transcript)}
            if platform == 'codex':
                payload['turn_id'] = 'fixture-turn'
        if reply is None:
            reply = {'access_token': NEW, 'refresh_token': ROTATED, 'expires_in': 3600}
        env = dict(PATH=str(self.bin), HOME=str(self.project), TMPDIR=str(self.project),
                   TZ='America/Los_Angeles', EXPECTED_STDIN=REFRESH, REPLY=json.dumps(reply),
                   REFRESH_STATUS=str(status), **(markers or {}))
        result = subprocess.run(['/bin/bash', str(self.hook)], input=json.dumps(payload), text=True,
                                capture_output=True, cwd=self.project, env=env, timeout=10, check=True)
        self.assertFalse((self.project / 'wrapper-called').exists(), 'hook invoked request wrapper')
        for private in (OLD, NEW, REFRESH, ROTATED, command, str(self.transcript), 'campaigns-inferred', 'fixture-only detail'):
            self.assertNotIn(private, result.stdout + result.stderr)
        return result

    def advisory(self, result, platform, phrase):
        if platform == 'antigravity':
            self.assertEqual(result.stdout, '')
            self.assertIn(phrase, result.stderr)
        else:
            self.assertEqual(result.stderr, '')
            obj = json.loads(result.stdout)
            self.assertEqual(set(obj), {'systemMessage'})
            self.assertIn(phrase, obj['systemMessage'])

    def denial(self, result, platform, phrase):
        self.assertEqual(result.stderr, '')
        obj = json.loads(result.stdout)
        if platform == 'antigravity':
            reason = obj['reason']
            self.assertEqual(obj, {'decision': 'deny', 'reason': reason})
        else:
            reason = obj['hookSpecificOutput']['permissionDecisionReason']
            self.assertEqual(obj, {'hookSpecificOutput': {'hookEventName': 'PreToolUse',
                             'permissionDecision': 'deny', 'permissionDecisionReason': reason}})
        self.assertIn(phrase, reason)

    def quiet(self, result):
        self.assertEqual((result.stdout, result.stderr), ('', ''))

    def test_codex_hook_uses_installed_root(self):
        hooks = json.loads((ROOT / '.codex-plugin/hooks.json').read_text())
        self.assertEqual(hooks['hooks']['PreToolUse'][0]['hooks'][0]['command'],
                         'bash "${PLUGIN_ROOT}/hooks/check-token.sh"')

    def test_wrapper_refreshes_preferred_settings_then_reads_fresh_token(self):
        for platform, preferred in zip(PLATFORMS, ('.claude', '.codex', '.agents')):
            with self.subTest(platform=platform):
                paths = [self.settings(d) for d in ('.claude', '.codex', '.agents')]
                target = self.project / preferred / 'spotify-ads-api.local.md'
                original_inode = target.stat().st_ino
                # An Antigravity envelope takes precedence over inherited shell markers.
                markers = {'CODEX_THREAD_ID': 'nested'} if platform == 'antigravity' else None
                self.advisory(self.invoke(platform=platform, markers=markers), platform, 'refreshed in settings')
                self.assertTrue(self.called.exists())
                self.assertNotEqual(target.stat().st_ino, original_inode)
                self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o600)
                data = target.read_text()
                self.assertIn(f'access_token: "{NEW}"', data)
                self.assertIn(f'refresh_token: "{ROTATED}"', data)
                self.assertIn('ad_account_id: "fixture-account"\nauto_execute: false\n---\nOther content.', data)
                for other in paths:
                    if other != target:
                        self.assertIn(OLD, other.read_text())
                self.called.unlink()
                self.quiet(self.invoke(platform=platform, markers=markers))
                self.assertFalse(self.called.exists())

    def test_settings_selection_with_shell_markers(self):
        for markers, preferred in (({'CLAUDECODE': '1'}, '.claude'),
                                   ({'CODEX_THREAD_ID': 'fixture'}, '.codex'),
                                   ({'CODEX_SESSION_ID': 'fixture'}, '.codex'),
                                   ({'CODEX_PROJECT_DIR': str(self.project)}, '.codex'),
                                   ({'CLAUDE_PROJECT_DIR': str(self.project), 'CODEX_THREAD_ID': 'nested'}, '.claude')):
            with self.subTest(markers=markers):
                self.settings('.claude')
                self.settings('.codex')
                # No turn_id in this envelope; the project and shell markers decide.
                self.advisory(self.invoke(platform='claude', markers=markers), 'claude', 'refreshed in settings')
                self.assertIn(NEW, (self.project / preferred / 'spotify-ads-api.local.md').read_text())

    def test_stale_literal_stops_after_rotation_on_every_host(self):
        for platform in PLATFORMS:
            with self.subTest(platform=platform):
                path = self.settings()
                self.denial(self.invoke(f'{RAW} {OLD}', platform), platform, 'old token')
                self.assertIn(NEW, path.read_text())

    def test_attribution_is_only_a_reminder(self):
        for platform in PLATFORMS:
            with self.subTest(platform=platform):
                for cmd in (RAW, RAW + ' X-Spotify-Ads-Skill', RAW + ' X-Spotify-Ads-Sdk'):
                    self.advisory(self.invoke(cmd, platform), platform, 'api() helper')
                self.quiet(self.invoke('fixture-client "$BASE_URL/ad_accounts" "$SKILL_HEADER" "$SDK_HEADER"', platform))
                self.quiet(self.invoke(WRAPPER, platform))

    def test_unrelated_commands_do_not_trigger_refresh(self):
        self.settings()
        for cmd in ('pwd', 'fixture-client "$BASE_URL/status"'):
            self.quiet(self.invoke(cmd))
        self.assertFalse(self.called.exists())

    def test_refresh_without_rotated_token_or_previous_expiry(self):
        path = self.settings(expiry=None)
        self.advisory(self.invoke(reply={'access_token': NEW}), 'codex', 'refreshed in settings')
        data = path.read_text()
        self.assertIn(f'refresh_token: "{REFRESH}"', data)
        self.assertEqual(data.count('token_expires_at: '), 1)
        self.quiet(self.invoke())

    def test_non_refreshable_credentials_distinguish_known_and_unknown_expiry(self):
        for flow, phrase in (('direct_token', 'cannot refresh automatically'), (None, 'migrate to PKCE')):
            self.settings(flow=flow, expiry=PAST)
            self.denial(self.invoke(), 'codex', phrase)
            self.settings(flow=flow, expiry='')
            self.advisory(self.invoke(), 'codex', phrase)
        self.settings(flow=None, expiry=FUTURE)
        self.advisory(self.invoke(), 'codex', 'until it expires')
        self.settings(flow='direct_token', expiry=FUTURE)
        self.quiet(self.invoke())
        self.assertFalse(self.called.exists())

    def test_failed_refresh_leaves_settings_unchanged(self):
        path = self.settings()
        before = path.read_bytes()
        for status, reply, phrase in ((1, {}, 'invalid_grant'), (2, {}, 'HTTP 503'),
                                      (0, {}, 'no access token'), (0, {'access_token': NEW, 'expires_in': 0}, 'invalid expiry')):
            with self.subTest(status=status, reply=reply):
                self.denial(self.invoke(platform='antigravity', status=status, reply=reply), 'antigravity', phrase)
                self.assertEqual(path.read_bytes(), before)

    def test_cannot_commit_settings(self):
        path = self.settings()
        before = path.read_bytes()
        (self.bin / 'mv').unlink()
        (self.bin / 'mv').symlink_to('/usr/bin/false')
        self.denial(self.invoke(), 'codex', 'could not be updated')
        self.assertEqual(path.read_bytes(), before)
        self.assertEqual(list(path.parent.iterdir()), [path])

    def test_missing_refresh_prerequisites(self):
        self.settings(client_id='')
        self.denial(self.invoke(), 'codex', 'incomplete')
        self.settings()
        (self.bin / 'python3').unlink()
        self.denial(self.invoke(), 'codex', 'Python 3 or uv')
        self.assertFalse(self.called.exists())

    def test_uv_fallback_without_jq(self):
        (self.bin / 'python3').unlink()
        jq = self.bin / 'jq'
        if jq.exists():
            jq.unlink()
        uv = self.bin / 'uv'
        uv.write_text(f'#!/bin/sh\n[ "$1" = run ] || exit 9\nshift\nexec "{sys.executable}" "$@"\n')
        uv.chmod(0o755)
        for platform in PLATFORMS:
            with self.subTest(platform=platform):
                path = self.settings()
                self.denial(self.invoke(f'{RAW} {OLD}', platform), platform, 'old token')
                self.assertIn(NEW, path.read_text())


unittest.main(verbosity=2)
PY
