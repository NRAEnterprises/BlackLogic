"""Run the actual recovery functions with inert package, boot, and service commands."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / 'blacklogic-install-recovery.sh'


class RecoveryTests(unittest.TestCase):
    def run_recovery(self, checks, *args):
        with tempfile.TemporaryDirectory() as tmp:
            script = 'source "$1" || exit 99; MOUNT_DIR=$2; SCRIPT_DIR=$2; shift 2;\n' + checks
            result = subprocess.run(['bash', '-u', '-c', script, '--', str(HELPER), tmp, *args],
                                    text=True, capture_output=True, timeout=5)
            calls = Path(tmp) / 'calls'
            return result, calls.read_text().splitlines() if calls.exists() else []

    def test_package_transport_requires_confirmed_connectivity(self):
        script = r'''
package_pacman() {
    printf 'pacman %s\n' "$*" >> "$MOUNT_DIR/calls"
    if [[ "$*" == *--downloadonly* && ! -e "$MOUNT_DIR/attempted" ]]; then
        touch "$MOUNT_DIR/attempted"; echo 'Could not resolve host: mirror'; return 1
    fi
}
timeout() { echo probe >> "$MOUNT_DIR/calls"; return "$probe_status"; }
probe_status=$1
install_package_targets networkmanager
'''
        download = 'pacman -S --noconfirm --needed --downloadonly -- networkmanager'
        install = 'pacman -S --noconfirm --needed -- networkmanager'
        for status, expected in [('0', [download, 'probe', download, install]),
                                 ('1', [download, 'probe'])]:
            with self.subTest(probe=status):
                result, calls = self.run_recovery(script, status)
                self.assertEqual(result.returncode, int(status), result.stdout + result.stderr)
                self.assertEqual(calls, expected)

    def test_http_404_gets_one_sync_and_upgrade_not_a_partial_upgrade(self):
        result, calls = self.run_recovery(r'''
package_pacman() {
    echo "$*" >> "$MOUNT_DIR/calls"
    if [[ "$*" == *--downloadonly* ]]; then
        echo 'failed retrieving file grub.pkg.tar.zst: The requested URL returned error: 404'; return 1
    fi
}
install_package_targets grub || exit 98
install_package_targets networkmanager
''')
        self.assertEqual(result.returncode, 1)
        self.assertEqual(calls, ['-S --noconfirm --needed --downloadonly -- grub',
                                 '-Syu --noconfirm --needed -- grub',
                                 '-S --noconfirm --needed --downloadonly -- networkmanager'])

    def test_hard_package_errors_are_not_retried(self):
        for detail in ('error: invalid or corrupted package (PGP signature)', 'unable to lock database',
                       'target not found: example', 'No space left on device',
                       'could not satisfy dependencies', 'Permission denied'):
            with self.subTest(detail=detail):
                result, calls = self.run_recovery(r'''
package_pacman() { echo "$*" >> "$MOUNT_DIR/calls"; echo "$detail" >&2; return 1; }
detail=$1
install_package_targets gdm
''', detail)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(len(calls), 1)
                self.assertIn(detail, result.stderr)

    def test_timeout_with_lingering_database_lock_stops(self):
        result, calls = self.run_recovery(r'''package_pacman() {
    echo "$*" >> "$MOUNT_DIR/calls"
    mkdir -p "$MOUNT_DIR/var/lib/pacman"
    touch "$MOUNT_DIR/var/lib/pacman/db.lck"
    return 124
}
timeout() { echo unexpected-recovery >> "$MOUNT_DIR/calls"; }
install_package_targets grub
status=$?
[[ -f "$MOUNT_DIR/var/lib/pacman/db.lck" ]] || exit 98
exit "$status"
''')
        self.assertEqual(result.returncode, 124)
        self.assertEqual(len(calls), 1)
        self.assertIn('lock remains', result.stderr)

    def test_install_phase_failure_does_not_replay_transaction(self):
        result, calls = self.run_recovery(r'''
package_pacman() {
    echo "$*" >> "$MOUNT_DIR/calls"
    if [[ "$*" == *--downloadonly* ]]; then return 0; fi
    echo 'failed to connect'; return 124
}
install_package_targets grub
''')
        self.assertEqual(result.returncode, 124)
        self.assertEqual(len(calls), 2)

    def test_boot_artifact_is_repaired_and_rechecked(self):
        for repaired in ('yes', 'no'):
            with self.subTest(repaired=repaired):
                result, calls = self.run_recovery(r'''
install_package_targets() {
    echo "$*" >> "$MOUNT_DIR/calls"
    if [[ "$repaired" == yes ]]; then mkdir -p "$MOUNT_DIR/boot"; echo kernel > "$MOUNT_DIR/boot/vmlinuz-linux"; fi
}
repaired=$1
recover_boot_artifact /boot/vmlinuz-linux linux
''', repaired)
                self.assertEqual(result.returncode, 0 if repaired == 'yes' else 1)
                self.assertEqual(calls, ['--repair linux'])

    def test_service_unit_repair_then_enable_and_verify(self):
        result, calls = self.run_recovery(r'''
install_package_targets() {
    echo "$*" >> "$MOUNT_DIR/calls"
    mkdir -p "$MOUNT_DIR/usr/lib/systemd/system"
    touch "$MOUNT_DIR/usr/lib/systemd/system/NetworkManager.service"
}
systemctl() { shift; echo "$*" >> "$MOUNT_DIR/calls"; }
enable_target_service networkmanager NetworkManager.service
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ['--repair networkmanager', 'enable NetworkManager.service',
                                 'is-enabled --quiet NetworkManager.service'])

    def test_grub_fallback_copies_and_verifies_named_loader(self):
        result, calls = self.run_recovery(r'''
verify_efi_mount() { echo verify >> "$MOUNT_DIR/calls"; }
target_timed() {
    echo "$*" >> "$MOUNT_DIR/calls"
    if [[ "$*" == *--removable* ]]; then return 0; fi
    mkdir -p "$MOUNT_DIR/boot/efi/EFI/BlackArch"
    printf 'mock loader' > "$MOUNT_DIR/boot/efi/EFI/BlackArch/grubx64.efi"
}
install_efi_loader && [[ $(cat "$MOUNT_DIR/boot/efi/EFI/BOOT/BOOTX64.EFI") == 'mock loader' ]]
''')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(calls), 3)
        self.assertIn('--removable', calls[0])
        self.assertEqual(calls[1], 'verify')
        self.assertNotIn('--removable', calls[2])
        self.assertTrue(all('--no-nvram' in calls[i] for i in (0, 2)))

    def test_grub_unclassified_command_error_stops(self):
        result, calls = self.run_recovery(r'''
verify_efi_mount() { echo should-not-run >> "$MOUNT_DIR/calls"; }
target_timed() { echo "$*" >> "$MOUNT_DIR/calls"; echo 'Permission denied' >&2; return 1; }
install_efi_loader
''')
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(calls), 1)
        self.assertIn('Permission denied', result.stderr)


if __name__ == '__main__':
    unittest.main()
