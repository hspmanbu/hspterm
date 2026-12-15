import 'dart:async';
import 'dart:io';

/// Isolated real OpenSSH server: ephemeral port, disposable identity and no PAM.
class LocalSshd {
  LocalSshd(
    this.directory,
    this._process,
    this.port,
    this.username,
    this.privateKey, {
    this.rsaKeys = false,
  });
  final Directory directory;
  Process _process;
  final int port;
  final String username, privateKey;
  final bool rsaKeys;
  Process get process => _process;
  static Future<LocalSshd> start({
    String? sftpFixture,
    bool agentForwarding = true,
    bool rsaKeys = false,
    String? tmuxDirectory,
  }) async {
    if (tmuxDirectory != null &&
        (!tmuxDirectory.startsWith('/') ||
            RegExp(r'[\s\x00-\x1f]').hasMatch(tmuxDirectory))) {
      throw StateError(
        'tmux test namespace must be an explicit safe absolute path',
      );
    }
    final dir = await Directory.systemTemp.createTemp('hspterm-flutter-sshd-');
    Process? server;
    try {
      Future<String> run(String command, List<String> args) async {
        final result = await Process.run(command, args);
        if (result.exitCode != 0) {
          throw StateError('$command failed: ${result.stderr}');
        }
        return result.stdout.toString().trim();
      }

      final username = await run('id', ['-un']);
      await run('ssh-keygen', [
        '-q',
        '-t',
        rsaKeys ? 'rsa' : 'ed25519',
        if (rsaKeys) ...['-b', '2048'],
        '-N',
        '',
        '-f',
        '${dir.path}/host',
      ]);
      await run('ssh-keygen', [
        '-q',
        '-t',
        rsaKeys ? 'rsa' : 'ed25519',
        if (rsaKeys) ...['-b', '2048'],
        '-N',
        'test-only-passphrase',
        '-f',
        '${dir.path}/client',
      ]);
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      final config = File('${dir.path}/sshd_config');
      var subsystem = 'internal-sftp';
      if (sftpFixture != null) {
        final script = File('${dir.path}/sftp_fixture.py');
        await script.writeAsString(sftpFixture);
        subsystem = '/usr/bin/python3 ${script.path}';
      }
      await config.writeAsString('''Port $port
ListenAddress 127.0.0.1
HostKey ${dir.path}/host
${rsaKeys ? 'HostKeyAlgorithms rsa-sha2-512,rsa-sha2-256\nRekeyLimit 16K' : ''}
PidFile ${dir.path}/pid
AuthorizedKeysFile ${dir.path}/client.pub
StrictModes no
PubkeyAuthentication yes
AllowAgentForwarding ${agentForwarding ? "yes" : "no"}
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PrintLastLog no
PermitRootLogin yes
AllowUsers $username
LogLevel ERROR
SetEnv HOME=${dir.path} HISTFILE=/dev/null${tmuxDirectory == null ? '' : ' TMUX_TMPDIR=$tmuxDirectory'}
Subsystem sftp $subsystem
''');
      server = await Process.start('/usr/sbin/sshd', [
        '-D',
        '-e',
        '-f',
        config.path,
      ]);
      // Drain both pipes without retaining terminal or credential material.
      unawaited(server.stdout.drain<void>());
      unawaited(server.stderr.drain<void>());
      for (var i = 0; i < 100; i++) {
        try {
          final probe = await Socket.connect('127.0.0.1', port);
          probe.destroy();
          break;
        } on SocketException {
          if (i == 99) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
      return LocalSshd(
        dir,
        server,
        port,
        username,
        await File('${dir.path}/client').readAsString(),
        rsaKeys: rsaKeys,
      );
    } catch (_) {
      server?.kill();
      await dir.delete(recursive: true);
      rethrow;
    }
  }

  /// SHA256 fingerprint of the current host key, as the core reports it.
  Future<String> fingerprint() async {
    final result = await Process.run('ssh-keygen', [
      '-l',
      '-E',
      'sha256',
      '-f',
      '${directory.path}/host',
    ]);
    if (result.exitCode != 0) {
      throw StateError('ssh-keygen -l failed: ${result.stderr}');
    }
    return result.stdout.toString().split(RegExp(r'\s+'))[1];
  }

  /// A reinstalled server: stop sshd, generate a fresh host key of the same
  /// type and restart on the same port with the same authorized client key.
  /// Nothing else about the endpoint changes. Returns the old fingerprint.
  Future<String> rotateHostKey() async {
    final previous = await fingerprint();
    _process.kill();
    await _process.exitCode;
    final host = File('${directory.path}/host');
    await host.delete();
    final generated = await Process.run('ssh-keygen', [
      '-q',
      '-t',
      rsaKeys ? 'rsa' : 'ed25519',
      if (rsaKeys) ...['-b', '2048'],
      '-N',
      '',
      '-f',
      host.path,
    ]);
    if (generated.exitCode != 0) {
      throw StateError('ssh-keygen failed: ${generated.stderr}');
    }
    final server = await Process.start('/usr/sbin/sshd', [
      '-D',
      '-e',
      '-f',
      '${directory.path}/sshd_config',
    ]);
    unawaited(server.stdout.drain<void>());
    unawaited(server.stderr.drain<void>());
    for (var i = 0; i < 100; i++) {
      try {
        final probe = await Socket.connect('127.0.0.1', port);
        probe.destroy();
        _process = server;
        if (await fingerprint() == previous) {
          throw StateError('the rotated host key must differ');
        }
        return previous;
      } on SocketException {
        if (i == 99) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    throw StateError('unreachable');
  }

  Future<void> close() async {
    process.kill();
    await process.exitCode;
    await directory.delete(recursive: true);
  }
}
