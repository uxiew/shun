package top.xdwa.shun

import android.view.Surface
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry

/**
 * 内置 `shun-desktop-core` 原生库 JNI 桥（ADR-16 §2.1 & §5.1）。
 *
 * 将 Flutter [TextureRegistry.SurfaceProducer] 产出的 [Surface] 直接绑定至 Rust `ANativeWindow`，
 * 走 GPU 纹理合成管线，零 `PlatformView` 嵌套。
 */
object NativeDesktopBridge {
    private val loaded: Boolean = runCatching {
        System.loadLibrary("shun_desktop_core")
        true
    }.getOrDefault(false)

    @JvmStatic
    external fun nativeAttachSurface(sessionId: Long, surface: Surface): Int

    @JvmStatic
    external fun nativeDetachSurface(sessionId: Long): Int

    fun attach(sessionId: Long, surface: Surface): Int {
        if (!loaded) return -100
        return try {
            nativeAttachSurface(sessionId, surface)
        } catch (_: UnsatisfiedLinkError) {
            -101
        }
    }

    fun detach(sessionId: Long): Int {
        if (!loaded) return -100
        return try {
            nativeDetachSurface(sessionId)
        } catch (_: UnsatisfiedLinkError) {
            -101
        }
    }
}

/**
 * 供 Dart `BuiltinRustDesktopEngine` 申请、缩放与释放 Flutter [TextureRegistry.SurfaceProducer] 的宿主通道。
 */
class DesktopSurfaceChannel(
    messenger: BinaryMessenger,
    private val textures: TextureRegistry?,
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "top.xdwa.shun/desktop_surface")
    private val producers = HashMap<Long, TextureRegistry.SurfaceProducer>()

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "createSurface" -> createSurface(call, result)
            "resizeSurface" -> resizeSurface(call, result)
            "releaseSurface" -> releaseSurface(call, result)
            else -> result.notImplemented()
        }
    }

    private fun createSurface(call: MethodCall, result: MethodChannel.Result) {
        val registry = textures
        if (registry == null) {
            result.error("NO_TEXTURE_REGISTRY", "当前引擎未挂载纹理注册表", null)
            return
        }
        val sessionId = call.argument<Number>("sessionId")?.toLong() ?: 0L
        val widthPx = call.argument<Int>("widthPx") ?: 0
        val heightPx = call.argument<Int>("heightPx") ?: 0
        if (sessionId <= 0L || widthPx !in 1..MAX_SURFACE_PX || heightPx !in 1..MAX_SURFACE_PX) {
            result.error("BAD_ARGS", "画面会话参数或隧道描述符无效", null)
            return
        }

        producers.remove(sessionId)?.let { old ->
            NativeDesktopBridge.detach(sessionId)
            runCatching { old.release() }
        }

        val producer = registry.createSurfaceProducer().apply {
            setSize(widthPx, heightPx)
        }
        val rc = NativeDesktopBridge.attach(sessionId, producer.surface)
        if (rc != 0) {
            runCatching { producer.release() }
            result.error("ATTACH_FAILED", "创建 Android GPU 渲染表面失败", rc)
            return
        }
        producers[sessionId] = producer
        result.success(mapOf("textureId" to producer.id()))
    }

    private fun resizeSurface(call: MethodCall, result: MethodChannel.Result) {
        val sessionId = call.argument<Number>("sessionId")?.toLong() ?: 0L
        val widthPx = call.argument<Int>("widthPx") ?: 0
        val heightPx = call.argument<Int>("heightPx") ?: 0
        val producer = producers[sessionId]
        if (producer == null || widthPx !in 1..MAX_SURFACE_PX || heightPx !in 1..MAX_SURFACE_PX) {
            result.error("BAD_ARGS", "画面会话参数或隧道描述符无效", null)
            return
        }
        producer.setSize(widthPx, heightPx)
        result.success(null)
    }

    private fun releaseSurface(call: MethodCall, result: MethodChannel.Result) {
        val sessionId = call.argument<Number>("sessionId")?.toLong() ?: 0L
        if (sessionId > 0L) {
            NativeDesktopBridge.detach(sessionId)
            producers.remove(sessionId)?.let { producer ->
                runCatching { producer.release() }
            }
        }
        result.success(null)
    }

    fun dispose() {
        for ((sessionId, producer) in producers) {
            NativeDesktopBridge.detach(sessionId)
            runCatching { producer.release() }
        }
        producers.clear()
        channel.setMethodCallHandler(null)
    }

    private companion object {
        const val MAX_SURFACE_PX = 16384
    }
}
