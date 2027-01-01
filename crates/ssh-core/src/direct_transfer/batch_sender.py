# Appended to the fixed probe helpers. One bounded tar stream carries several
# explicitly listed regular files between the two servers over a single pinned
# SSH connection. Only public endpoint/path metadata enters argv; file bytes go
# directly between the servers, never via Flutter/FRB. Per-file progress and a
# bounded final status line return on stdout.
import selectors
import tarfile
import threading
import time

MAX_FILES = 64
IDLE_SECONDS = 60
PROGRESS_BYTES = 1 << 18
PROGRESS_SECONDS = 0.2


class Deadline:
    # Bounded blocking writes to the SSH stdin pipe; a stalled receiver ends
    # the batch instead of leaving an unbounded process owner on this server.
    def __init__(self, fd, output=None):
        self.fd = fd
        self.events = selectors.DefaultSelector()
        os.set_blocking(fd, False)
        self.output = output

    def write(self, data):
        until = time.monotonic() + IDLE_SECONDS
        data = memoryview(data)
        while data:
            try:
                written = os.write(self.fd, data)
            except BlockingIOError:
                remaining = until - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError('stalled')
                self.events.register(self.fd, selectors.EVENT_WRITE)
                try:
                    if not self.events.select(remaining):
                        raise TimeoutError('stalled')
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


