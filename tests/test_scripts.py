#!/usr/bin/env python3
"""Exercise scripts with mocked apt/Git/repo; never prepare the host or sync Android."""
import json
import base64
import hashlib
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class ScriptsTest(unittest.TestCase):
    def bash(self, code, **kwargs):
        return subprocess.run(['bash', '-c', code], text=True, capture_output=True,
                              cwd=ROOT, timeout=20, **kwargs)

    def test_syntax(self):
        for script in (ROOT / 'scripts').glob('*.sh'):
            self.assertEqual(subprocess.run(['bash', '-n', str(script)]).returncode, 0)

    def test_package_patterns_preserve_non_cuda_and_multiarch(self):
        data = ('cuda-toolkit-12-8\tinstalled\nlibcublas12:amd64\tinstalled\n'
                'nsight-compute\tconfig-files\nnvidia-driver-550\tinstalled\n'
                'libc6:amd64\tinstalled\ncuda-old\tnot-installed\n')
        r = self.bash("source scripts/common.sh; match_packages '*cuda*' '*cublas*' 'nsight*'", input=data)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.splitlines(), ['cuda-toolkit-12-8', 'libcublas12:amd64', 'nsight-compute'])

    def test_auto_jobs_bounds_cpu_and_memory(self):
        for cpus, kib, expected in [(64, 128 * 1048576, 8), (2, 64 * 1048576, 2),
                                     (16, 8 * 1048576, 2), (1, 512000, 1)]:
            r = self.bash(f'source scripts/common.sh; auto_sync_jobs {cpus} {kib}')
            self.assertEqual(r.stdout.strip(), str(expected))

    def test_nvidia_detection_controls_driver_purge(self):
        for gpu, expected in [(True, False), (False, True)]:
            r = self.bash('source scripts/prepare-server.sh; DRY_RUN=1; NVIDIA_MODE=auto; '
                          'shopt -s nullglob; has_nvidia_gpu() { return ' + ('0' if gpu else '1') + '; }; '
                          'cleanup_cuda')
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(r'\*nvidia\*' in r.stdout, expected)
            self.assertIn(r'\*cuda\*', r.stdout)
            self.assertIn('--allow-change-held-packages', r.stdout)

    def test_purge_packages_allows_held_packages_on_live_run(self):
        r = self.bash('''source scripts/prepare-server.sh
DRY_RUN=0
dpkg-query() { printf 'cuda-toolkit-12-8\tinstalled\n'; }
run() { printf 'RUN'; printf ' %s' "$@"; printf '\n'; }
purge_packages '*cuda*'
''')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('--allow-change-held-packages', r.stdout)
        self.assertIn('cuda-toolkit-12-8', r.stdout)

    def test_prepare_dry_run_never_executes_mutations(self):
        with tempfile.TemporaryDirectory() as d:
            sentinel = Path(d) / 'called'
            stub = Path(d) / 'bad-command'
            stub.write_text('#!/bin/sh\ntouch "' + str(sentinel) + '"\nexit 99\n')
            stub.chmod(0o755)
            for name in ['apt-get', 'apt', 'sudo', 'useradd', 'install', 'rm', 'ldconfig',
                         'systemctl', 'add-apt-repository', 'runuser', 'umount']:
                (Path(d) / name).symlink_to(stub.name)
            env = dict(os.environ, PATH=d + ':' + os.environ['PATH'])
            r = subprocess.run(['bash', str(ROOT / 'scripts/prepare-server.sh'), '--dry-run'],
                               env=env, text=True, capture_output=True, timeout=20)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertFalse(sentinel.exists())
            self.assertIn('full-upgrade', r.stdout)
            self.assertIn('snapd', r.stdout)
            self.assertIn('\a', r.stdout)

    def test_snap_cleanup_targets_only_expected_squashfs_mounts(self):
        # Source functions without calling main; replace run with a recorder.
        r = self.bash('''source scripts/prepare-server.sh
DRY_RUN=0; INVOKER_HOME=/home/test; BUILD_HOME=/home/builder
run() { printf 'RUN'; printf ' %s' "$@"; printf '\n'; }
purge_packages() { :; }
systemctl() { return 1; }
findmnt() { printf '/other/app\n/snap/core/1\n/var/lib/snapd/snap/snapd/1\n'; }
cleanup_snap
''')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('RUN umount -- /snap/core/1', r.stdout)
        self.assertIn('RUN umount -- /var/lib/snapd/snap/snapd/1', r.stdout)
        self.assertNotIn('umount -- /other/app', r.stdout)

    def test_repo_launcher_checksum_controls_installation(self):
        with tempfile.TemporaryDirectory() as d:
            data = b'#!/usr/bin/env python3\n# fixture, not executed\n'
            payload = Path(d) / 'payload.base64'
            payload.write_bytes(base64.b64encode(data))
            destination = Path(d) / 'repo'
            prefix = ('source scripts/prepare-server.sh; '
                      f'REPO_LAUNCHER_URL={shlex.quote(payload.as_uri())}; ')
            r = self.bash(prefix + 'REPO_LAUNCHER_SHA256=' + hashlib.sha256(data).hexdigest() + '; '
                          f'install_repo_launcher {shlex.quote(str(destination))} {os.getuid()} {os.getgid()}')
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(destination.read_bytes(), data)
            self.assertTrue(os.access(destination, os.X_OK))
            destination.write_bytes(b'preserve this existing launcher')
            r = self.bash(prefix + 'REPO_LAUNCHER_SHA256=' + '0' * 64 + '; '
                          f'install_repo_launcher {shlex.quote(str(destination))} {os.getuid()} {os.getgid()}')
            self.assertNotEqual(r.returncode, 0)
            self.assertEqual(destination.read_bytes(), b'preserve this existing launcher')


