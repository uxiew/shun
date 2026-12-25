import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

const _afUnix = 1;
const _sockStream = 1;
const _fSetFd = 2;
const _fGetFl = 3;
const _fSetFl = 4;
const _fdCloexec = 1;
const _oNonBlockDarwin = 0x0004;
const _oNonBlockLinux = 0x0800;
const _solSocketDarwin = 0xffff;
const _soNoSigPipeDarwin = 0x1022;
const _msgNoSignalLinux = 0x4000;
const _shutWr = 1;
const _shutRdWr = 2;
const _eintr = 4;
const _eAgainDarwin = 35;
const _eAgainLinux = 11;

const _pollIn = 0x0001;
const _pollOut = 0x0004;
const _pollErr = 0x0008;
const _pollHup = 0x0010;
const _pollNval = 0x0020;

/// 单块零拷贝传输尺寸（16 KiB）与双向信用窗口上限（8 块 = 128 KiB）。
const _chunkBytes = 16 * 1024;
const _windowChunks = 8;

typedef _MallocNative = Pointer<Void> Function(IntPtr);
typedef _MallocDart = Pointer<Void> Function(int);
typedef _FreeNative = Void Function(Pointer<Void>);
typedef _FreeDart = void Function(Pointer<Void>);
typedef _SocketPairNative = Int32 Function(Int32, Int32, Int32, Pointer<Int32>);
typedef _SocketPairDart = int Function(int, int, int, Pointer<Int32>);
typedef _PipeNative = Int32 Function(Pointer<Int32>);
typedef _PipeDart = int Function(Pointer<Int32>);
// Apple Silicon (arm64-apple-darwin) 上 fcntl 第三参数走可变参数栈 ABI，必须用 VarArgs 声明。
typedef _FcntlIntNative = Int32 Function(Int32, Int32, VarArgs<(Int32,)>);
typedef _FcntlIntDart = int Function(int, int, int);
typedef _SetSockOptNative = Int32 Function(
    Int32, Int32, Int32, Pointer<Void>, Uint32);
typedef _SetSockOptDart = int Function(int, int, int, Pointer<Void>, int);
typedef _PollNative = Int32 Function(Pointer<Void>, IntPtr, Int32);
typedef _PollDart = int Function(Pointer<Void>, int, int);
typedef _IoNative = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _IoDart = int Function(int, Pointer<Uint8>, int);
typedef _SendNative = IntPtr Function(Int32, Pointer<Uint8>, IntPtr, Int32);
typedef _SendDart = int Function(int, Pointer<Uint8>, int, int);
typedef _ShutdownNative = Int32 Function(Int32, Int32);
typedef _ShutdownDart = int Function(int, int);
typedef _CloseNative = Int32 Function(Int32);
typedef _CloseDart = int Function(int);
typedef _ErrnoPtrNative = Pointer<Int32> Function();
typedef _ErrnoPtrDart = Pointer<Int32> Function();

final class _PosixLibc {
  _PosixLibc._() {
    final lib = DynamicLibrary.process();
    malloc = lib.lookupFunction<_MallocNative, _MallocDart>('malloc');
    free = lib.lookupFunction<_FreeNative, _FreeDart>('free');
    socketpair =
        lib.lookupFunction<_SocketPairNative, _SocketPairDart>('socketpair');
    pipe = lib.lookupFunction<_PipeNative, _PipeDart>('pipe');
    fcntlInt = lib.lookupFunction<_FcntlIntNative, _FcntlIntDart>('fcntl');
    setsockopt =
        lib.lookupFunction<_SetSockOptNative, _SetSockOptDart>('setsockopt');
    poll = lib.lookupFunction<_PollNative, _PollDart>('poll');
    read = lib.lookupFunction<_IoNative, _IoDart>('read');
    write = lib.lookupFunction<_IoNative, _IoDart>('write');
    send = lib.lookupFunction<_SendNative, _SendDart>('send');
    shutdown = lib.lookupFunction<_ShutdownNative, _ShutdownDart>('shutdown');
    close = lib.lookupFunction<_CloseNative, _CloseDart>('close');
    if (lib.providesSymbol('__error')) {
      _errnoPtr = lib.lookupFunction<_ErrnoPtrNative, _ErrnoPtrDart>('__error');
    } else if (lib.providesSymbol('__errno')) {
      _errnoPtr = lib.lookupFunction<_ErrnoPtrNative, _ErrnoPtrDart>('__errno');
    } else if (lib.providesSymbol('__errno_location')) {
      _errnoPtr = lib
          .lookupFunction<_ErrnoPtrNative, _ErrnoPtrDart>('__errno_location');
    } else {
      _errnoPtr = null;
    }
  }

