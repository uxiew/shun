// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

/// 协议常量（与 `crates/shun-desktop-core/src/ffi.rs` 逐项一致）。
const int ffiProtocolRdp = 1;
const int ffiProtocolVnc = 2;
const int ffiProtocolProxmoxVncQemu = 3;
const int ffiProtocolProxmoxVncLxc = 4;

/// 打开标志位。
const int ffiFlagNlaRequired = 1 << 0;
const int ffiFlagViewOnly = 1 << 1;
const int ffiFlagClipboardEnabled = 1 << 2;
const int ffiFlagAudioEnabled = 1 << 3;
const int ffiFlagVncHighColor16 = 1 << 4;
const int ffiFlagVncLowColor8 = 1 << 5;

/// 会话状态码。
const int ffiStatusActive = 1;
const int ffiStatusClosed = 2;
const int ffiStatusFailed = 3;

/// `shun_desktop_poll_frame` 返回码。
const int ffiPollNoNewFrame = 0;
const int ffiPollCopied = 1;
const int ffiPollBufferTooSmall = 2;
const int ffiPollErrNotFound = -1;
const int ffiPollErrInvalidArg = -2;

/// 与 Rust `#[repr(C)] pub struct ShunFrameMeta` 完全对齐的 32 字节元数据结构体。
final class ShunFrameMeta extends Struct {
  @Uint64()
  external int seq;

  @Uint16()
  external int width;

  @Uint16()
  external int height;

  @Uint16()
  external int cursorKind;

  @Uint16()
  external int statusCode;

  @Uint16()
  external int dirtyX;

  @Uint16()
  external int dirtyY;

  @Uint16()
  external int dirtyW;

  @Uint16()
  external int dirtyH;

  @Uint32()
  external int requiredBytes;

  @Uint32()
  external int reserved;
}

typedef _MallocNative = Pointer<Void> Function(IntPtr);
typedef _MallocDart = Pointer<Void> Function(int);
typedef _FreeNative = Void Function(Pointer<Void>);
typedef _FreeDart = void Function(Pointer<Void>);

typedef _OpenFdNative = Uint64 Function(
  Uint32 protocolCode,
  Int32 tunnelFd,
  Int32 controlFd,
  Uint16 widthPx,
  Uint16 heightPx,
  Uint16 densityDpi,
  Uint32 flags,
  Pointer<Uint8> usernamePtr,
  IntPtr usernameLen,
  Pointer<Uint8> domainPtr,
  IntPtr domainLen,
  Pointer<Uint8> nodePtr,
  IntPtr nodeLen,
  Uint32 vmid,
  Pointer<Uint8> secretPtr,
  IntPtr secretLen,
  Pointer<Uint8> outErrBuf,
  IntPtr outErrCap,
);
typedef _OpenFdDart = int Function(
  int protocolCode,
  int tunnelFd,
  int controlFd,
  int widthPx,
  int heightPx,
  int densityDpi,
  int flags,
  Pointer<Uint8> usernamePtr,
  int usernameLen,
  Pointer<Uint8> domainPtr,
  int domainLen,
  Pointer<Uint8> nodePtr,
  int nodeLen,
  int vmid,
  Pointer<Uint8> secretPtr,
  int secretLen,
  Pointer<Uint8> outErrBuf,
  int outErrCap,
);

typedef _ResizeNative = Int32 Function(
  Uint64 sessionId,
  Uint16 widthPx,
  Uint16 heightPx,
  Uint16 densityDpi,
);
typedef _ResizeDart = int Function(
  int sessionId,
  int widthPx,
  int heightPx,
  int densityDpi,
);

typedef _PollFrameNative = Int32 Function(
  Uint64 sessionId,
  Uint64 lastSeenSeq,
  Pointer<ShunFrameMeta> outMeta,
  Pointer<Uint8> outRgba,
  IntPtr outRgbaCap,
);
typedef _PollFrameDart = int Function(
  int sessionId,
  int lastSeenSeq,
  Pointer<ShunFrameMeta> outMeta,
  Pointer<Uint8> outRgba,
  int outRgbaCap,
);

typedef _LastErrorNative = Int32 Function(
  Uint64 sessionId,
  Pointer<Uint8> outBuf,
  IntPtr outCap,
);
typedef _LastErrorDart = int Function(
  int sessionId,
  Pointer<Uint8> outBuf,
  int outCap,
);

typedef _CloseNative = Int32 Function(Uint64 sessionId);
typedef _CloseDart = int Function(int sessionId);

/// `shun-desktop-core` 原生 C-ABI 绑定与堆缓冲安全清零封装（零外部 `package:ffi` 依赖）。
final class ShunDesktopCoreBindings {
  ShunDesktopCoreBindings._(DynamicLibrary lib) {
    final proc = DynamicLibrary.process();
    _malloc = proc.lookupFunction<_MallocNative, _MallocDart>('malloc');
    _free = proc.lookupFunction<_FreeNative, _FreeDart>('free');
    _openFd =
        lib.lookupFunction<_OpenFdNative, _OpenFdDart>('shun_desktop_open_fd');
    _resize =
        lib.lookupFunction<_ResizeNative, _ResizeDart>('shun_desktop_resize');
    _pollFrame = lib.lookupFunction<_PollFrameNative, _PollFrameDart>(
      'shun_desktop_poll_frame',
    );
    _lastError = lib.lookupFunction<_LastErrorNative, _LastErrorDart>(
      'shun_desktop_last_error',
    );
    _close = lib.lookupFunction<_CloseNative, _CloseDart>('shun_desktop_close');
  }

