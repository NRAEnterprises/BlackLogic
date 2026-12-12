"""Mock Linux topology and run storage entry points with an inert rejecting guard."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('storage_guard', ROOT / 'blacklogic-storage.py')
storage = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(storage)


class Topology:
    def __init__(self):
        self.nodes = {}
        self.mount_table = {}
        self.block_aliases = {}
        self.filesystems = {}
        self.slaves = {}
        self.holders = {}
        self.parents = {}
        self.loops = {}
        self.sequences = {}
        self.btrfs = {}
        self.swap_nodes = []
        self.aliases = {}
        self.virtual = set()
        self.missing = set()
        self.kernel_args = ''

    def add(self, name, ident, kind='disk', read_only=False):
        self.nodes[name] = {'kname': name, 'maj:min': ident, 'type': kind, 'ro': read_only}
        self.block_aliases['/dev/' + name] = ident
        self.sequences[name] = '1'

    def mount(self, path, ident, fs, source=None, options=''):
        self.mount_table[path] = (ident, fs, source or fs, options)

    def devices(self): return list(self.nodes.values())
    def mounts(self): return self.mount_table
    def cmdline(self): return self.kernel_args
    def device_id(self, path): return self.block_aliases[path]
    def partition_parent(self, name): return self.parents[name]
    def loop_file(self, name): return self.loops[name]
    def diskseq(self, name): return self.sequences[name]
    def canonical(self, path): return self.aliases.get(path, path)
    def exists(self, path): return path not in self.missing
    def hardware_disk(self, name): return name not in self.virtual
    def is_block(self, path): return path in self.block_aliases
    def btrfs_members(self, path): return self.btrfs[path]
    def filesystem(self, path): return self.filesystems.get(path, '')
    def swaps(self): return self.swap_nodes
    def links(self, name, directory): return getattr(self, directory).get(name, ())


class StorageTests(unittest.TestCase):
    def direct_root(self):
        sys = Topology()
        sys.add('nvme0n1', '259:0')
        sys.add('nvme0n1p2', '259:2', 'part')
        sys.parents['nvme0n1p2'] = 'nvme0n1'
        sys.add('vda', '254:0')
        sys.mount('/', '259:2', 'ext4')
        return sys

    def test_target_by_alias_and_partition_share_protected_disk(self):
        sys = self.direct_root()
        sys.block_aliases['/dev/disk/by-id/live'] = '259:2'
        inventory = storage.Inventory(sys)
        self.assertEqual(inventory.snapshot(), {'vda': '254:0:1'})
        inventory.require(['/dev/vda'], inventory.snapshot(), 'idle')
        for dev in ('/dev/nvme0n1', '/dev/nvme0n1p2', '/dev/disk/by-id/live'):
            with self.subTest(dev=dev), self.assertRaisesRegex(storage.Unsafe, 'protected'):
                inventory.require([dev], inventory.snapshot(), 'device')

    def test_all_dm_raid_and_btrfs_members_are_protected(self):
        sys = self.direct_root()
        sys.add('sda', '8:0')
        sys.add('dm-0', '253:0', 'crypt')
        sys.add('md0', '9:0', 'raid1')
        sys.slaves['dm-0'] = ('md0',)
        sys.slaves['md0'] = ('nvme0n1p2', 'vda')
        sys.mount('/', '0:50', 'btrfs')
        sys.btrfs['/'] = ['253:0', '8:0']
        self.assertEqual(storage.Inventory(sys).protected, {'sda', 'nvme0n1', 'vda'})

    def archiso(self):
        sys = self.direct_root()
        sys.kernel_args = 'archisobasedir=arch archisolabel=LINUX'
        sys.add('loop0', '7:0', 'loop', True)
        sys.loops['loop0'] = '/run/archiso/bootmnt/arch/x86_64/airootfs.sfs'
        sys.mount('/run/archiso/bootmnt', '259:2', 'iso9660')
        sys.mount('/run/archiso/airootfs', '7:0', 'squashfs')
        sys.mount('/run/archiso/cowspace', '0:50', 'tmpfs')
        sys.mount('/', '0:51', 'overlay', options='lowerdir=/run/archiso/airootfs,upperdir=/run/archiso/cowspace/upper,workdir=/run/archiso/cowspace/work')
        return sys

    def test_archiso_overlay_loop_protects_boot_medium(self):
        sys = self.archiso()
        self.assertEqual(storage.Inventory(sys).protected, {'nvme0n1'})
        self.assertEqual(set(storage.Inventory(sys).snapshot()), {'vda'})

    def test_archiso_copy_to_ram_keeps_separately_mounted_boot_media_protected(self):
        sys = self.archiso()
        sys.loops['loop0'] = '/run/archiso/cowspace/copy.sfs'
        self.assertEqual(storage.Inventory(sys).protected, {'nvme0n1'})
        del sys.mount_table['/run/archiso/bootmnt']
        with self.assertRaisesRegex(storage.Unsafe, 'boot medium'):
            storage.Inventory(sys)

    def test_rejects_unresolvable_or_incomplete_mappings(self):
        for issue in ('loop', 'raid', 'network', 'stacked'):
            sys = self.archiso()
            if issue == 'loop':
                sys.missing.add(sys.loops['loop0'])
            elif issue == 'raid':
                sys.add('md0', '9:0', 'raid1')
                sys.mount('/', '9:0', 'ext4')
            elif issue == 'network':
                sys.mount('/', '0:52', 'nfs')
            else:
                sys.mount_table['/'] = None
            with self.subTest(issue=issue), self.assertRaises(storage.Unsafe):
                storage.Inventory(sys)

    def test_new_or_replaced_disk_is_never_eligible_midrun(self):
        sys = self.direct_root()
        snapshot = storage.Inventory(sys).snapshot()
        sys.sequences['vda'] = '2'
        sys.add('mmcblk0', '179:0')
        for dev in ('/dev/vda', '/dev/mmcblk0'):
            with self.subTest(dev=dev), self.assertRaisesRegex(storage.Unsafe, 'identity changed'):
                storage.Inventory(sys).require([dev], snapshot, 'idle')

    def test_read_only_and_virtual_disks_do_not_enter_snapshot(self):
        sys = self.direct_root()
        sys.add('zram0', '252:0')
        sys.virtual.add('zram0')
        sys.add('sda', '8:0', read_only=True)
        self.assertEqual(set(storage.Inventory(sys).snapshot()), {'vda'})

    def test_raw_wipes_reject_mounted_swap_held_and_inactive_lvm_devices(self):
        for reason in ('mounted', 'active swap', 'holder', 'physical volume'):
            sys = self.direct_root()
            sys.add('vda1', '254:1', 'part')
            sys.parents['vda1'] = 'vda'
            if reason == 'mounted':
                sys.mount('/media/data', '254:1', 'ext4')
            elif reason == 'active swap':
                sys.swap_nodes = ['/dev/vda1']
            elif reason == 'holder':
                sys.holders['vda1'] = ('dm-0',)
            else:
                sys.filesystems['/dev/vda1'] = 'LVM2_member'
            inventory = storage.Inventory(sys)
            with self.subTest(reason=reason), self.assertRaisesRegex(storage.Unsafe, reason):
                inventory.require(['/dev/vda'], inventory.snapshot(), 'idle')

    def test_mount_guard_checks_all_btrfs_members_even_for_different_primary_device(self):
        sys = self.direct_root()
        sys.filesystems['/dev/vda'] = 'btrfs'
        sys.btrfs['/dev/vda'] = ['254:0', '259:2']
        inventory = storage.Inventory(sys)
        with self.assertRaisesRegex(storage.Unsafe, 'protected'):
            inventory.require(['/dev/vda'], inventory.snapshot(), 'filesystem')

    def test_mount_tree_rejects_live_mounts_and_symlink_targets(self):
        sys = self.direct_root()
        sys.mount('/mnt/blackarch', '254:0', 'ext4')
        sys.mount('/mnt/blackarch/proc', '0:100', 'proc')
        inventory = storage.Inventory(sys)
        inventory.require_tree('/mnt/blackarch', inventory.snapshot())
        sys.mount('/mnt/blackarch/boot/efi', '259:2', 'vfat')
        with self.assertRaisesRegex(storage.Unsafe, 'protected'):
            inventory.require_tree('/mnt/blackarch', inventory.snapshot())
        del sys.mount_table['/mnt/blackarch/boot/efi']
        sys.aliases['/mnt/blackarch/boot'] = '/boot'
        with self.assertRaisesRegex(storage.Unsafe, 'resolves elsewhere'):
            inventory.require_tree('/mnt/blackarch', inventory.snapshot())

    def test_vg_query_guards_all_pvs_and_rejects_missing_members(self):
        script = r"""