  static final _PosixLibc instance = _PosixLibc._();

  late final _MallocDart malloc;
  late final _FreeDart free;
  late final _SocketPairDart socketpair;
  late final _PipeDart pipe;
  late final _FcntlIntDart fcntlInt;
  late final _SetSockOptDart setsockopt;
  late final _PollDart poll;
  late final _IoDart read;
  late final _IoDart write;
  late final _SendDart send;
  late final _ShutdownDart shutdown;
  late final _CloseDart close;
  late final _ErrnoPtrDart? _errnoPtr;

  int get errno => _errnoPtr?.call().value ?? 0;

  int get eAgain =>
      (Platform.isMacOS || Platform.isIOS) ? _eAgainDarwin : _eAgainLinux;

  int get _oNonBlock =>
      (Platform.isMacOS || Platform.isIOS) ? _oNonBlockDarwin : _oNonBlockLinux;

  void setCloexec(int fd) {
    if (fcntlInt(fd, _fSetFd, _fdCloexec) != 0) {
      throw SocketException('配置 socketpair 文件描述符失败（errno $errno）');
    }
  }

  void setNonBlocking(int fd) {
    final flags = fcntlInt(fd, _fGetFl, 0);
    if (flags < 0 || fcntlInt(fd, _fSetFl, flags | _oNonBlock) != 0) {
      throw SocketException('配置 socketpair 文件描述符失败（errno $errno）');
    }
  }

  void configureSocketFd(int fd, {required bool nonBlocking}) {
    setCloexec(fd);
    if (nonBlocking) {
      setNonBlocking(fd);
    }
    if (Platform.isMacOS || Platform.isIOS) {
      final one = malloc(sizeOf<Int32>()).cast<Int32>();
      try {
        one.value = 1;
        if (setsockopt(
              fd,
              _solSocketDarwin,
              _soNoSigPipeDarwin,
              one.cast<Void>(),
              sizeOf<Int32>(),
            ) !=
            0) {
          throw SocketException('配置 socketpair 文件描述符失败（errno $errno）');
        }
      } finally {
        free(one.cast<Void>());
      }
    }
  }

  /// 创建宿主端非阻塞（供 `poll` 异步泵驱动）、对端保持标准阻塞模式的匿名 `AF_UNIX` `socketpair`。
  ({int hostFd, int peerFd}) createSocketPair() {
    final fds = malloc(2 * sizeOf<Int32>()).cast<Int32>();
    int hostFd = -1;
    int peerFd = -1;
    try {
      if (socketpair(_afUnix, _sockStream, 0, fds) != 0) {
        throw SocketException('创建匿名 Unix socketpair 失败（errno $errno）');
      }
      hostFd = fds[0];
      peerFd = fds[1];
    } finally {
      free(fds.cast<Void>());
    }
    try {
      configureSocketFd(hostFd, nonBlocking: true);
      configureSocketFd(peerFd, nonBlocking: false);
      return (hostFd: hostFd, peerFd: peerFd);
    } catch (_) {
      if (hostFd >= 0) close(hostFd);
      if (peerFd >= 0) close(peerFd);
      rethrow;
    }
  }

