"""Run a temporary formatter copy with *all* block tools replaced by inert shell functions.

No real block devices are read or written. The fake guard only reports fixture disks.
"""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]

MOCKS = r'''
bl_storage_init() { :; }
bl_state_path() { printf '%s/state\n' "$BLACKLOGIC_RUN_DIR"; }
bl_storage_die() { echo "guard failure: $*" >&2; exit 20; }
bl_storage() { [[ "$1" == candidates ]] && printf '%s\n' $MOCK_DISKS; }
bl_require() { :; }
bl_require_vg() { :; }
ensure_tools() { :; }
require_root() { :; }
flock() { :; }
sleep() { :; }
udevadm() { :; }
partprobe() { :; }
smartctl() { printf 'PASSED\n'; }
blockdev() {
    if [[ "$1" == --getsize64 ]]; then
        if [[ "${2##*/}" == "$MOCK_SMALL" ]]; then printf '%s\n' "$MOCK_SMALL_BYTES"; else printf '%s\n' "$MOCK_SIZE_BYTES"; fi
    fi
}
lsblk() {
    case " $* " in
        *' TRAN '*) [[ "$*" == *nvme* ]] && echo nvme || echo sata ;;
        *' ROTA '*) [[ "$*" == *nvme* ]] && echo 0 || echo 1 ;;
        *' SERIAL '*) echo fixture ;;
        *' SIZE '*) echo "$MOCK_SIZE_BYTES" ;;
    esac
}
blkid() { [[ "$*" == *'/dev/black_pool/blacklogic'* ]] && echo btrfs && return 0; return 2; }
vgs() { return 0; }
lvs() { return 0; }
pvs() { :; }
vgchange() { :; }
lvextend() { :; }
lvchange() { :; }
vgextend() { echo "vgextend $*" >> "$MOCK_LOG"; [[ " $* " != *" $MOCK_FAIL_PV "* ]]; }
vgcreate() { echo "vgcreate $*" >> "$MOCK_LOG"; }
pvcreate() { echo "pvcreate $*" >> "$MOCK_LOG"; }
pvchange() { :; }
pvresize() { :; }
mkfs.btrfs() { echo "mkfs.btrfs $*" >> "$MOCK_LOG"; }
mkfs.fat() { echo "mkfs.fat $*" >> "$MOCK_LOG"; }
mkswap() { echo "mkswap $*" >> "$MOCK_LOG"; }
wipefs() { echo "wipefs $*" >> "$MOCK_LOG"; }
parted() { echo "parted $*" >> "$MOCK_LOG"; [[ " $* " != *" $MOCK_FAIL_DISK "* ]]; }
mount() { echo "ERROR fake mount $*" >> "$MOCK_LOG"; return 99; }
umount() { echo "ERROR fake umount $*" >> "$MOCK_LOG"; return 99; }
btrfs() { echo "ERROR fake btrfs $*" >> "$MOCK_LOG"; return 99; }
'''


