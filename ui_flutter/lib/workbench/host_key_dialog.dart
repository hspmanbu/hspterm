import 'package:flutter/material.dart';

import '../prototype/model.dart' show DemoHost;
import '../src/rust/api.dart' as rust;

/// A changed host key rather than a first trust: the core attached the
/// fingerprint that was trusted before, or the event kind says so.
bool hostKeyChanged(rust.BridgeEvent event) =>
    event.previousFingerprint != null ||
    event.kind == 'hostKeyChanged' ||
    event.kind == 'jumpHostKeyChanged';

/// The explicit decision for one host-key confirmation. A first trust and a
/// changed key share the answer channel, but a changed key always shows both
/// fingerprints and keeps the declining action focused, so nothing but a
/// deliberate choice ever trusts a changed key.
AlertDialog hostKeyDialog(
  BuildContext context,
  DemoHost host,
  rust.BridgeEvent event,
) {
  final jump = event.kind.startsWith('jump');
  final changed = hostKeyChanged(event);
  final role = jump ? '当前验证跳板机' : '当前验证目标主机';
  final presented = event.text ?? '';
  return AlertDialog(
    key: ValueKey(changed ? 'host-key-changed-dialog' : 'host-key-dialog'),
    scrollable: true,
    title: Text(
      changed
          ? (jump ? '主机密钥已变化：确认跳板机新指纹' : '主机密钥已变化：确认主机新指纹')
          : (jump ? '首次连接：确认跳板机 SSH 指纹' : '首次连接：确认 SSH 主机指纹'),
    ),
    content: SizedBox(
      width: 480,
      child: SelectableText(
        changed
            ? '目标配置：${host.name}\n$role\n${event.detail}\n\n'
                  '此前信任的指纹：\n${event.previousFingerprint ?? '（原信任记录不可用）'}\n'
                  '现在呈现的指纹：\n$presented\n\n'
                  '两次指纹不同。可能是服务器重装或更换了主机密钥，也可能是中间人攻击。'
                  '请通过可信途径（例如在服务器控制台执行 ssh-keygen -lf）核对后再决定。'
                  '确认后新指纹将替换原信任记录并继续本次连接；拒绝则保持阻止，原记录不变。'
            : '目标配置：${host.name}\n$role\n${event.detail}\n$presented\n\n'
                  '请通过可信途径核对。信任后加密保存；后续指纹变化将阻止连接。',
      ),
    ),
    actions: [
      TextButton(
        autofocus: true,
        onPressed: () => Navigator.pop(context, false),
        child: Text(changed ? '阻止连接' : '拒绝'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, true),
        child: Text(changed ? '已核对，信任新密钥' : '信任并保存'),
      ),
    ],
  );
}