  /// 创建用于瞬时唤醒 `poll()` 的自唤醒匿名管道（`FD_CLOEXEC`）。
  ///
  /// macOS/XNU 上对本端 `AF_UNIX` socket 执行 `shutdown(fd, SHUT_RDWR)` 不会唤醒同一进程内
  /// 阻塞在 `read(fd)` 上的线程；使用 `O_NONBLOCK` + `poll([fd, wakeReadFd])` 并在关闭时直接
  /// `close(wakeWriteFd)`，可在 Darwin、iOS、Linux、Android 全平台无竞态微秒级唤醒退出。
  ({int readFd, int writeFd}) createWakePipe() {
    final fds = malloc(2 * sizeOf<Int32>()).cast<Int32>();
    int readFd = -1;
    int writeFd = -1;
    try {
      if (pipe(fds) != 0) {
        throw SocketException('配置 socketpair 文件描述符失败（errno $errno）');
      }
      readFd = fds[0];
      writeFd = fds[1];
    } finally {
      free(fds.cast<Void>());
    }
    try {
      setCloexec(readFd);
      setCloexec(writeFd);
      return (readFd: readFd, writeFd: writeFd);
    } catch (_) {
      if (readFd >= 0) close(readFd);
      if (writeFd >= 0) close(writeFd);
      rethrow;
    }
  }

  /// 等待 [fd] 就绪或 [wakeReadFd] 被关闭。
  ///
  /// 返回：
  /// - `> 0`：[fd] 可继续尝试非阻塞 `read`/`write`；
  /// - `0`：收到唤醒管道关闭信号，工作 Isolate 应立即安静退出；
  /// - `< 0`：`poll` 系统调用出错（返回 `-errno`）。
  int waitFdOrWake(
    Pointer<Uint8> pollBuf,
    int fd,
    int wakeReadFd,
    int events,
  ) {
    final data = ByteData.sublistView(pollBuf.asTypedList(16));
    while (true) {
      data.setInt32(0, fd, Endian.host);
      data.setInt16(4, events, Endian.host);
      data.setInt16(6, 0, Endian.host);
      data.setInt32(8, wakeReadFd, Endian.host);
      data.setInt16(12, _pollIn, Endian.host);
      data.setInt16(14, 0, Endian.host);

      final rc = poll(pollBuf.cast<Void>(), 2, -1);
      if (rc < 0) {
        final err = errno;
        if (err == _eintr) continue;
        return -err;
      }
      final wakeRevents = data.getInt16(14, Endian.host);
      if ((wakeRevents & (_pollIn | _pollHup | _pollErr | _pollNval)) != 0) {
        return 0;
      }
      final fdRevents = data.getInt16(6, Endian.host);
      if ((fdRevents & _pollNval) != 0) {
        return 0;
      }
      if (fdRevents != 0) {
        return 1;
      }
    }
  }
}

/// 驱动单个非阻塞 POSIX socket fd 的双 Isolate 异步读写泵（有界 128 KiB 信用背压，零 FD 关闭竞态）。
///
/// 工作 Isolate 绝不自行调用 `close(fd)`：主 Isolate 销毁时先关闭唤醒管道写端 `wakeWriteFd`
/// 并投递退出令牌，待读写两个 Isolate 完全退出后才唯一一次关闭 `wakeReadFd` 与 `fd`。
final class _FdDuplexPump {
  _FdDuplexPump._({
    required this.fd,
    required int wakeReadFd,
    required int wakeWriteFd,
    required ReceivePort readerEvents,
    required ReceivePort readerExit,
    required SendPort readerCreditPort,
    required ReceivePort writerEvents,
    required ReceivePort writerExit,
    required SendPort writerPort,
    required void Function(Uint8List chunk) onData,
    required void Function() onEof,
    required void Function(int errno) onError,
    required void Function() onWriteAck,
  })  : _wakeReadFd = wakeReadFd,
        _wakeWriteFd = wakeWriteFd,
        _readerEvents = readerEvents,
        _readerExit = readerExit,
        _readerCreditPort = readerCreditPort,
        _writerEvents = writerEvents,
        _writerExit = writerExit,
        _writerPort = writerPort,
        _onData = onData,
        _onEof = onEof,
        _onError = onError,
        _onWriteAck = onWriteAck;

