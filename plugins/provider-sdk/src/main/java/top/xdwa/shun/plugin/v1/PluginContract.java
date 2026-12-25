// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.plugin.v1;

/** 宿主与插件共用的常量。改这里等于改 API，要同步 docs/plugin-authors/contract.md。 */
public final class PluginContract {
    private PluginContract() {}

    /** 插件服务声明的 action。宿主的 {@code <queries>} 只查这一个，不申请 QUERY_ALL_PACKAGES。 */
    public static final String ACTION_PROVIDER = "top.xdwa.shun.plugin.action.PROVIDER_V1";

    /**
     * 插件服务上的 meta-data 名，值是指向 raw 资源的描述符 JSON。
     * 宿主不绑定服务、不执行插件任何代码就能读到它；批准之前只读这个。
     */
    public static final String META_DESCRIPTOR = "top.xdwa.shun.plugin.DESCRIPTOR";

    /**
     * 插件自己的设置页（可选）：插件里一个导出的 Activity 声明这个 action。
     * 宿主向系统查出实际组件后用显式组件打开，不带任何 extras；设置由插件自己保存，宿主看不到也不管。
     * 一个包只认一个；声明了多个宿主就不提供入口，不替插件挑。只有已批准且启用的插件才显示入口。
     */
    public static final String ACTION_SETTINGS = "top.xdwa.shun.plugin.action.SETTINGS_V1";

    public static final int HOST_API_MAJOR = 1;
    public static final int HOST_API_MINOR = 1;

    /** 与 Dart 侧 plugin_api 的 maxDescriptorBytes 一致。 */
    public static final int MAX_DESCRIPTOR_BYTES = 16 * 1024;

    /** IShunHost.onProviderEvent 的 event 最大长度。 */
    public static final int MAX_EVENT_CHARS = 64;

    // ---- v1.1 openSurfaceSession Bundle 白名单键名 ----
    public static final String SURFACE_OPT_PROTOCOL = "protocol";
    public static final String SURFACE_OPT_WIDTH_PX = "widthPx";
    public static final String SURFACE_OPT_HEIGHT_PX = "heightPx";
    public static final String SURFACE_OPT_DENSITY_DPI = "densityDpi";
    public static final String SURFACE_OPT_USERNAME = "username";
    public static final String SURFACE_OPT_DOMAIN = "domain";
    public static final String SURFACE_OPT_NLA_REQUIRED = "nlaRequired";
    public static final String SURFACE_OPT_VIEW_ONLY = "viewOnly";
    public static final String SURFACE_OPT_CLIPBOARD_ENABLED = "clipboardEnabled";
    public static final String SURFACE_OPT_AUDIO_ENABLED = "audioPlaybackEnabled";
}
