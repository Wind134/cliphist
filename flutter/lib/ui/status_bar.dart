import 'package:flutter/material.dart';

import 'kbd.dart';
import 'theme.dart';

class StatusBar extends StatelessWidget {
  const StatusBar({
    super.key,
    required this.helperConnected,
    this.fullscreenMode = false,
    this.autoFullscreen = false,
    this.recordingPaused = false,
    this.doubleTapKey = '',
  });

  final bool helperConnected;

  /// Manual 全屏模式 switch.
  final bool fullscreenMode;

  /// 全屏模式 entered automatically because a fullscreen app is in front.
  final bool autoFullscreen;

  /// Runtime privacy pause — clipboard capture is temporarily suspended.
  final bool recordingPaused;
  final String doubleTapKey;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final paused = fullscreenMode || autoFullscreen;
    final warn = recordingPaused || paused;
    final ready = helperConnected && !warn;
    final keyLabel = doubleTapKey.isEmpty
        ? (isMac ? '⌘' : 'Ctrl')
        : (isMac
              ? {'Ctrl': '⌘', 'Shift': '⇧', 'Alt': '⌥'}[doubleTapKey] ??
                    doubleTapKey
              : doubleTapKey);
    final label = recordingPaused
        ? '隐私模式 · 已暂停记录'
        : paused
        ? (fullscreenMode ? '全屏模式 · 双击快捷键已暂停' : '全屏模式（自动）· 双击已暂停')
        : ready
        ? '双击 $keyLabel 已就绪'
        : '双击键未启用';

    return Container(
      height: Sizes.footer,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: c.bgSub,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: Row(
        children: [
          _StatusDot(active: ready, warn: warn),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: c.text3,
                fontSize: 11,
                height: 15 / 11,
                fontWeight: FontWeight.w400,
              ),
            ),
          ),
          if (MediaQuery.sizeOf(context).width > 360) ...[
            _Hint(keys: const [Kbd('↵')], label: '复制'),
            const SizedBox(width: 14),
            if (MediaQuery.sizeOf(context).width > 420) ...[
              _Hint(keys: const [Kbd('Space')], label: '预览'),
              const SizedBox(width: 14),
            ],
            _Hint(
              keys: [
                const Kbd('1'),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    '–',
                    style: TextStyle(color: c.text4, fontSize: 11),
                  ),
                ),
                const Kbd('9'),
              ],
              label: '快捷',
            ),
            const SizedBox(width: 14),
            _Hint(keys: const [Kbd('Del')], label: '删除'),
          ],
        ],
      ),
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint({required this.keys, required this.label});
  final List<Widget> keys;
  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ...keys,
        const SizedBox(width: 6),
        Text(label, style: TextStyle(color: c.text3, fontSize: 11, height: 1)),
      ],
    );
  }
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.active, required this.warn});
  final bool active;
  final bool warn;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final color = warn
        ? c.warn
        : active
        ? c.success
        : c.text4;
    return Container(
      width: 6,
      height: 6,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        boxShadow: [
          BoxShadow(
            color: color.withValues(alpha: 0.20),
            blurRadius: 0,
            spreadRadius: 3,
          ),
        ],
      ),
    );
  }
}