  factory ShunDesktopCoreBindings.load({String? libraryPath}) {
    final candidates = <String>[
      if (libraryPath != null && libraryPath.trim().isNotEmpty)
        libraryPath.trim(),
      if (Platform.environment['SHUN_DESKTOP_CORE_LIB'] case final envPath?
          when envPath.trim().isNotEmpty)
        envPath.trim(),
      if (Platform.isAndroid || Platform.isLinux) 'libshun_desktop_core.so',
      if (Platform.isMacOS) 'libshun_desktop_core.dylib',
    ];

    for (final candidate in candidates) {
      try {
        return ShunDesktopCoreBindings._(DynamicLibrary.open(candidate));
      } on ArgumentError {
        // 继续尝试下一个候选路径。
      }
    }

    if (Platform.isIOS || Platform.isMacOS) {
      final proc = DynamicLibrary.process();
      if (proc.providesSymbol('shun_desktop_open_fd')) {
        return ShunDesktopCoreBindings._(proc);
      }
    }

    throw UnsupportedError('找不到内置远程桌面引擎动态库');
  }

  late final _MallocDart _malloc;
  late final _FreeDart _free;
  late final _OpenFdDart _openFd;
  late final _ResizeDart _resize;
  late final _PollFrameDart _pollFrame;
  late final _LastErrorDart _lastError;
  late final _CloseDart _close;

  Pointer<Uint8> allocateBytes(int count) =>
      _malloc(count <= 0 ? 1 : count).cast<Uint8>();

  Pointer<ShunFrameMeta> allocateMeta() =>
      _malloc(sizeOf<ShunFrameMeta>()).cast<ShunFrameMeta>();

  void freePointer(Pointer<NativeType> ptr) {
    if (ptr.address != 0) {
      _free(ptr.cast<Void>());
    }
  }

  /// 调用 `shun_desktop_open_fd`，并在 `finally` 中双重清零释放原生 `secret` 缓冲。
  ({int sessionId, String? errorMessage}) openSessionFd({
    required int protocolCode,
    required int tunnelFd,
    required int controlFd,
    required int widthPx,
    required int heightPx,
    required int densityDpi,
    required int flags,
    String? username,
    String? domain,
    String? proxmoxNode,
    int proxmoxVmid = 0,
    Uint8List? secret,
  }) {
    final userAlloc = _allocOptUtf8(username);
    final domainAlloc = _allocOptUtf8(domain);
    final nodeAlloc = _allocOptUtf8(proxmoxNode);
    final secretLen = secret?.length ?? 0;
    final secretPtr =
        secretLen > 0 ? allocateBytes(secretLen) : nullptr.cast<Uint8>();
    if (secret != null && secretLen > 0) {
      secretPtr.asTypedList(secretLen).setAll(0, secret);
    }
    const errCap = 512;
    final errPtr = allocateBytes(errCap);
    errPtr.asTypedList(errCap).fillRange(0, errCap, 0);

    try {
      final id = _openFd(
        protocolCode,
        tunnelFd,
        controlFd,
        widthPx,
        heightPx,
        densityDpi,
        flags,
        userAlloc.ptr,
        userAlloc.len,
        domainAlloc.ptr,
        domainAlloc.len,
        nodeAlloc.ptr,
        nodeAlloc.len,
        proxmoxVmid,
        secretPtr,
        secretLen,
        errPtr,
        errCap,
      );
      if (id > 0) {
        return (sessionId: id, errorMessage: null);
      }
      return (
        sessionId: 0,
        errorMessage: _readNullTerminatedUtf8(errPtr, errCap),
      );
    } finally {
      if (secretPtr.address != 0 && secretLen > 0) {
        secretPtr.asTypedList(secretLen).fillRange(0, secretLen, 0);
        freePointer(secretPtr);
      }
      if (userAlloc.ptr.address != 0) freePointer(userAlloc.ptr);
      if (domainAlloc.ptr.address != 0) freePointer(domainAlloc.ptr);
      if (nodeAlloc.ptr.address != 0) freePointer(nodeAlloc.ptr);
      freePointer(errPtr);
    }
  }

  int resize(int sessionId, int widthPx, int heightPx, int densityDpi) =>
      _resize(sessionId, widthPx, heightPx, densityDpi);

  int pollFrame(
    int sessionId,
    int lastSeenSeq,
    Pointer<ShunFrameMeta> outMeta,
    Pointer<Uint8> outRgba,
    int outRgbaCap,
  ) =>
      _pollFrame(sessionId, lastSeenSeq, outMeta, outRgba, outRgbaCap);

  String? lastError(int sessionId) {
    const cap = 512;
    final buf = allocateBytes(cap);
    buf.asTypedList(cap).fillRange(0, cap, 0);
    try {
      final n = _lastError(sessionId, buf, cap);
      if (n <= 0) return null;
      return utf8.decode(buf.asTypedList(n), allowMalformed: true);
    } finally {
      freePointer(buf);
    }
  }

  int close(int sessionId) => _close(sessionId);

  ({Pointer<Uint8> ptr, int len}) _allocOptUtf8(String? value) {
    if (value == null || value.isEmpty) {
      return (ptr: nullptr.cast<Uint8>(), len: 0);
    }
    final bytes = utf8.encode(value);
    final ptr = allocateBytes(bytes.length);
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    return (ptr: ptr, len: bytes.length);
  }

  String _readNullTerminatedUtf8(Pointer<Uint8> buf, int cap) {
    final slice = buf.asTypedList(cap);
    var len = 0;
    while (len < cap && slice[len] != 0) {
      len++;
    }
    if (len == 0) return '';
    return utf8.decode(Uint8List.sublistView(slice, 0, len),
        allowMalformed: true);
  }
}