  static Future<_FdDuplexPump> start({
    required int fd,
    required void Function(Uint8List chunk) onData,
    required void Function() onEof,
    required void Function(int errno) onError,
    required void Function() onWriteAck,
  }) async {
    final wakePipe = _PosixLibc.instance.createWakePipe();
    final readerEvents = ReceivePort();
    final readerExit = ReceivePort();
    final writerEvents = ReceivePort();
    final writerExit = ReceivePort();

    final readerHandshake = Completer<SendPort>();
    final writerHandshake = Completer<SendPort>();

    late final _FdDuplexPump pump;
    readerEvents.listen((Object? msg) {
      if (!readerHandshake.isCompleted && msg is SendPort) {
        readerHandshake.complete(msg);
        return;
      }
      if (pump._closing) return;
      if (msg is TransferableTypedData) {
        pump._onData(msg.materialize().asUint8List());
      } else if (msg == 'eof') {
        pump._onEof();
      } else if (msg is (String, int) && msg.$1 == 'err') {
        pump._onError(msg.$2);
      }
    });

    writerEvents.listen((Object? msg) {
      if (!writerHandshake.isCompleted && msg is SendPort) {
        writerHandshake.complete(msg);
        return;
      }
      if (msg == 'ack') {
        pump._inFlightWrites =
            pump._inFlightWrites > 0 ? pump._inFlightWrites - 1 : 0;
        if (pump._pendingFlush != null && pump._inFlightWrites == 0) {
          pump._pendingFlush!.complete();
          pump._pendingFlush = null;
        }
        if (!pump._closing) {
          pump._onWriteAck();
        }
      } else if (!pump._closing && msg is (String, int) && msg.$1 == 'err') {
        pump._onError(msg.$2);
      }
    });

    try {
      await Isolate.spawn<(SendPort, int, int)>(
        _readerIsolateMain,
        (readerEvents.sendPort, fd, wakePipe.readFd),
        onExit: readerExit.sendPort,
        debugName: 'shun-socketpair-reader',
      );
      await Isolate.spawn<(SendPort, int, int)>(
        _writerIsolateMain,
        (writerEvents.sendPort, fd, wakePipe.readFd),
        onExit: writerExit.sendPort,
        debugName: 'shun-socketpair-writer',
      );
      final readerCreditPort = await readerHandshake.future;
      final writerPort = await writerHandshake.future;
      pump = _FdDuplexPump._(
        fd: fd,
        wakeReadFd: wakePipe.readFd,
        wakeWriteFd: wakePipe.writeFd,
        readerEvents: readerEvents,
        readerExit: readerExit,
        readerCreditPort: readerCreditPort,
        writerEvents: writerEvents,
        writerExit: writerExit,
        writerPort: writerPort,
        onData: onData,
        onEof: onEof,
        onError: onError,
        onWriteAck: onWriteAck,
      );
      return pump;
    } catch (_) {
      _PosixLibc.instance.close(wakePipe.writeFd);
      _PosixLibc.instance.close(wakePipe.readFd);
      readerEvents.close();
      readerExit.close();
      writerEvents.close();
      writerExit.close();
      rethrow;
    }
  }

  final int fd;
  int _wakeReadFd;
  int _wakeWriteFd;
  final ReceivePort _readerEvents;
  final ReceivePort _readerExit;
  final SendPort _readerCreditPort;
  final ReceivePort _writerEvents;
  final ReceivePort _writerExit;
  final SendPort _writerPort;
  final void Function(Uint8List chunk) _onData;
  final void Function() _onEof;
  final void Function(int errno) _onError;
  final void Function() _onWriteAck;

