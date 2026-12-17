import 'package:flutter/material.dart';

import 'touch_shell.dart';

/// Drag source shared by the desktop and the touch shell.
///
/// Desktop: the SDK's immediate [Draggable] — press, move, drop; nothing
/// changes there.
///
/// Touch shell: a [LongPressDraggable]. The drag starts only once the
/// finger has been held down ([kLongPressTimeout]) and a haptic click marks
/// the pickup; the dragged child swaps for [childWhenDragging] (a dimmed
/// row) while [feedback] follows the finger.
///
/// Why not an immediate drag on touch: the `Draggable`'s recognizer sits
/// below (deeper in the hit-test path than) the enclosing scrollable and
/// joins the gesture arena first, so it accepts at the first pixel of
/// movement — every finger swipe on a row picked it up as a drag and the
/// list could never be scrolled. The delayed recognizer stays out of the
/// scrollable's way: a finger that moves past the touch slop before the
/// delay loses to the scroll (the list scrolls, the order is untouched);
/// a finger held still wins and drags.
///
/// [ShellDragTooltip] replaces [Tooltip] inside a touch drag source: the
/// tooltip's own long-press recognizer would otherwise win the long press
/// and cancel the drag.
class ShellDraggable<T extends Object> extends StatelessWidget {
  const ShellDraggable({
    super.key,
    required this.child,
    required this.feedback,
    this.data,
    this.axis,
    this.childWhenDragging,
    this.dragAnchorStrategy,
    this.maxSimultaneousDrags,
    this.onDragStarted,
    this.onDragCompleted,
    this.onDraggableCanceled,
    this.onDragEnd,
  });

  final Widget child;
  final Widget feedback;
  final T? data;
  final Axis? axis;
  final Widget? childWhenDragging;

  /// Where the feedback sits relative to the pointer; the SDK's default
  /// ([childDragAnchorStrategy]) when unset.
  final DragAnchorStrategy? dragAnchorStrategy;
  final int? maxSimultaneousDrags;
  final VoidCallback? onDragStarted;
  final VoidCallback? onDragCompleted;
  final DraggableCanceledCallback? onDraggableCanceled;
  final DragEndCallback? onDragEnd;

  @override
  Widget build(BuildContext context) {
    if (touchShell) {
      return LongPressDraggable<T>(
        data: data,
        axis: axis,
        childWhenDragging: childWhenDragging,
        // The SDK default when unset, as for [Draggable] itself.
        dragAnchorStrategy: dragAnchorStrategy ?? childDragAnchorStrategy,
        maxSimultaneousDrags: maxSimultaneousDrags,
        onDragStarted: onDragStarted,
        onDragCompleted: onDragCompleted,
        onDraggableCanceled: onDraggableCanceled,
        onDragEnd: onDragEnd,
        feedback: feedback,
        child: child,
      );
    }
    return Draggable<T>(
      data: data,
      axis: axis,
      childWhenDragging: childWhenDragging,
      dragAnchorStrategy: dragAnchorStrategy ?? childDragAnchorStrategy,
      maxSimultaneousDrags: maxSimultaneousDrags,
      onDragStarted: onDragStarted,
      onDragCompleted: onDragCompleted,
      onDraggableCanceled: onDraggableCanceled,
      onDragEnd: onDragEnd,
      feedback: feedback,
      child: child,
    );
  }
}

/// [Tooltip] for the child of a [ShellDraggable]. On the touch shell the
/// tooltip never triggers on a touch long press (it keeps its semantics
/// label and its desktop hover): its long-press recognizer is deeper than
/// the drag's and would always win the long press, showing the tooltip and
/// cancelling the drag. The desktop is unchanged.
class ShellDragTooltip extends StatelessWidget {
  const ShellDragTooltip({
    super.key,
    required this.message,
    required this.child,
    this.touchMessage,
  });

  final String message;

  /// The touch shell's semantics label; defaults to [message].
  final String? touchMessage;
  final Widget child;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: touchShell ? (touchMessage ?? message) : message,
    triggerMode: touchShell ? TooltipTriggerMode.manual : null,
    child: child,
  );
}
