import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import 'diagnostics.dart';

/// Records the actionable accessibility tree of the mounted Flutter view.
/// Labels and values can contain private content, so only structural fields
/// are exported.
class ControlDiagnostics extends StatefulWidget {
  const ControlDiagnostics({super.key, required this.child});

  final Widget child;
  static void Function()? captureCurrent;

  @override
  State<ControlDiagnostics> createState() => _ControlDiagnosticsState();
}

class _ControlDiagnosticsState extends State<ControlDiagnostics>
    with WidgetsBindingObserver {
  late final SemanticsHandle _semantics;
  Timer? _timer;
  String? _last;
  bool _scheduled = false;

  @override
  void initState() {
    super.initState();
    _semantics = SemanticsBinding.instance.ensureSemantics();
    SemanticsBinding.instance.addSemanticsActionListener(_onAction);
    WidgetsBinding.instance.addObserver(this);
    ControlDiagnostics.captureCurrent = _captureForExport;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        _capture();
      }
    });
    _afterFrame();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    Diagnostics.add('ui.lifecycle', {'state': state.name});
    if (state == AppLifecycleState.resumed) _afterFrame();
  }

  void _afterFrame() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (mounted) _capture();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _captureForExport() => _capture(force: true);

  void _onAction(ui.SemanticsActionEvent event) {
    Diagnostics.add('ui.action', {
      'id': event.nodeId,
      'action': event.type.name,
    });
    _afterFrame();
  }

  void _capture({bool force = false}) {
    final root = context
        .findRenderObject()
        ?.owner
        ?.semanticsOwner
        ?.rootSemanticsNode;
    if (root == null) return;
    final controls = <Map<String, Object?>>[];
    void visit(SemanticsNode node, int? parent, Matrix4 parentTransform) {
      final data = node.getSemanticsData();
      final localTransform = node.transform;
      final transform = localTransform == null
          ? parentTransform
          : (parentTransform.clone()..multiply(localTransform));
      // hasFlag is available with both the release SDK and newer Flutter.
      // ignore: deprecated_member_use
      bool flag(SemanticsFlag value) => data.hasFlag(value);
      if (flag(SemanticsFlag.isHidden)) return;
      final actions = SemanticsAction.values
          .where(data.hasAction)
          .map((action) => action.name)
          .toList();
      final flags = [
        SemanticsFlag.isButton,
        SemanticsFlag.isLink,
        SemanticsFlag.isTextField,
        SemanticsFlag.isFocusable,
        SemanticsFlag.isFocused,
        SemanticsFlag.hasEnabledState,
        SemanticsFlag.isEnabled,
        SemanticsFlag.hasCheckedState,
        SemanticsFlag.isChecked,
        SemanticsFlag.hasToggledState,
        SemanticsFlag.isToggled,
        SemanticsFlag.isSelected,
        SemanticsFlag.isReadOnly,
        SemanticsFlag.isObscured,
        SemanticsFlag.isSlider,
      ].where(flag).map((value) => value.toString()).toList();
      if (actions.isNotEmpty || flags.isNotEmpty) {
        final rect = MatrixUtils.transformRect(transform, node.rect);
        controls.add({
          'id': node.id,
          'parent': parent,
          'actions': actions,
          'flags': flags,
          if (rect.isFinite)
            'bounds': [
              rect.left.round(),
              rect.top.round(),
              rect.width.round(),
              rect.height.round(),
            ],
        });
      }
      node.visitChildren((child) {
        visit(child, node.id, transform);
        return true;
      });
    }

    visit(root, null, Matrix4.identity());
    final signature = jsonEncode(controls);
    if (force || signature != _last) {
      _last = signature;
      Diagnostics.add('ui.controls', {'controls': controls});
    }
  }

  @override
  void dispose() {
    ControlDiagnostics.captureCurrent = null;
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    SemanticsBinding.instance.removeSemanticsActionListener(_onAction);
    _semantics.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerUp: (event) {
      Diagnostics.add('ui.pointer', {
        'kind': event.kind.name,
        'x': event.position.dx.round(),
        'y': event.position.dy.round(),
      });
      _afterFrame();
    },
    onPointerSignal: (_) => _afterFrame(),
    child: widget.child,
  );
}
