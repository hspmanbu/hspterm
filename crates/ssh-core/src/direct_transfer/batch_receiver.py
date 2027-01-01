# Appended after receipt.py. One bounded tar stream fills several pre-created
# private staging markers. Every member is claimed, truncated, written and
# completed with the same authenticated receipt as the single-file receiver;
# unknown, duplicate, non-regular or wrongly sized members stop the stream
# before any later member is claimed.
import base64
import tarfile
import sys
import selectors
import time

MAX_MEMBERS = 64
IDLE_SECONDS = 60


class Deadline:
    # Bounded blocking reads/writes on a raw pipe; a stalled peer ends the
    # batch instead of leaving an unbounded stream owner on either server.
    def __init__(self, fd, output):
        self.fd = fd
        self.output = output
        os.set_blocking(fd, False)
        self.events = selectors.DefaultSelector()

    def wait(self):
        remaining = self.until - time.monotonic()
        if remaining <= 0 or not self.events.select(remaining):
            raise TimeoutError('stalled')
        self.until = time.monotonic() + IDLE_SECONDS

    def read(self, count):
        self.until = time.monotonic() + IDLE_SECONDS
        while True:
            try:
                return os.read(self.fd, count)
            except BlockingIOError:
                self.events.register(self.fd, selectors.EVENT_READ)
                try:
                    self.wait()
                finally:
                    self.events.unregister(self.fd)

    def write(self, data):
        self.until = time.monotonic() + IDLE_SECONDS
        data = memoryview(data)
        while data:
            try:
                written = os.write(self.fd, data)
            except BlockingIOError:
                self.events.register(self.fd, selectors.EVENT_WRITE)
                try:
                    self.wait()
                finally:
                    self.events.unregister(self.fd)
                continue
            if self.output is not None:
                self.output(written)
            data = data[written:]

    def flush(self):
        pass

    def close(self):
        self.events.close()


def entry(item):
    if set(item) != {'name', 'staged', 'bytes', 'nonce'}:
        return None
    name, path, size = item['name'], item['staged'], item['bytes']
    if (not isinstance(name, str) or not 1 <= len(name) <= 64
            or any(not ('0' <= c <= '9') for c in name)
            or not isinstance(path, str) or not path.startswith('/') or '\0' in path or len(path) > 16384
            or not os.path.basename(path).startswith('.hspterm-copy-') or not path.endswith('.part')
            or os.path.realpath(os.path.dirname(path)) != os.path.dirname(path)
            or type(size) is not int or size < 0 or not isinstance(item['nonce'], str)):
        return None
    nonce = base64.b64decode(item['nonce'], validate=True)
    if len(nonce) != 32:
        return None
    return path, size, nonce


def write_member(stream, member, path, size, nonce):
    fd = parent_fd = None
    try:
        parent_fd = os.open(os.path.dirname(path), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        fd = os.open(os.path.basename(path), os.O_RDWR | os.O_NOFOLLOW, dir_fd=parent_fd)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        attrs = os.fstat(fd)
        if not stat.S_ISREG(attrs.st_mode) or stat.S_IMODE(attrs.st_mode) != 0o600:
            return 1
        record = read_record(fd)
        # Only the untouched 32-byte marker of this exact attempt is claimed;
        # an earlier claim, receipt or any other content is never adopted.
        if record is not None or attrs.st_size != 32 or not hmac.compare_digest(os.read(fd, 33), nonce):
            return 1
        # The writer is this process group itself: a receipt left by a killed
        # stream is only resumable once that group is gone.
        record = {'version': 1, 'tag': '', 'device': attrs.st_dev,
                  'inode': attrs.st_ino, 'size': size, 'attempt': 1, 'pgid': os.getpgrp(), 'state': 'writing'}
        write_record(fd, record, nonce, initial=True)
        os.ftruncate(fd, 0)
        os.lseek(fd, 0, os.SEEK_SET)
        source = stream.extractfile(member)
        remaining = size
        while remaining > 0:
            chunk = source.read(min(1 << 20, remaining))
            if not chunk:
                return 1
            chunk = memoryview(chunk)
            while chunk:
                written = os.write(fd, chunk)
                if written <= 0:
                    return 1
                chunk = chunk[written:]
                remaining -= written
        attrs = os.fstat(fd)
        current = os.stat(os.path.basename(path), dir_fd=parent_fd, follow_symlinks=False)
        if (attrs.st_size != size or (current.st_dev, current.st_ino) != (record['device'], record['inode'])
                or not stat.S_ISREG(current.st_mode) or stat.S_IMODE(current.st_mode) != 0o600):
            return 1
        os.fsync(fd)
        record['state'] = 'complete'
        write_record(fd, record, nonce)
        return 0
    except (OSError, ValueError, TypeError, KeyError, EOFError, tarfile.TarError):
        return 1
    finally:
        if fd is not None:
            os.close(fd)
        if parent_fd is not None:
            os.close(parent_fd)


def main():
    entries = {}
    pipe = None
    try:
        if len(sys.argv) < 3 or sys.argv[2] != '--server' or '--sender' in sys.argv[2:] or '--daemon' in sys.argv[2:]:
            return 1
        request = json.loads(base64.b64decode(sys.argv[1], validate=True))
        if set(request) != {'entries'} or not isinstance(request['entries'], list) or not 1 <= len(request['entries']) <= MAX_MEMBERS:
            return 1
        for item in request['entries']:
            checked = entry(item)
            if checked is None or item['name'] in entries:
                return 1
            entries[item['name']] = checked
        pipe = Deadline(sys.stdin.fileno(), None)
        stream = tarfile.open(fileobj=pipe, mode='r|', bufsize=1 << 20)
        done = set()
        for member in stream:
            if member.name not in entries or member.name in done or not member.isreg():
                return 1
            path, size, nonce = entries[member.name]
            if member.size != size or write_member(stream, member, path, size, nonce) != 0:
                return 1
            done.add(member.name)
            # One fixed progress line per acknowledged file; no path or content.
            sys.stdout.write('HSPTERM-B ' + member.name + '\n')
            sys.stdout.flush()
        return 0
    except (OSError, ValueError, TypeError, KeyError, EOFError, tarfile.TarError, TimeoutError):
        return 1
    finally:
        if pipe is not None:
            pipe.close()


if __name__ == '__main__':
    sys.exit(main())
