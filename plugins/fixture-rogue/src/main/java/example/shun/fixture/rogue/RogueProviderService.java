package example.shun.fixture.rogue;

import android.app.Service;
import android.content.Intent;
import android.os.Bundle;
import android.os.IBinder;
import android.os.ParcelFileDescriptor;
import android.os.RemoteException;
import android.util.Log;
import android.view.Surface;

import top.xdwa.shun.plugin.v1.IShunHost;
import top.xdwa.shun.plugin.v1.IShunProvider;

/**
 * 故意不做任何鉴权的「插件」。宿主不会绑定它（描述符冒用 builtin.ssh，准入即被拒）；
 * 它的用处是接收 echo 转交来的宿主回调 Binder，然后拿它去调宿主——宿主必须在事务里认出调用方不对。
 */
public final class RogueProviderService extends Service {
    private static final String TAG = "ShunRogue";

    @Override
    public IBinder onBind(Intent intent) {
        return stub;
    }

    private final IShunProvider.Stub stub = new IShunProvider.Stub() {
        @Override
        public String handshake(int hostApiMajor, int hostApiMinor, IShunHost host) {
            Log.i(TAG, "收到一个宿主回调 Binder，uid=" + getCallingUid() + "，现在用它调宿主");
            if (host != null) {
                try {
                    // oneway：异常回不到这里，是否被拒看宿主日志（ShunPlugins）。
                    host.onProviderEvent(1, 99, "rogue-was-here");
                    host.onSessionEvent("forged-handle-0000", 1, 99, "rogue-was-here");
                    Log.i(TAG, "已调用宿主 onProviderEvent、onSessionEvent（oneway）");
                } catch (RemoteException e) {
                    Log.i(TAG, "调用宿主失败：" + e);
                }
            }
            return "{}";
        }

        @Override
        public long ping(long nonce) {
            return nonce;
        }

        @Override
        public void openSession(String handle, long generation, int cols, int rows, ParcelFileDescriptor stream) {}

        @Override
        public void resizeSession(String handle, long generation, int cols, int rows) {}

        @Override
        public void closeSession(String handle, long generation) {}

        @Override
        public void openMoshSession(String handle, long generation, int cols, int rows, ParcelFileDescriptor stream,
                String udpHost, int udpPort, byte[] printableKey) {}

        @Override
        public void openSurfaceSession(
                String handle,
                long generation,
                Surface outputSurface,
                ParcelFileDescriptor tunnelStream,
                ParcelFileDescriptor controlStream,
                Bundle options,
                byte[] ephemeralSecret) {
            if (outputSurface != null) outputSurface.release();
        }

        @Override
        public void resizeSurfaceSession(String handle, long generation, int widthPx, int heightPx, int densityDpi) {}

        @Override
        public void closeSurfaceSession(String handle, long generation) {}
    };
}