@unittest.skipIf(os.geteuid() == 0, 'Sync intentionally refuses root; run tests as a normal user')
class SyncIntegrationTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.bin = self.base / 'bin'
        self.bin.mkdir()
        self.checkout = self.base / 'checkout'
        self.events = self.base / 'events.jsonl'
        driver = self.bin / 'driver'
        driver.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
name=pathlib.Path(sys.argv[0]).name; args=sys.argv[1:]
with open(os.environ['EMERALD_TEST_EVENTS'], 'a') as f: f.write(json.dumps([name,args])+'\\n')
if name=='git':
    if 'ls-remote' in args: sys.exit(int(os.environ.get('EMERALD_TEST_PRIVATE_RC','0')))
    if '--git-dir=.repo/manifests.git' in args:
        print(os.environ.get('EMERALD_TEST_MANIFEST_URL','https://github.com/emeraldhos3/manifest.git'))
    elif 'user.name' in args: print('Fixture Builder')
    elif 'user.email' in args: print('fixture@localhost')
elif name=='findmnt': print('ext4')
elif name=='df': print('Filesystem 1-blocks Used Available Capacity Mounted on\\nfixture 9999999999999 1 9000000000000 1% /')
elif name=='repo':
    if args[0]=='init':
        pathlib.Path('.repo/manifests.git').mkdir(parents=True,exist_ok=True)
        pathlib.Path('.repo/manifest.xml').write_text('<manifest/>')
    elif args[0]=='sync':
        code=int(os.environ.get('EMERALD_TEST_SYNC_RC','0'))
        if code: sys.exit(code)
        p=pathlib.Path('vendor/xiaomi/emerald/verify.sh');p.parent.mkdir(parents=True,exist_ok=True)
        p.write_text('#!/bin/sh\\nprintf "fixture vendor verification\\\\n"\\nexit '+os.environ.get('EMERALD_TEST_VERIFY_RC','0')+'\\n');p.chmod(0o755)
        p=pathlib.Path('device/xiaomi/emerald/build/apply-patches.sh');p.parent.mkdir(parents=True,exist_ok=True)
        p.write_text('#!/bin/sh\\necho fixture source integration\\n');p.chmod(0o755)
    elif args[0]=='manifest': pathlib.Path(args[args.index('-o')+1]).write_text('<manifest/>')
