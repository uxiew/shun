part of 'terminal_screen.dart';

class _ConnectionStatusPane extends StatelessWidget {
  const _ConnectionStatusPane({
    required this.pending,
    this.onReturn,
    this.onRetry,
    this.onClose,
    this.onCancel,
    this.onEditHost,
  });

  final PendingTerminalConnection pending;
  final VoidCallback? onReturn;
  final VoidCallback? onRetry;
  final VoidCallback? onClose;
  final VoidCallback? onCancel;

  /// 去编辑器改这台的认证方式、路线。主机不在保险库里（比如已经删了）是 null。
  final VoidCallback? onEditHost;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final failed = pending.phase == PendingConnectionPhase.failed;
    // 直连只有「手机 → 目标」两段，画出来等于把上面的地址再写一遍；经代理、跳板才有看头。
    final route = pending.routePlan;
    final showRoute = route != null && describeRoute(route).length > 2;
    final error = pending.error;
    final fix = failed && error != null
        ? tailscaleFix(pending.host, error, route: route)
        : null;
    final hint = fix?.text ?? (error == null ? null : connectionHint(error));
    // 层次靠底色：页面一层，卡片高一层，卡片里的提示块再高一层；不描边、不投影。
    final colors = prism.Theme.of(context).colorScheme;
    final pageLevel = prism.SurfaceContext(context).surfaceLevel;
    final cardLevel = pageLevel.next;
    return ColoredBox(
      color: pageLevel.colorOf(colors),
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Card(
              key: const ValueKey('terminal-connection-status-dialog'),
              elevation: 0,
              margin: EdgeInsets.zero,
              color: cardLevel.colorOf(colors),
              shape: prism.AppShape.xl,
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    HostSystemIcon(host: pending.host, size: 50),
                    const SizedBox(height: 12),
                    LText(
                      pending.host.label,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: 4),
                    HostAddressLine(
                      pending.host,
                      withProtocol: true,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                    ),
                    const SizedBox(height: 20),
                    if (failed)
                      Icon(
                        Icons.error_outline,
                        size: 38,
                        color: scheme.error,
                      )
                    else ...[
                      const LinearProgressIndicator(),
                      const SizedBox(height: 18),
                    ],
                    LText(
                      failed ? '连接失败' : '正在连接…',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            color: failed ? scheme.error : null,
                          ),
                    ),
                    if (!failed && pending.stage != null) ...[
                      const SizedBox(height: 8),
                      LText(
                        pending.stage!.describe(),
                        key: const ValueKey('pending-connection-stage'),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                      ),
                    ],
                    if (!failed && pending.checkPrompt != null) ...[
                      const SizedBox(height: 14),
                      TailscaleCheckCard(prompt: pending.checkPrompt!),
                    ],
                    if (failed) ...[
                      const SizedBox(height: 8),
                      LText(
                        '${pending.error ?? '未知错误'}',
                        maxLines: 5,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                      ),
                      if (hint != null) ...[
                        const SizedBox(height: 12),
                        Container(
                          key: const ValueKey('connection-failure-hint'),
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: ShapeDecoration(
                            color: cardLevel.next.colorOf(colors),
                            shape: prism.AppShape.md,
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.lightbulb_outline,
                                size: 18,
                                color: colors.onSurfaceVariant,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: LText(
                                  hint,
                                  style: Theme.of(context)
                                      .textTheme
                                      .bodySmall
                                      ?.copyWith(color: colors.onSurface),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      if (fix?.command case final command?) ...[
                        const SizedBox(height: 8),
                        SelectableText(
                          command,
                          key: const ValueKey('tailscale-fix-command'),
                          style: const TextStyle(fontFamily: 'monospace'),
                        ),
                        ShunButton(
                          key: const ValueKey('tailscale-fix-copy'),
                          kind: ShunButtonKind.text,
                          icon: Icons.copy,
                          label: '复制命令',
                          onPressed: () async {
                            await Clipboard.setData(
                                ClipboardData(text: command));
                            if (!context.mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: LText('已复制')),
                            );
                          },
                        ),
                      ],
                      if (fix?.openApp == true && TailscaleApp.supported)
                        ShunButton(
                          key: const ValueKey('tailscale-fix-open'),
                          kind: ShunButtonKind.text,
                          icon: Icons.open_in_new,
                          label: '打开 Tailscale',
                          onPressed: () async {
                            final opened = await TailscaleApp.open();
                            if (opened || !context.mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: LText('没找到 Tailscale App'),
                              ),
                            );
                          },
                        ),
                      if (fix != null && onEditHost != null)
                        ShunButton(
                          key: const ValueKey('tailscale-fix-edit'),
                          kind: ShunButtonKind.text,
                          icon: Icons.edit_outlined,
                          label: '改认证方式或路线',
                          onPressed: onEditHost,
                        ),
                      // 服务器上没有 mosh-server（R42）：给这台发行版的安装命令，用户自己执行。
                      if (pending.error
                          case final MoshServerMissing missing) ...[
                        const SizedBox(height: 12),
                        ShunButton(
                          key: const ValueKey('mosh-install-hint-open'),
                          kind: ShunButtonKind.tonal,
                          icon: Icons.download_outlined,
                          label: '看安装命令',
                          onPressed: () => showMoshInstallHint(
                            context,
                            hint: missing.hint,
                            hostId: sourceHostIdOf(pending.host),
                          ),
                        ),
                      ],
                      if (showRoute) ...[
                        const SizedBox(height: 14),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: LText(
                            '这次实际走的路线',
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                        ),
                        const SizedBox(height: 4),
                        RouteLegsView(plan: route, dense: true),
                      ],
                      // 这一次和之前几次各卡在哪一步、用了多久（R25）。只是打开本机记录，不重试、不探测。
                      const SizedBox(height: 6),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: ShunButton(
                          key: const ValueKey('connection-failure-log'),
                          kind: ShunButtonKind.text,
                          icon: Icons.history,
                          label: '连接日志',
                          onPressed: () => pushShunPage<void>(
                            context,
                            (_) => AppLogScreen(
                              hostId: sourceHostIdOf(pending.host),
                            ),
                          ),
                        ),
                      ),
                    ],
                    if (!failed && pending.routePlan != null) ...[
                      const SizedBox(height: 6),
                      LText(
                        routeSummary(pending.routePlan!),
                        key: const ValueKey('pending-route-summary'),
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                      ),
                    ],
                    if (onReturn != null ||
                        onClose != null ||
                        onCancel != null) ...[
                      const SizedBox(height: 18),
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          if (onReturn != null)
                            ShunButton(
                              kind: ShunButtonKind.text,
                              icon: Icons.arrow_back,
                              label: '返回当前终端',
                              onPressed: onReturn,
                            ),
                          // 有「重试」时它是主操作，「关闭」退成浅底；只有「关闭」时它就是主操作。
                          if (onClose != null)
                            ShunButton(
                              key: const ValueKey('close-failed-connection'),
                              kind: onRetry != null
                                  ? ShunButtonKind.tonal
                                  : ShunButtonKind.filled,
                              icon: Icons.close,
                              label: '关闭标签页',
                              onPressed: onClose,
                            ),
                          if (onRetry != null)
                            ShunButton(
                              key: const ValueKey('retry-failed-connection'),
                              icon: Icons.refresh,
                              label: '重试',
                              onPressed: onRetry,
                            ),
                          if (onCancel != null)
                            ShunButton(
                              key: const ValueKey('cancel-pending-connection'),
                              icon: Icons.stop_circle_outlined,
                              label: '终止连接',
                              onPressed: onCancel,
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TerminalPictureInPictureHeader extends StatelessWidget {
  const _TerminalPictureInPictureHeader({required this.session});

  final ActiveTerminalSession session;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: prism.SurfaceLevel.inset
            .colorOf(prism.Theme.of(context).colorScheme),
        child: SizedBox(
          height: 30,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                Icon(
                  Icons.circle,
                  size: 8,
                  color: _linkColor(session.connected),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: LText(
                    session.host.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
                ),
                const Icon(Icons.picture_in_picture, size: 15),
              ],
            ),
          ),
        ),
      );
}

class _TerminalPane extends StatefulWidget {
  const _TerminalPane({
    super.key,
    required this.session,
    required this.fontSize,
    required this.secureKeyboard,
    this.fullscreenSwipe = false,
    this.showMinimap = false,
    this.softKeyboard = true,
    this.keyboardRequest = 0,
    required this.pictureInPicture,
    required this.transparentBackground,
    this.onFocused,
    this.onPaste,
    this.onTap,
    this.inputTarget = false,
    this.banner,
  });
  final ActiveTerminalSession session;
  final double fontSize;
  final bool secureKeyboard;
  final bool fullscreenSwipe;
  final bool showMinimap;

  /// 见 [TerminalViewOptions.softKeyboard]、[TerminalViewOptions.keyboardRequest]（R25）。
  final bool softKeyboard;
  final int keyboardRequest;
  final bool pictureInPicture;
  final bool transparentBackground;

  /// 这一格的终端拿到焦点（用户点了它）。分屏时据此决定快捷键栏发给谁。
  final ValueChanged<String>? onFocused;

  /// 硬件键盘在这一格里按了粘贴快捷键（[TerminalPasteIntent]）。
  final ValueChanged<ActiveTerminalSession>? onPaste;

  /// 手指在这一格上点了一下（不是拖、不是长按）。用按键面板时据此把收起的面板展开（R25）。
  final VoidCallback? onTap;

  /// 分屏时输入正发往这一格：描一圈边。另一格没有边，不只靠颜色区分。
  final bool inputTarget;

  /// 盖在这一格顶上的连接状态条（R22：断开、正在恢复、为什么停了、「重新连接」）。
  /// 叠在终端上面而不是挤占终端的位置：出现、消失都不改终端尺寸，不给远端发窗口变化。
  final Widget? banner;

  @override
  State<_TerminalPane> createState() => _TerminalPaneState();
}

/// 和引擎无关的那部分：背景、画中画小窗的文字更新。画面、选区、复制在各引擎自己的视图里
/// （`presentation/terminal/`），这里不认识任何引擎的类型（R16）。
class _TerminalPaneState extends State<_TerminalPane> {
  Timer? _pictureInPictureUpdateTimer;

  /// 认点按用：引擎自己的手势识别器总会赢下竞争（R04），外面套 GestureDetector 收不到，只能看原始指针。
  int? _tapPointer;
  Offset? _tapOrigin;
  Duration? _tapStart;

  void _onPointerDown(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.touch || _tapPointer != null) return;
    _tapPointer = event.pointer;
    _tapOrigin = event.position;
    _tapStart = event.timeStamp;
  }

  void _onPointerUp(PointerUpEvent event) {
    if (event.pointer != _tapPointer) return;
    final origin = _tapOrigin!;
    final start = _tapStart!;
    _tapPointer = null;
    if ((event.position - origin).distance <= kTouchSlop &&
        event.timeStamp - start < kLongPressTimeout) {
      widget.onTap?.call();
    }
  }

  void _onPointerCancel(PointerCancelEvent event) {
    if (event.pointer == _tapPointer) _tapPointer = null;
  }

  TerminalSessionAdapter get _terminal => widget.session.terminal;

  @override
  void initState() {
    super.initState();
    _terminal.addListener(_onTerminalChanged);
    if (widget.pictureInPicture) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _sendPipUpdate());
    }
  }

  @override
  void didUpdateWidget(covariant _TerminalPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.session.terminal, widget.session.terminal)) {
      oldWidget.session.terminal.removeListener(_onTerminalChanged);
      _terminal.addListener(_onTerminalChanged);
    }
    if (!oldWidget.pictureInPicture && widget.pictureInPicture) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _sendPipUpdate());
    } else if (oldWidget.pictureInPicture && !widget.pictureInPicture) {
      _pictureInPictureUpdateTimer?.cancel();
      _pictureInPictureUpdateTimer = null;
    }
  }

  @override
  void dispose() {
    _terminal.removeListener(_onTerminalChanged);
    _pictureInPictureUpdateTimer?.cancel();
    super.dispose();
  }

  void _onTerminalChanged() {
    if (!widget.pictureInPicture || _pictureInPictureUpdateTimer != null) {
      return;
    }
    _pictureInPictureUpdateTimer = Timer(
      const Duration(seconds: 1),
      () {
        _pictureInPictureUpdateTimer = null;
        _sendPipUpdate();
      },
    );
  }

  void _sendPipUpdate() {
    if (!mounted || !widget.pictureInPicture || _terminal.isDisposed) return;
    final scheme = Theme.of(context).colorScheme;
    unawaited(
      TerminalPictureInPictureService.update(
        title: widget.session.host.label,
        text: terminalPictureInPictureText(_terminal),
        connected: widget.session.connected,
        backgroundColor: scheme.surface.toARGB32(),
        foregroundColor: scheme.onSurface.toARGB32(),
        accentColor: scheme.primary.toARGB32(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final terminalLabel = localized('终端');
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (focused) widget.onFocused?.call(widget.session.id);
      },
      // 描边叠在终端上面、不接手势；终端那一层的结构不随描边变，换格时不会把终端视图卸下重挂。
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 读屏软件把整块终端当一个控件报「终端：主机名」，点按（叫出键盘）照样能用（UX02）。
          MergeSemantics(
            child: Semantics(
              label: '$terminalLabel：${widget.session.host.label}',
              child: ColoredBox(
                color: widget.transparentBackground
                    ? Colors.transparent
                    : scheme.surface,
                child: Actions(
                  actions: {
                    TerminalPasteIntent: CallbackAction<TerminalPasteIntent>(
                      onInvoke: (_) {
                        widget.onPaste?.call(widget.session);
                        return null;
                      },
                    ),
                  },
                  child: Listener(
                    onPointerDown: _onPointerDown,
                    onPointerUp: _onPointerUp,
                    onPointerCancel: _onPointerCancel,
                    child: terminalViewFor(
                      _terminal,
                      TerminalViewOptions(
                        fontSize: widget.fontSize,
                        secureKeyboard: widget.secureKeyboard,
                        fullscreenSwipe: widget.fullscreenSwipe,
                        showMinimap:
                            widget.showMinimap && !widget.pictureInPicture,
                        softKeyboard: widget.softKeyboard,
                        keyboardRequest: widget.keyboardRequest,
                        interactive: !widget.pictureInPicture,
                        transparentBackground: widget.transparentBackground,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (widget.inputTarget)
            IgnorePointer(
              child: DecoratedBox(
                key: const ValueKey('terminal-pane-input-target'),
                decoration: BoxDecoration(
                  border: Border.all(color: scheme.primary, width: 2),
                ),
              ),
            ),
          if (widget.banner case final banner?)
            Positioned(top: 0, left: 0, right: 0, child: banner),
        ],
      ),
    );
  }
}

/// 断开的标签顶上那一条（R22）：现在是什么状态、为什么，加「重新连接」。
/// 原地切换连接方式时（R42）也用它显示进度，加「取消」。
class _ConnectionBanner extends StatelessWidget {
  const _ConnectionBanner({
    super.key,
    required this.message,
    this.recovering = false,
    this.warning = false,
    this.onReconnect,
    this.onAcknowledge,
    this.onCancel,
    this.onClose,
  });

  final String message;
  final bool recovering;

  /// 不是断开，是提醒（比如后台保活没开起来）。
  final bool warning;
  final VoidCallback? onReconnect;
  final VoidCallback? onAcknowledge;
  final VoidCallback? onCancel;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    return Material(
      // 不透明：以前 94%，压在终端最上面几行上，而那几行刚好是「连接已断开，正在自动恢复…」
      // 这类字，透出来和横幅的字叠在一起，真机上读不清（UX02）。
      // 底是中性的最高一层：页面和卡片同色的那几套预设里，它和终端底色也分得开。
      // 状态色只在左边的图标上。
      color: prism.SurfaceLevel.inset.colorOf(colors),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
        child: Row(
          children: [
            if (recovering)
              const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              Icon(
                warning ? Icons.warning_amber_outlined : Icons.link_off,
                size: 18,
                color: warning ? colors.tertiary : _linkColor(false),
              ),
            const SizedBox(width: 10),
            Expanded(
              child: LText(
                message,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: colors.onSurface),
              ),
            ),
            if (onReconnect != null)
              ShunButton(
                key: const ValueKey('terminal-reconnect'),
                kind: ShunButtonKind.text,
                onPressed: onReconnect,
                label: '重新连接',
              ),
            if (onAcknowledge != null)
              ShunButton(
                key: const ValueKey('terminal-input-checked'),
                kind: ShunButtonKind.text,
                onPressed: onAcknowledge,
                label: '已核查',
              ),
            if (onCancel != null)
              ShunButton(
                key: const ValueKey('terminal-switch-cancel'),
                kind: ShunButtonKind.text,
                onPressed: onCancel,
                label: '取消',
              ),
            if (onClose != null)
              ShunButton(
                key: const ValueKey('terminal-close-tab'),
                kind: ShunButtonKind.text,
                onPressed: onClose,
                label: '关闭',
              ),
          ],
        ),
      ),
    );
  }
}