def transfer(request):
    if set(request) != {'endpoint', 'entries', 'receiver'} or not isinstance(request.get('entries'), list):
        return 'unsupported', []
    entries = request['entries']
    if not 1 <= len(entries) <= MAX_FILES:
        return 'unsupported', []
    refused = ['failed'] * len(entries)
    for item in entries:
        source, staged, size = item.get('source'), item.get('staged'), item.get('bytes')
        if (set(item) != {'source', 'staged', 'bytes', 'nonce'}
                or not isinstance(source, str) or not source.startswith('/') or '\0' in source
                or len(source) > 16384 or not isinstance(staged, str) or len(staged) > 16384
                or not staged.startswith('/') or '\0' in staged or type(size) is not int or size < 0
                or not isinstance(item['nonce'], str)
                or os.path.realpath(os.path.dirname(source)) != os.path.dirname(source)):
            return 'unsupported', refused
    socket = os.environ.get('SSH_AUTH_SOCK', '')
    try:
        if not socket or not stat.S_ISSOCK(os.stat(socket).st_mode):
            return 'unsupported', refused
    except OSError:
        return 'unsupported', refused
    ssh = shutil.which('ssh', path=os.defpath)
    python = shutil.which('python3', path=os.defpath)
    if not ssh or not python:
        return 'unsupported', refused
    endpoint = request['endpoint']
    environment = authentication_environment(socket, python)
    # Open and verify every source before any byte leaves this server. A source
    # that changed since the plan is never read and is reported as failed.
    opened = []
    statuses = list(refused)
    for index, item in enumerate(entries):
        try:
            fd = os.open(item['source'], os.O_RDONLY | os.O_NOFOLLOW)
        except OSError:
            continue
        try:
            attrs = os.fstat(fd)
            if not stat.S_ISREG(attrs.st_mode) or attrs.st_size != item['bytes']:
                os.close(fd)
                continue
        except OSError:
            os.close(fd)
            continue
        opened.append((index, fd))
        statuses[index] = 'unconfirmed'
    if not opened:
        return 'failed', statuses
    names = {str(index): (index, item) for index, item in enumerate(entries)}
    receiver_request = base64.b64encode(json.dumps({'entries': [
        {'name': str(index), 'staged': entries[index]['staged'], 'bytes': entries[index]['bytes'],
         'nonce': entries[index]['nonce']} for index, _ in opened]}).encode()).decode()
    receiver = ' '.join(shlex.quote(a) for a in ['/usr/bin/python3', '-I', '-S', '-c', request['receiver'],
                                                receiver_request, '--server'])
    argv = ssh_arguments(endpoint, ssh, python)
    argv[-1] = receiver
    process = None
    confirmed = set()
    sent = set()
    # Only descriptors this process still owns are closed at the end; a number
    # already released by its file object may have been reused meanwhile.
    unconsumed = [fd for _, fd in opened]
    previous_handlers = {}
    try:
        process = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                   env=environment, start_new_session=True, close_fds=True)

        def stop_group(signum, frame):
            if process.returncode is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                finally:
                    process.wait()
            raise SystemExit(1)
        previous_handlers = {sig: signal.signal(sig, stop_group) for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)}
        # Forward only the receiver's fixed per-file acknowledgement lines,
        # augmented with the file's size, as bounded progress to the client.
        def pump():
            try:
                for line in process.stdout:
                    line = line.strip()
                    if not line.startswith(b'HSPTERM-B '):
                        continue
                    try:
                        name = line[10:].decode('ascii')
                    except UnicodeDecodeError:
                        continue
                    if name in names and name not in confirmed:
                        confirmed.add(name)
                        sys.stdout.write('HSPTERM-B ' + name + ' ' + str(names[name][1]['bytes']) + '\n')
                        sys.stdout.flush()
            except (OSError, ValueError):
                pass
        reader = threading.Thread(target=pump, daemon=True)
        reader.start()
        current = [None, 0, time.monotonic()]

        def progress(written):
            # Byte progress of the entry currently being streamed.
            if current[0] is None:
                return
            current[1] += written
            now = time.monotonic()
            if current[1] >= PROGRESS_BYTES or now - current[2] >= PROGRESS_SECONDS:
                sys.stdout.write('HSPTERM-C ' + current[0] + ' ' + str(current[1]) + '\n')
                sys.stdout.flush()
                current[1] = 0
                current[2] = now
        pipe = Deadline(process.stdin.fileno(), progress)
        archive = tarfile.open(fileobj=pipe, mode='w|', format=tarfile.GNU_FORMAT, bufsize=1 << 20)
        for index, fd in opened:
            current[0] = str(index)
            current[1] = 0
            current[2] = time.monotonic()
            sent.add(str(index))
            info = tarfile.TarInfo(str(index))
            info.size = entries[index]['bytes']
            info.mode = 0o600
            info.mtime = 0
            info.type = tarfile.REGTYPE
            with os.fdopen(fd, 'rb') as body:
                # The file object owns this descriptor once returned.
                unconsumed.remove(fd)
                archive.addfile(info, body)
        archive.close()
        pipe.close()
        process.stdin.close()
    except (OSError, ValueError, TypeError, KeyError, EOFError, tarfile.TarError, TimeoutError):
        statuses = ['unconfirmed' if name in sent else 'failed' for name in [str(i) for i in range(len(entries))]]
    finally:
        for sig, handler in previous_handlers.items():
            signal.signal(sig, handler)
        if process is not None:
            # Only a live unreaped child is ours to signal; a recycled numeric
            # PID is not.
            if process.returncode is None:
                try:
                    process.stdin.close()
                except OSError:
                    pass
                try:
                    process.wait(timeout=IDLE_SECONDS)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    finally:
                        process.wait()
        for fd in unconsumed:
            try:
                os.close(fd)
            except OSError:
                pass
    for index, _ in opened:
        name = str(index)
        if name in confirmed:
            statuses[index] = 'copied'
    complete = all(status == 'copied' for status in statuses)
    return ('copied' if complete else 'unconfirmed'), statuses


def main():
    status, files = 'unsupported', []
    try:
        if len(sys.argv) == 2 and len(sys.argv[1]) <= 100000:
            status, files = transfer(json.loads(base64.b64decode(sys.argv[1], validate=True)))
    except (OSError, ValueError, TypeError, KeyError, EOFError, TimeoutError, tarfile.TarError):
        status, files = 'unconfirmed', []
    print(json.dumps({'version': 1, 'status': status, 'files': [{'status': entry} for entry in files]},
                     separators=(',', ':')))


if __name__ == '__main__':
    main()