  int _inFlightWrites = 0;
  bool _closing = false;
  bool _writeHalfClosed = false;
  Completer<void>? _pendingFlush;
  Future<void>? _closeFuture;

  int get inFlightWrites => _inFlightWrites;
  bool get isClosing => _closing;

  void grantReadCredit(int count) {
    if (_closing || count <= 0) return;
    _readerCreditPort.send(count);
  }

  void enqueueWrite(Uint8List bytes) {
    if (_closing || _writeHalfClosed) {
      throw const SocketException('隧道文件描述符已关闭');
    }
    if (bytes.isEmpty) return;
    _inFlightWrites++;
    _writerPort.send(TransferableTypedData.fromList([bytes]));
  }

  Future<void> flushWrites() async {
    if (_inFlightWrites == 0 || _closing) return;
    final waiter = _pendingFlush ??= Completer<void>();
    await waiter.future;
  }

  Future<void> halfCloseWrite() async {
    if (_closing || _writeHalfClosed) return;
    _writeHalfClosed = true;
    await flushWrites();
    if (!_closing) {
      _PosixLibc.instance.shutdown(fd, _shutWr);
    }
  }

  Future<void> close() => _closeFuture ??= _doClose();

  Future<void> _doClose() async {
    _closing = true;
    final pendingFlush = _pendingFlush;
    _pendingFlush = null;
    if (pendingFlush != null && !pendingFlush.isCompleted) {
      pendingFlush.complete();
    }
    final libc = _PosixLibc.instance;
    if (_wakeWriteFd >= 0) {
      libc.close(_wakeWriteFd);
      _wakeWriteFd = -1;
    }
    libc.shutdown(fd, _shutRdWr);
    _readerCreditPort.send(null);
    _writerPort.send(null);
    await Future.wait<Object?>([
      _readerExit.first,
      _writerExit.first,
    ]);
    _readerEvents.close();
    _readerExit.close();
    _writerEvents.close();
    _writerExit.close();
    if (_wakeReadFd >= 0) {
      libc.close(_wakeReadFd);
      _wakeReadFd = -1;
    }
    libc.close(fd);
  }

  @pragma('vm:entry-point')
  static Future<void> _readerIsolateMain((SendPort, int, int) args) async {
    final (mainPort, fd, wakeReadFd) = args;
    final libc = _PosixLibc.instance;
    final eAgain = libc.eAgain;
    final buf = libc.malloc(_chunkBytes).cast<Uint8>();
    final pollBuf = libc.malloc(16).cast<Uint8>();
    final creditPort = ReceivePort();
    final creditIter = StreamIterator<Object?>(creditPort);
    mainPort.send(creditPort.sendPort);
    var credits = _windowChunks;
    try {
      while (true) {
        while (credits <= 0) {
          if (!await creditIter.moveNext()) return;
          final msg = creditIter.current;
          if (msg == null) return;
          credits += msg as int;
        }
        final n = libc.read(fd, buf, _chunkBytes);
        if (n > 0) {
          final copy = Uint8List.fromList(buf.asTypedList(n));
          mainPort.send(TransferableTypedData.fromList([copy]));
          credits--;
        } else if (n == 0) {
          mainPort.send('eof');
          return;
        } else {
          final err = libc.errno;
          if (err == _eintr) continue;
          if (err == eAgain) {
            final ready = libc.waitFdOrWake(pollBuf, fd, wakeReadFd, _pollIn);
            if (ready == 0) return;
            if (ready < 0) {
              mainPort.send(('err', -ready));
              return;
            }
            continue;
          }
          mainPort.send(('err', err));
          return;
        }
      }
    } finally {
      await creditIter.cancel();
      creditPort.close();
      libc.free(pollBuf.cast<Void>());
      libc.free(buf.cast<Void>());
    }
  }

