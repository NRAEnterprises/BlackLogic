"""Read-only Linux storage guard used by BlackLogic before target writes."""
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys


class Unsafe(RuntimeError):
    pass


def unescape(value):
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), value)


class Linux:
    sys = Path('/sys/class/block')

    def run(self, *args):
        return subprocess.check_output(args, text=True, stderr=subprocess.PIPE,
                                       timeout=20, env={**os.environ, 'LC_ALL': 'C'})

    def devices(self):
        return json.loads(self.run('lsblk', '--json', '--list', '-o', 'KNAME,TYPE,MAJ:MIN,RO'))['blockdevices']

    def mounts(self):
        result = {}
        for line in Path('/proc/self/mountinfo').read_text().splitlines():
            before, after = line.split(' - ', 1)
            fields, fs = before.split(), after.split()
            target = unescape(fields[4])
            # Stacked mounts are ambiguous; never guess by mountinfo order.
            if target in result:
                result[target] = None
            else:
                result[target] = (fields[2], fs[0], unescape(fs[1]), fs[2])
        return result

    def cmdline(self):
        return Path('/proc/cmdline').read_text()

    def device_id(self, path):
        info = os.stat(path)
        if not stat.S_ISBLK(info.st_mode):
            raise Unsafe(f'{path}: not a block device')
        return f'{os.major(info.st_rdev)}:{os.minor(info.st_rdev)}'

    def links(self, name, directory):
        # A device may have no such directory (e.g. a partition has no
        # 'slaves'). That is normal and means zero entries, not a failure.
        try:
            return tuple(p.name for p in (self.sys / name / directory).iterdir())
        except OSError:
            return ()

    def partition_parent(self, name):
        node = self.sys / name
        if not (node / 'partition').is_file():
            raise Unsafe(f'{name}: missing partition ancestry')
        return node.resolve(strict=True).parent.name

    def loop_file(self, name):
        return (self.sys / name / 'loop/backing_file').read_text().rstrip('\n')

    def diskseq(self, name):
        return (self.sys / name / 'diskseq').read_text().strip()

    def hardware_disk(self, name):
        location = (self.sys / name).resolve(strict=True)
        return not str(location).startswith('/sys/devices/virtual/')

    def is_block(self, path):
        return stat.S_ISBLK(os.stat(path).st_mode)

    def canonical(self, path):
        return os.path.realpath(path)

    def exists(self, path):
        return os.path.exists(path)

    def btrfs_members(self, source):
        # For a known mounted filesystem the mountpoint identifies the exact FS.
        data = self.run('btrfs', 'filesystem', 'show', '--raw', source)
        counts = re.findall(r'\bTotal devices (\d+)\b', data)
        members = re.findall(r'^\s*devid\s+\d+.*?\s+path (.+)$', data, re.M)
        if len(counts) != 1 or len(members) != int(counts[0]) or not members:
            raise Unsafe(f'{source}: incomplete Btrfs membership')
        return [self.device_id(p) for p in members]

    def filesystem(self, dev):
        result = subprocess.run(['blkid', '-p', '-s', 'TYPE', '-o', 'value', '--', dev],
                                capture_output=True, text=True, timeout=20)
        if result.returncode == 0:
            return result.stdout.strip()
        if result.returncode == 2:
            return ''
        raise Unsafe(f'{dev}: ambiguous or unreadable filesystem signature')

    def swaps(self):
        return [unescape(line.split()[0]) for line in Path('/proc/swaps').read_text().splitlines()[1:]]


