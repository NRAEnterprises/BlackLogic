"""Non-destructive installer regressions. Only isolated shell blocks and stubs run."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


def block(filename, start, end):
    contents = (ROOT / filename).read_text()
    begin = contents.index(start) + len(start)
    return contents[begin:contents.index(end, begin)]


def bash(script, *args):
    return subprocess.run(['bash', '-c', 'PATH=/nonexistent;\n' + script, '--', *args], text=True,
                          capture_output=True, timeout=10)


class InstallerTests(unittest.TestCase):
    def test_format_failure_does_not_call_blanket_drive_fixer(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            source = (ROOT / 'blacklogic.sh').read_text()
            (path / 'blacklogic.sh').write_text(source.replace(
                '/var/log/blacklogic.log', f'{temp}/run.log'))
            (path / 'blacklogic-ensure-tools.sh').write_text(
                'require_root() { :; }; ensure_tools() { :; }\n')
            (path / 'blacklogic-storage.sh').write_text(
                'bl_storage_init() { :; }; bl_prepare_run() { :; }; bl_cleanup_run() { :; }\n')
            for name, code in [('keep-awake', 0), ('01-env', 0), ('02-format', 1),
                               ('fix-drives', 0), ('03-install', 0), ('pool-agent', 0)]:
                script = path / f'blacklogic-{name}.sh'
                script.write_text(f'#!/bin/bash\necho called:{name}\nexit {code}\n')
                script.chmod(0o755)
            for status in (1, 2, 20):
                with self.subTest(format_status=status):
                    (path / 'blacklogic-02-format.sh').write_text(
                        f'#!/bin/bash\necho called:02-format\nexit {status}\n')
                    result = subprocess.run(['bash', str(path / 'blacklogic.sh')],
                                            cwd='/', text=True, capture_output=True,
                                            timeout=10, env={**os.environ, 'LC_ALL': 'C'})
                    self.assertEqual(result.returncode, status, result.stdout)
                    self.assertEqual(result.stdout.count('called:02-format'), 1)
                    for name in ('fix-drives', '03-install', 'pool-agent'):
                        self.assertNotIn(f'called:{name}', result.stdout)

    def test_failed_root_mount_never_formats_the_lv(self):
        script = block('blacklogic-03-install.sh',  '\nmkdir -p "$MOUNT_DIR"\n',
                        '\nroot_source=')
        result = bash('MOUNT_DIR=/mock; ROOT_PATH=/dev/mock; '
                      'mountpoint() { return 1; }; mount() { return 1; }; '
                      'mkfs.btrfs() { echo attempted-format; }; '
                      'fail() { echo "$*"; exit 1; }; stage_fail() { echo "$*"; exit "$1"; };\n' + script)
        self.assertEqual(result.returncode, 20)
        self.assertNotIn('attempted-format', result.stdout)

    def test_hdd_pool_uses_gib_not_mib(self):
        size = block('blacklogic-02-format.sh', 'STARTING_POOL_GIB=', '\n')
        partition = block('blacklogic-02-format.sh', '    if [ "$CLASS" -eq 10 ]; then\n',
                          '        LVM_PART=')
        result = bash('STARTING_POOL_GIB=' + size + '\nDEV=/dev/mock\n'
                      'parted() { printf "%s\\n" "${@: -1}" >&3; }; exec 3>&1\n' + partition)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), '65537MiB')

    def test_efi_and_boot_paths_are_saved_on_first_eligible_disk(self):
        block_text = block('blacklogic-02-format.sh',
                           '# Save boot and EFI partition paths for install stage (first drive with these partitions)\n',
                           '\n    record_drive_done')
        with tempfile.TemporaryDirectory() as temp:
            state = Path(temp) / 'state'
            result = bash('STATE_FILE=$1; EFI_PART_SAVED=0; PS=p; CLASS=100;\n'
                          'for DEV in /dev/nvme0n1 /dev/nvme1n1; do\n' + block_text + '\ndone',
                          str(state))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(state.exists(), 'partition paths were not written')
            self.assertEqual(state.read_text(), 'EFI_PART=/dev/nvme0n1p2\nBOOT_PART=/dev/nvme0n1p1\n')

    def test_mount_fixer_targets_the_installer_root_lv(self):
        script = block('blacklogic-fix-mount.sh', '# Activate the thin pool\n', '\nmkdir -p "$MOUNT_DIR"')
        result = bash('VG_NAME=black_pool; POOL_NAME=black_pool; NEW_SIZE=64G; ROOT_LV=blacklogic;\n'
                      'lvchange() { :; }; udevadm() { :; }; sleep() { :; }; '
                      'lvcreate() { printf "%s\\n" "$@"; }; mkfs.btrfs() { printf "%s\\n" "$@"; };\n'
                      + script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('\nblacklogic\n', result.stdout)
        self.assertIn('/dev/black_pool/blacklogic\n', result.stdout)

    def test_mongodb_is_optional_when_unavailable(self):
        server_packages = block('blacklogic-03-install.sh', '# Server tools\n',
                                '# Container/VM tools')
        for available in (0, 1):
            with self.subTest(available=available):
                result = bash('BASE_PKGS=base; MOUNT_DIR=/mock; warn() { echo "$*" >&2; };\n'
                              'arch-chroot() { [ "$1" = /mock ] && [ "$2 $3 $4" = "pacman -Si mongodb" ] && [ "$status" = 0 ]; };\n'
                              'status=$1;\n'
                              + server_packages + 'printf "%s\\n" "$BASE_PKGS"', str(available))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual('mongodb' in result.stdout.split(), available == 0)
                self.assertEqual('skipping' in result.stderr, available == 1)

    def test_desktop_group_requires_every_member(self):
        verification = block('blacklogic-03-install.sh', 'log "Verifying critical packages..."\n',
                             'log "Critical package verification passed."')
        mocks = r"""
DM_PACKAGE=; DE_PACKAGE=xfce4; MOUNT_DIR=/mock; missing_member=$1
arch-chroot() {
    shift
    case "$1 $2" in
        'pacman -Qq')
            shift 3
            for package; do
                [ "$package" != xfce4 ] || return 1
                [ "$package" != xfce4-panel ] || [ "$missing_member" = no ] || return 1
            done
            ;;
        'pacman -Sgq') printf '%s\n' xfce4-panel xfce4-session ;;
        '/bin/bash -c') return 1 ;;
        *) return 1 ;;
    esac
}
install_package_targets() { return 0; }
"""
        result = bash(mocks + verification, 'no')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        result = bash(mocks + verification, 'yes')
        self.assertEqual(result.returncode, 22)
        self.assertIn('Missing packages: xfce4', result.stdout)


if __name__ == '__main__':
    unittest.main()