class DiskPreflightTests(unittest.TestCase):
    def run_formatter(self, disks, input_text, small='', small_bytes=0,
                      size=100*1024**3, fail_disk='NEVER', fail_pv='NEVER'):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            source = (ROOT / 'blacklogic-02-format.sh').read_text()
            source = source.replace('read -r -t 300 -a INPUT_SEL < /dev/tty',
                                    'read -r -t 300 -a INPUT_SEL <&0')
            # A tty is unavailable in the harness. Only change prompt input redirection.
            source = source.replace('< /dev/tty', '<&0')
            source = source.replace('LOG_FILE="/var/log/blacklogic-format.log"', f'LOG_FILE="{tmp}/format.log"')
            source = source.replace('LOCK_FILE="/run/lock/blacklogic-format.lock"', f'LOCK_FILE="{tmp}/format.lock"')
            source = source.replace('echo "=== Stage 2: Drive Formatting ==="',
                                    'wait_for_partition() { return 0; }\n' +
                                    'detect_firmware() { :; }\n' +
                                    'echo "=== Stage 2: Drive Formatting ==="')
            # Source only the mocks; no real utility can fall through for a disk operation.
            (path/'blacklogic-ensure-tools.sh').write_text(MOCKS)
            (path/'blacklogic-storage.sh').write_text(':\n')
            (path/'stage.sh').write_text(source)
            log = path/'operations'
            env = dict(os.environ, BLACKLOGIC_RUN_DIR=tmp, MOCK_LOG=str(log),
                       MOCK_DISKS=' '.join(disks), MOCK_SMALL=small,
                       MOCK_SMALL_BYTES=str(small_bytes), MOCK_SIZE_BYTES=str(size),
                       MOCK_FAIL_DISK=fail_disk, MOCK_FAIL_PV=fail_pv)
            proc = subprocess.run(['bash', str(path/'stage.sh')], input=input_text, text=True,
                                  capture_output=True, timeout=10, env=env)
            state = path/'state'
            self.last_state = state.read_text() if state.exists() else ''
            return proc, log.read_text().splitlines() if log.exists() else []

    def test_undersized_second_selected_disk_fails_before_all_writes(self):
        result, calls = self.run_formatter(['nvme0n1', 'sdb'], 'all\nERASE\n',
                                           small='sdb', small_bytes=10*1024**3)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(calls, [], result.stdout)
        self.assertIn('sdb', result.stdout + result.stderr)

    def test_hdd_only_receives_boot_and_efi(self):
        result, calls = self.run_formatter(['sda'], '1\nERASE\n')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(any('mkpart black_boot' in call for call in calls), calls)
        self.assertTrue(any('mkpart black_EFI' in call for call in calls), calls)
        self.assertTrue(any('mkpart black_pool' in call for call in calls), calls)
        self.assertIn('EFI_PART=/dev/sda2\n', self.last_state)
        self.assertIn('BOOT_PART=/dev/sda1\n', self.last_state)

    def test_second_disk_failure_stops_and_does_not_report_success(self):
        result, calls = self.run_formatter(['nvme0n1', 'sdb'], 'all\nERASE\n', fail_disk='/dev/sdb')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotIn('Format complete.', result.stdout)
        self.assertIn('/dev/sdb', result.stdout + result.stderr)
        self.assertIn('may be partially modified', result.stderr)
        self.assertTrue(any('wipefs' in call and 'nvme0n1' in call for call in calls), calls)

    def test_blank_invalid_or_cancel_never_selects_all(self):
        for answer in ('\n', 'bogus\n', 'none\n'):
            with self.subTest(answer=answer):
                result, calls = self.run_formatter(['sda', 'sdb'], answer)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertEqual(calls, [], result.stdout)

    def test_size_boundaries_for_hdd_boot_and_nvme(self):
        for name, minimum in [('sda', (5761 + 64*1024 + 1)*1024**2),
                              ('nvme0n1', (13953 + 64*1024 + 1)*1024**2)]:
            for delta in (-1, 0):
                with self.subTest(disk=name, delta=delta):
                    result, calls = self.run_formatter([name], '1\nERASE\n', size=minimum+delta)
                    if delta:
                        self.assertNotEqual(result.returncode, 0, result.stdout)
                        self.assertEqual(calls, [])
                    else:
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                        self.assertTrue(any('wipefs' in call for call in calls))

    def test_selection_cannot_touch_unselected_disk(self):
        result, calls = self.run_formatter(['sda', 'sdb'], '2\nERASE\n')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(any('/dev/sdb' in call for call in calls))
        self.assertFalse(any('/dev/sda' in call for call in calls), calls)

    def test_invalid_mixed_or_duplicate_choices_stop_before_writes(self):
        for selection in ('all 1', '1 1', '0', '3', '-1', '0001', '99999999999999999999'):
            with self.subTest(selection=selection):
                result, calls = self.run_formatter(['sda', 'sdb'], selection + '\nERASE\n')
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertEqual(calls, [])

    def test_hdd_only_uses_first_disk_as_boot_and_other_as_pool(self):
        result, calls = self.run_formatter(['sda', 'sdb'], 'all\nERASE\n')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(any('/dev/sda' in call and 'mkpart black_EFI' in call for call in calls))
        self.assertFalse(any('/dev/sdb' in call and 'mkpart black_EFI' in call for call in calls))
        self.assertTrue(any('/dev/sdb' in call and 'mkpart black_pool 1MiB' in call for call in calls))
        self.assertTrue(any('mkpart black_surgery 1537MiB 5761MiB' in call for call in calls))

    def test_failure_to_enroll_second_pv_is_fatal(self):
        result, calls = self.run_formatter(['nvme0n1', 'sdb'], 'all\nERASE\n',
                                           fail_pv='/dev/sdb1')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotIn('Format complete.', result.stdout)
        self.assertIn('may be partially modified', result.stderr)
        self.assertTrue(any('vgextend black_pool /dev/sdb1' in call for call in calls))

    def test_erase_confirmation_is_required(self):
        result, calls = self.run_formatter(['sda'], 'all\nno\n')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(calls, [])


if __name__ == '__main__':
    unittest.main()