class Inventory:
    def __init__(self, system):
        self.sys = system
        rows = system.devices()
        self.devices = {row['kname']: row for row in rows}
        self.by_id = {row['maj:min']: row['kname'] for row in rows}
        if not rows or len(self.by_id) != len(rows) or len(self.devices) != len(rows):
            raise Unsafe('missing or ambiguous block inventory')
        self.mounts = system.mounts()
        if '/' not in self.mounts:
            raise Unsafe('running root mount was not found')
        self.protected = self.mount_disks('/')
        arch_media = {'/run/archiso/bootmnt', '/run/archiso/img_dev'} & self.mounts.keys()
        archiso = any(p.startswith('/run/archiso/') for p in self.mounts) or re.search(
            r'(?:^|\s)(?:archiso\w*|copytoram)(?:=|\s|$)', system.cmdline())
        media_disks = set()
        for path in arch_media:
            media_disks |= self.mount_disks(path)
        if archiso and not media_disks:
            raise Unsafe('Arch live boot medium is not mounted or has no provable local backing disk')
        self.protected |= media_disks
        for path in ('/boot', '/efi', '/boot/efi', '/usr', '/etc', '/var'):
            if path in self.mounts:
                self.protected |= self.mount_disks(path)
        if not self.protected:
            raise Unsafe('no physical backing disk could be proven for the running OS')

    def disk_parents(self, name, trail=frozenset()):
        key = ('block', name)
        if key in trail or name not in self.devices:
            raise Unsafe(f'{name}: unresolved or cyclic block ancestry')
        trail = trail | {key}
        kind = self.devices[name]['type']
        slaves = self.sys.links(name, 'slaves')
        if slaves:
            return self.parents(slaves, trail)
        if kind == 'part':
            return self.disk_parents(self.sys.partition_parent(name), trail)
        if kind in ('disk', 'rom') and self.sys.hardware_disk(name):
            return {name}
        if kind == 'loop':
            path = self.sys.loop_file(name)
            if not os.path.isabs(path) or path.endswith(' (deleted)') or not self.sys.exists(path):
                raise Unsafe(f'{name}: loop backing file cannot be resolved')
            return self.path_disks(path, trail)
        raise Unsafe(f'{name}: unsupported or incomplete block ancestry ({kind})')

    def parents(self, names, trail=frozenset()):
        return set().union(*(self.disk_parents(name, trail) for name in names))

    def names_for_ids(self, ids):
        try:
            return [self.by_id[i] for i in ids]
        except KeyError as exc:
            raise Unsafe(f'block identity {exc} disappeared or is not visible') from exc

    def path_disks(self, path, trail=frozenset()):
        path = self.sys.canonical(path)
        mounts = [m for m in self.mounts if m == '/' or path == m or path.startswith(m + '/')]
        return self.mount_disks(max(mounts, key=len), trail)

    def mount_disks(self, mount, trail=frozenset()):
        key = ('mount', mount)
        if key in trail or self.mounts[mount] is None:
            raise Unsafe(f'{mount}: stacked or cyclic mount ancestry')
        trail = trail | {key}
        kind_id, fs, source, options = self.mounts[mount]
        if fs == 'overlay':
            layers = []
            lower = False
            for opt in options.split(','):
                key, _, value = opt.partition('=')
                if key == 'lowerdir':
                    lower = bool(value)
                    layers.extend(unescape(item) for item in value.split(':'))
                elif key in ('upperdir', 'workdir'):
                    layers.append(unescape(value))
                elif key.startswith(('lowerdir', 'upperdir', 'workdir')):
                    raise Unsafe(f'{mount}: unknown overlay option {key}')
            if not lower or not all(os.path.isabs(layer) and self.sys.exists(layer) for layer in layers):
                raise Unsafe(f'{mount}: unresolved overlay paths')
            return set().union(*(self.path_disks(layer, trail) for layer in layers))
        if fs in ('tmpfs', 'ramfs', 'rootfs'):
            return set()
        if fs == 'btrfs':
            return self.parents(self.names_for_ids(self.sys.btrfs_members(mount)), trail)
        if kind_id in self.by_id:
            return self.disk_parents(self.by_id[kind_id], trail)
        if source.startswith('/dev/'):
            return self.parents(self.names_for_ids([self.sys.device_id(source)]), trail)
        raise Unsafe(f'{mount}: unsupported backing filesystem {fs}')

    def identity(self, name):
        seq = self.sys.diskseq(name)
        if not seq.isdecimal() or int(seq) < 1:
            raise Unsafe(f'{name}: missing disk sequence identity')
        return f"{self.devices[name]['maj:min']}:{seq}"

    def bounds(self, disks, snapshot):
        if not disks:
            raise Unsafe('target has no provable physical backing disk')
        for disk in sorted(disks):
            node = self.devices[disk]
            if disk in self.protected or node['type'] != 'disk' or node['ro'] not in (False, '0', 0):
                raise Unsafe(f'{disk}: protected boot media or read-only/non-disk backing device')
            if snapshot is not None and snapshot.get(disk) != self.identity(disk):
                raise Unsafe(f'{disk}: absent from initial inventory or device identity changed')

    def snapshot(self):
        result = {}
        for name, node in self.devices.items():
            if node['type'] == 'disk' and name not in self.protected and node['ro'] in (False, '0', 0) and self.sys.hardware_disk(name):
                result[name] = self.identity(name)
        return result

    def require(self, paths, snapshot, mode):
        for path in paths:
            name, = self.names_for_ids([self.sys.device_id(path)])
            node = self.devices[name]
            if node['ro'] not in (False, '0', 0):
                raise Unsafe(f'{path}: read-only device')
            disks = self.disk_parents(name)
            self.bounds(disks, snapshot)
            if mode == 'filesystem' and self.sys.filesystem(path) == 'btrfs':
                self.bounds(self.parents(self.names_for_ids(self.sys.btrfs_members(path))), snapshot)
            if mode == 'idle':
                if node['type'] != 'disk':
                    raise Unsafe(f'{path}: whole disk required')
                self.require_idle(name, reject_lvm=True)
            if mode == 'partition':
                if node['type'] != 'part':
                    raise Unsafe(f'{path}: physical partition required')
                self.require_idle(name)

    def require_idle(self, name, reject_lvm=False):
        nodes = {name} | {p for p, row in self.devices.items()
                          if row['type'] == 'part' and self.sys.partition_parent(p) == name}
        device_ids = {self.devices[n]['maj:min'] for n in nodes}
        for n in nodes:
            if self.sys.links(n, 'holders'):
                raise Unsafe(f'{n}: active block holder')
            if reject_lvm and self.sys.filesystem('/dev/' + n) == 'LVM2_member':
                raise Unsafe(f'{n}: existing LVM physical volume; not a raw-disk candidate')
        for target, entry in self.mounts.items():
            if entry is None:
                raise Unsafe(f'{target}: ambiguous stacked mount while checking idle devices')
            ident, fs, source, _ = entry
            if (ident in device_ids or
                    fs == 'btrfs' and device_ids.intersection(self.sys.btrfs_members(target)) or
                    ident not in self.by_id and source.startswith('/dev/') and self.sys.device_id(source) in device_ids):
                raise Unsafe(f'{name}: disk/partition is mounted at {target}')
        for swap in self.sys.swaps():
            if self.sys.is_block(swap):
                busy = self.sys.device_id(swap) in device_ids
            else:
                busy = bool(self.disk_parents(name) & self.path_disks(swap))
            if busy:
                raise Unsafe(f'{name}: active swap')

    def require_tree(self, path, snapshot):
        if self.sys.canonical(path) != path:
            raise Unsafe(f'{path}: target mount path is not canonical')
        allowed_pseudo = {'dev': {'devtmpfs', 'tmpfs'}, 'proc': {'proc'},
                          'sys': {'sysfs'}, 'run': {'tmpfs'}}
        allowed_storage = {'', 'boot', 'boot/efi'}
        host_write_paths = {'etc', 'etc/fstab', 'etc/pacman.d', 'etc/pacman.d/mirrorlist',
                            'etc/pacman.conf.clean', 'root', 'root/black_aftermath.sh'}
        for relative in (allowed_storage - {''}) | allowed_pseudo.keys() | host_write_paths:
            child = f'{path}/{relative}'
            if self.sys.canonical(child) != child:
                raise Unsafe(f'{child}: target subdirectory resolves elsewhere')
        for target in self.mounts:
            if target != path and not target.startswith(path + '/'):
                continue
            relative = target[len(path):].lstrip('/')
            entry = self.mounts[target]
            if entry is None:
                raise Unsafe(f'{target}: ambiguous stacked mount')
            if entry[1] in allowed_pseudo.get(relative, set()):
                continue
            if relative not in allowed_storage:
                raise Unsafe(f'{target}: unexpected mount within target tree')
            self.bounds(self.mount_disks(target), snapshot)


def main(argv):
    command, *paths = argv
    inventory = Inventory(Linux())
    state = os.environ.get('BL_STORAGE_SNAPSHOT')
    snapshot = None if state is None else json.loads(state)
    if command == 'snapshot':
        print(json.dumps(inventory.snapshot(), sort_keys=True))
    elif command == 'candidates':
        for name in inventory.snapshot():
            try:
                inventory.require(['/dev/' + name], snapshot, 'idle')
            except Unsafe:
                continue
            print(name)
    elif command == 'tree' and len(paths) == 1:
        inventory.require_tree(paths[0], snapshot)
    elif command in ('device', 'filesystem', 'idle', 'partition') and paths:
        inventory.require(paths, snapshot, command)
    else:
        raise Unsafe('invalid guard invocation')


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except (Unsafe, OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError) as exc:
        sys.exit(f'Storage guard: {exc}')