  @pragma('vm:entry-point')
  static Future<void> _writerIsolateMain((SendPort, int, int) args) async {
    final (mainPort, fd, wakeReadFd) = args;
    final libc = _PosixLibc.instance;
    final eAgain = libc.eAgain;
    final buf = libc.malloc(_chunkBytes).cast<Uint8>();
    final pollBuf = libc.malloc(16).cast<Uint8>();
    final writePort = ReceivePort();
    final useMsgNoSignal = Platform.isAndroid || Platform.isLinux;
    mainPort.send(writePort.sendPort);
    try {
      await for (final Object? msg in writePort) {
        if (msg == null) return;
        final bytes =
            (msg as TransferableTypedData).materialize().asUint8List();
        var offset = 0;
        while (offset < bytes.length) {
          final sliceLen = (bytes.length - offset) > _chunkBytes
              ? _chunkBytes
              : (bytes.length - offset);
          buf.asTypedList(sliceLen).setRange(0, sliceLen, bytes, offset);
          var written = 0;
          while (written < sliceLen) {
            final ptr = Pointer<Uint8>.fromAddress(buf.address + written);
            final remaining = sliceLen - written;
            final n = useMsgNoSignal
                ? libc.send(fd, ptr, remaining, _msgNoSignalLinux)
                : libc.write(fd, ptr, remaining);
            if (n > 0) {
              written += n;
            } else if (n < 0) {
              final err = libc.errno;
              if (err == _eintr) continue;
              if (err == eAgain) {
                final ready =
                    libc.waitFdOrWake(pollBuf, fd, wakeReadFd, _pollOut);
                if (ready == 0) return;
                if (ready < 0) {
                  mainPort.send(('err', -ready));
                  return;
                }
                continue;
              }
              mainPort.send(('err', err));
              return;
            } else {
              mainPort.send(('err', 0));
              return;
            }
          }
          offset += sliceLen;
        }
        mainPort.send('ack');
      }
    } finally {
      writePort.close();
      libc.free(pollBuf.cast<Void>());
      libc.free(buf.cast<Void>());
    }
  }
}

/// 零本地监听端口的匿名 `AF_UNIX, SOCK_STREAM` `socketpair` 桥接器（RDESK-2 / ADR-16 §2.2.2）。
///
/// 宿主持有 `hostFd` 与 SSH `direct-tcpip`（或受控代理流）做双向背压泵送，
/// 另一端 `peerFd` 交付给内置 Rust FFI 引擎或经 Android Binder `ParcelFileDescriptor`
/// 传给独立进程插件，全程不开启任何 `127.0.0.1` TCP 监听端口。
final class PosixSocketPairBridge {
  PosixSocketPairBridge._({
    required int peerFd,
    required Future<void> Function() closeRemote,
    required void Function(Object? error) onBroken,
  })  : _peerFd = peerFd,
        _closeRemote = closeRemote,
        _onBroken = onBroken;

  static bool get isSupported =>
      Platform.isAndroid ||
      Platform.isLinux ||
      Platform.isMacOS ||
      Platform.isIOS;