''')
        driver.chmod(0o755)
        for name in ['git', 'git-lfs', 'repo', 'findmnt', 'df']:
            (self.bin / name).symlink_to('driver')
        self.env = dict(os.environ, PATH=str(self.bin) + ':' + os.environ['PATH'],
                        XDG_STATE_HOME=str(self.base / 'state'),
                        EMERALD_TEST_EVENTS=str(self.events))

    def invoke(self, *args):
        return subprocess.run(['bash', str(ROOT / 'scripts/sync-sources.sh'),
                               '--checkout', str(self.checkout), *args], env=self.env,
                              text=True, capture_output=True, timeout=20)

    def calls(self):
        return [json.loads(l) for l in self.events.read_text().splitlines()] if self.events.exists() else []

    def test_sync_verify_and_lock_manifest_without_build(self):
        r = self.invoke('--jobs', '2')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        calls = self.calls()
        init = next(args for name, args in calls if name == 'repo' and args[0] == 'init')
        self.assertIn('https://github.com/emeraldhos3/manifest.git', init)
        self.assertIn('--git-lfs', init)
        self.assertIn('--depth=1', init)
        sync = next(args for name, args in calls if name == 'repo' and args[0] == 'sync')
        self.assertIn('--retry-fetches=5', sync)
        self.assertEqual(sync[sync.index('--jobs-checkout') + 1], '2')
        self.assertNotIn('--force-sync', sync)
        self.assertTrue((self.checkout / '.repo/emerald-manifest.lock.xml').is_file())
        self.assertIn('fixture vendor verification', r.stdout)
        self.assertIn('\a', r.stdout)
        self.assertNotIn('m', [name for name, _ in calls])

    def test_branch_and_force_sync_flags(self):
        r = self.invoke('--branch', 'custom-branch', '--force-sync')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        calls = self.calls()
        init = next(args for name, args in calls if name == 'repo' and args[0] == 'init')
        idx = init.index('-b')
        self.assertEqual(init[idx + 1], 'custom-branch')
        sync = next(args for name, args in calls if name == 'repo' and args[0] == 'sync')
        self.assertIn('--force-sync', sync)

    def test_private_access_fails_before_download(self):
        self.env['EMERALD_TEST_PRIVATE_RC'] = '128'
        r = self.invoke()
        self.assertNotEqual(r.returncode, 0)
        self.assertFalse(self.checkout.exists())
        self.assertFalse(any(name == 'repo' for name, _ in self.calls()))
        self.assertIn('\a\a\a', r.stdout)

    def test_sync_failure_does_not_verify_or_report_success(self):
        self.env['EMERALD_TEST_SYNC_RC'] = '28'
        r = self.invoke()
        self.assertEqual(r.returncode, 28, r.stdout + r.stderr)
        self.assertNotIn('ГОТОВО:', r.stdout)
        self.assertFalse((self.checkout / '.repo/emerald-manifest.lock.xml').exists())

    def test_bad_vendor_checksum_is_a_failure(self):
        self.env['EMERALD_TEST_VERIFY_RC'] = '17'
        r = self.invoke()
        self.assertEqual(r.returncode, 17, r.stdout + r.stderr)
        self.assertNotIn('ГОТОВО:', r.stdout)
        self.assertFalse((self.checkout / '.repo/emerald-manifest.lock.xml').exists())

    def test_old_local_manifest_is_preserved_and_reported(self):
        p = self.checkout / '.repo/local_manifests/emerald.xml'
        p.parent.mkdir(parents=True)
        p.write_text('<manifest><project name="old" path="vendor/xiaomi/emerald"/></manifest>')
        original = p.read_bytes()
        r = self.invoke()
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(p.read_bytes(), original)
        self.assertFalse(any(name == 'repo' for name, _ in self.calls()))

    def test_manifest_switch_requires_explicit_flag(self):
        (self.checkout / '.repo/manifests.git').mkdir(parents=True)
        (self.checkout / '.repo/manifest.xml').write_text('<manifest/>')
        self.env['EMERALD_TEST_MANIFEST_URL'] = 'https://github.com/Evolution-X/manifest'
        r = self.invoke()
        self.assertNotEqual(r.returncode, 0)
        self.assertFalse(any(name == 'repo' for name, _ in self.calls()))
        r = self.invoke('--switch-manifest')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_dry_run_has_no_download_or_checkout(self):
        r = self.invoke('--dry-run')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse(self.checkout.exists())
        self.assertEqual(self.calls(), [])


if __name__ == '__main__':
    unittest.main()
