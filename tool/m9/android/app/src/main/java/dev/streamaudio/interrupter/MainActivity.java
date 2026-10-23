package dev.streamaudio.interrupter;

import android.app.Activity;
import android.media.AudioAttributes;
import android.media.AudioFocusRequest;
import android.media.AudioManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;
import android.view.WindowManager;
import android.widget.TextView;
import org.json.JSONException;
import org.json.JSONObject;

/** 独立 UID 的测试应用；不注入通知或直接调用被测宿主的焦点回调。 */
public final class MainActivity extends Activity {
    private final Handler main = new Handler(Looper.getMainLooper());
    private AudioManager audio;
    private AudioFocusRequest request;
    private boolean ownsFocus;
    private String mode;
    private int holdMs;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        audio = (AudioManager) getSystemService(AUDIO_SERVICE);
        mode = getIntent().getStringExtra("focus");
        if (mode == null) mode = "transient";
        if (!mode.equals("transient") && !mode.equals("permanent")) {
            record("invalidMode", -1);
            finish();
            return;
        }
        int delayMs = Math.max(0, Math.min(10000, getIntent().getIntExtra("delayMs", 3000)));
        holdMs = Math.max(500, Math.min(10000, getIntent().getIntExtra("holdMs", 2000)));
        TextView text = new TextView(this);
        text.setText("M9 真实音频焦点争用\n" + mode + "\n保持前台，结束后自动返回被测应用。");
        text.setPadding(32, 64, 32, 32);
        setContentView(text);
        main.postDelayed(this::acquire, delayMs);
    }

    private void acquire() {
        // Android 15+ 要求申请者处于顶层或拥有前台服务；本应用一直保持顶层。
        int gain = mode.equals("transient")
            ? AudioManager.AUDIOFOCUS_GAIN_TRANSIENT : AudioManager.AUDIOFOCUS_GAIN;
        request = new AudioFocusRequest.Builder(gain)
            .setAudioAttributes(new AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
            .setOnAudioFocusChangeListener(change -> record("focusChanged", change), main)
            .build();
        int result = audio.requestAudioFocus(request);
        ownsFocus = result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED;
        record("request", result);
        if (!ownsFocus) {
            finish();
            return;
        }
        main.postDelayed(() -> {
            release();
            finish();
        }, holdMs);
    }

    private void release() {
        if (ownsFocus) {
            int result = audio.abandonAudioFocusRequest(request);
            ownsFocus = false;
            record("release", result);
        }
    }

    private void record(String event, int value) {
        JSONObject data = new JSONObject();
        try {
            data.put("event", event);
            data.put("focus", mode);
            data.put("value", value);
            data.put("elapsedRealtimeMs", SystemClock.elapsedRealtime());
        } catch (JSONException error) {
            throw new IllegalStateException(error);
        }
        Log.i("M9Interrupter", "M9_HELPER " + data);
    }

    @Override public void onDestroy() {
        main.removeCallbacksAndMessages(null);
        release();
        super.onDestroy();
    }
}