  static Future<PosixSocketPairBridge> connect({
    required Stream<Uint8List> inboundFromRemote,
    required void Function(Uint8List chunk) sendToRemote,
    required Future<void> Function() closeRemote,
    required void Function(Object? error) onBroken,
  }) async {
    if (!isSupported) {
      throw UnsupportedError('当前平台不支持匿名 Unix socketpair 隧道端点');
    }
    final pair = _PosixLibc.instance.createSocketPair();
    final bridge = PosixSocketPairBridge._(
      peerFd: pair.peerFd,
      closeRemote: closeRemote,
      onBroken: onBroken,
    );
    try {
      final pump = await _FdDuplexPump.start(
        fd: pair.hostFd,
        onData: (chunk) {
          if (bridge._closed) return;
          try {
            sendToRemote(chunk);
            bridge._pump?.grantReadCredit(1);
          } catch (error) {
            bridge._notifyBroken(error);
          }
        },
        onEof: bridge._handlePeerEof,
        onError: (errno) => bridge._notifyBroken(
          SocketException('本地 socketpair 通道异常断开（errno $errno）'),
        ),
        onWriteAck: bridge._maybeResumeInbound,
      );
      bridge._pump = pump;
      bridge._remoteSub = inboundFromRemote.listen(
        (chunk) {
          if (bridge._closed) return;
          try {
            pump.enqueueWrite(chunk);
            if (pump.inFlightWrites >= _windowChunks) {
              bridge._remoteSub?.pause();
            }
          } catch (error) {
            bridge._notifyBroken(error);
          }
        },
        onError: (Object error) => bridge._notifyBroken(error),
        onDone: bridge._handleRemoteDone,
        cancelOnError: true,
      );
      return bridge;
    } catch (_) {
      _PosixLibc.instance.close(pair.hostFd);
      _PosixLibc.instance.close(pair.peerFd);
      await closeRemote();
      rethrow;
    }
  }

  final int _peerFd;
  final Future<void> Function() _closeRemote;
  final void Function(Object? error) _onBroken;

  _FdDuplexPump? _pump;
  StreamSubscription<Uint8List>? _remoteSub;
  bool _peerFdTransferred = false;
  bool _peerEof = false;
  bool _remoteDone = false;
  bool _brokenNotified = false;
  bool _closed = false;
  Future<void>? _closeFuture;

  int get peerFd => _peerFd;
  bool get isPeerFdTransferred => _peerFdTransferred;

  /// 将 [peerFd] 的关闭所有权正式移交给原生 FFI / Android `ParcelFileDescriptor` 或客户端包装器。
  int takePeerFd() {
    if (_closed) {
      throw StateError('隧道文件描述符已关闭');
    }
    if (_peerFdTransferred) {
      throw StateError('隧道文件描述符已被接管，不能重复提取');
    }
    _peerFdTransferred = true;
    return _peerFd;
  }

  void _maybeResumeInbound() {
    final pump = _pump;
    final sub = _remoteSub;
    if (!_closed &&
        pump != null &&
        sub != null &&
        sub.isPaused &&
        pump.inFlightWrites < _windowChunks) {
      sub.resume();
    }
  }

  void _handleRemoteDone() {
    if (_closed) return;
    _remoteDone = true;
    final pump = _pump;
    if (pump == null) return;
    unawaited(
      pump.halfCloseWrite().whenComplete(() {
        if (_peerEof && !_closed) {
          unawaited(close());
        }
      }),
    );
  }

  void _handlePeerEof() {
    if (_closed) return;
    _peerEof = true;
    unawaited(
      _closeRemote().catchError((Object _) {}).whenComplete(() {
        if (_remoteDone && !_closed) {
          unawaited(close());
        }
      }),
    );
  }

  void _notifyBroken(Object? error) {
    if (_closed || _brokenNotified) return;
    _brokenNotified = true;
    _onBroken(error);
    unawaited(close());
  }

  Future<void> close() => _closeFuture ??= _doClose();

  Future<void> _doClose() async {
    _closed = true;
    final sub = _remoteSub;
    _remoteSub = null;
    // 先销毁底层远端传输（唤醒可能挂在 StreamIterator.moveNext 上的 async* 代理流），再等待订阅取消完成。
    try {
      await _closeRemote();
    } catch (_) {
      // 底层远端流已断时忽略重复关闭异常。
    }
    if (sub != null) {
      await sub.cancel();
    }
    final pump = _pump;
    _pump = null;
    if (pump != null) {
      await pump.close();
    }
    if (!_peerFdTransferred) {
      _peerFdTransferred = true;
      _PosixLibc.instance.close(_peerFd);
    }
  }
}

