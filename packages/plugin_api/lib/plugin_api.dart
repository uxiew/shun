// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

/// 插件契约 v1：描述符校验、注册准入、路由判定、会话分型、设备关联，
/// 以及给插件作者的描述符自查（bin/check_descriptor.dart）。
///
/// 只有类型和纯逻辑。Binder 逐事务的 UID/签名核对在 plugins/provider-sdk 的 CallerVerifier，
/// owner/generation 校验随会话接口实现，
/// 这里的规则是它必须遵守的判定口径。
library;

export 'src/admission.dart';
export 'src/author_check.dart';
export 'src/descriptor.dart';
export 'src/desktop_surface.dart';
export 'src/devices.dart';
export 'src/routes.dart';
export 'src/sessions.dart';