source "$1"
pvs() { printf '%s\n' '/dev/vda1 | black_pool' "$fixture"; }
bl_storage() { printf '%s\n' "$@"; }
fixture=$2
bl_require_vg black_pool
"""
        for row, expected in [(' /dev/vdb1 | black_pool', 0), ('[unknown] | black_pool', 20)]:
            with self.subTest(row=row):
                result = subprocess.run(['bash', '-u', '-c', script, '--',
                                         str(ROOT / 'blacklogic-storage.sh'), row],
                                        text=True, capture_output=True, timeout=3)
                self.assertEqual(result.returncode, expected)
                if expected == 0:
                    self.assertEqual(result.stdout.splitlines(), ['device', '/dev/vda1', '/dev/vdb1'])
                else:
                    self.assertNotIn('/dev/vda1', result.stdout)

    def test_all_storage_entry_points_stop_before_tool_or_write_when_boot_unknown(self):
        writers = ('blacklogic.sh', 'blacklogic-02-format.sh', 'blacklogic-03-install.sh',
                   'blacklogic-04-aftermath.sh', 'blacklogic-pool-agent.sh',
                   'blacklogic-fix-drives.sh', 'blacklogic-fix-mount.sh', 'black_build.sh', 'black_surgery.sh')
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            (path / 'blacklogic-ensure-tools.sh').write_text(
                'require_root() { :; }; ensure_tools() { echo UNEXPECTED_TOOL_INSTALL; exit 97; }\n')
            (path / 'blacklogic-storage.sh').write_text(
                'bl_storage_init() { echo MOCK_UNKNOWN_BOOT >&2; exit 20; }\n')
            for name in writers:
                with self.subTest(entry=name):
                    entry = path / name
                    entry.write_text((ROOT / name).read_text())
                    proc = subprocess.run(['bash', str(entry)], capture_output=True, text=True, timeout=3)
                    self.assertEqual(proc.returncode, 20, proc.stdout + proc.stderr)
                    self.assertIn('MOCK_UNKNOWN_BOOT', proc.stderr)
                    self.assertNotIn('UNEXPECTED_TOOL_INSTALL', proc.stdout)


if __name__ == '__main__':
    unittest.main()