/// 将已移交所有权的 POSIX `detachedFd` 包装成 Dart 双向字节流（供桌面端/单元测试直接驱动真实 OS `socketpair`）。
final class PosixDetachedFdClient {
  PosixDetachedFdClient._(this._controller);

  /// 创建一对匿名 `AF_UNIX` `socketpair`：宿主侧立即封装为 [PosixDetachedFdClient]，
  /// 另一端 `peerFd` 保持打开并移交原生 FFI（如 `shun_desktop_open_fd` 的 `control_fd`）接管。
  static Future<({PosixDetachedFdClient hostClient, int peerFd})>
      createDetachedPair() async {
    if (!PosixSocketPairBridge.isSupported) {
      throw UnsupportedError('当前平台不支持匿名 Unix socketpair 隧道端点');
    }
    final pair = _PosixLibc.instance.createSocketPair();
    try {
      final hostClient = await fromOwnedFd(pair.hostFd);
      return (hostClient: hostClient, peerFd: pair.peerFd);
    } catch (_) {
      _PosixLibc.instance.close(pair.peerFd);
      rethrow;
    }
  }

  /// 在原生层尚未接管 `fd` 前的异常分支里显式关闭裸文件描述符。
  static void closeRawFd(int fd) {
    if (fd >= 0 && PosixSocketPairBridge.isSupported) {
      _PosixLibc.instance.close(fd);
    }
  }

  static Future<PosixDetachedFdClient> fromOwnedFd(int ownedFd) async {
    if (!PosixSocketPairBridge.isSupported) {
      throw UnsupportedError('当前平台不支持匿名 Unix socketpair 隧道端点');
    }
    _PosixLibc.instance.configureSocketFd(ownedFd, nonBlocking: true);
    late final PosixDetachedFdClient client;
    final controller = StreamController<Uint8List>(
      onPause: () => client._paused = true,
      onResume: () {
        client._paused = false;
        final held = client._heldCredits;
        client._heldCredits = 0;
        if (held > 0) {
          client._pump?.grantReadCredit(held);
        }
      },
      onCancel: () => unawaited(client.close()),
    );
    client = PosixDetachedFdClient._(controller);
    try {
      client._pump = await _FdDuplexPump.start(
        fd: ownedFd,
        onData: (chunk) {
          if (controller.isClosed) return;
          controller.add(chunk);
          if (client._paused || !controller.hasListener) {
            client._heldCredits++;
          } else {
            client._pump?.grantReadCredit(1);
          }
        },
        onEof: () {
          if (!controller.isClosed) {
            unawaited(controller.close());
          }
        },
        onError: (errno) {
          if (!controller.isClosed) {
            controller.addError(
              SocketException('本地 socketpair 通道异常断开（errno $errno）'),
            );
            unawaited(controller.close());
          }
        },
        onWriteAck: () {},
      );
      return client;
    } catch (_) {
      await controller.close();
      _PosixLibc.instance.close(ownedFd);
      rethrow;
    }
  }

  final StreamController<Uint8List> _controller;
  _FdDuplexPump? _pump;
  bool _paused = false;
  int _heldCredits = 0;
  bool _closed = false;
  Future<void>? _closeFuture;

  Stream<Uint8List> get stream => _controller.stream;

  Future<void> write(List<int> bytes) async {
    final pump = _pump;
    if (_closed || pump == null) {
      throw const SocketException('隧道文件描述符已关闭');
    }
    if (bytes.isEmpty) return;
    pump.enqueueWrite(
      bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
    );
    await pump.flushWrites();
  }

  Future<void> close() => _closeFuture ??= _doClose();

  Future<void> _doClose() async {
    _closed = true;
    final pump = _pump;
    _pump = null;
    if (pump != null) {
      await pump.close();
    }
    if (!_controller.isClosed) {
      if (_controller.hasListener) {
        await _controller.close();
      } else {
        unawaited(_controller.close());
      }
    }
  }
}
