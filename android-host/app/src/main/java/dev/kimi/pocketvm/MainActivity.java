package dev.kimi.pocketvm;
import android.app.Activity; import android.os.Bundle;
import android.widget.Button; import android.widget.LinearLayout;
import android.widget.ScrollView; import android.widget.TextView;
import java.io.File;
public class MainActivity extends Activity {
  private native String nativeBoot();
  private TextView log;
  private boolean libOk;
  protected void onCreate(Bundle b) { super.onCreate(b);
    String kernel;
    try { System.loadLibrary("pocketvm_kernel"); kernel = "libpocketvm_kernel.so loaded OK"; libOk = true; }
    catch (Throwable e) { kernel = "libpocketvm_kernel.so load FAILED: " + e; libOk = false; }
    File so = new File(getApplicationInfo().nativeLibraryDir, "libpocketvm_kernel.so");
    LinearLayout root = new LinearLayout(this);
    root.setOrientation(LinearLayout.VERTICAL);
    Button boot = new Button(this);
    boot.setText("Boot guest");
    boot.setEnabled(libOk);
    log = new TextView(this);
    log.setTextIsSelectable(true);
    log.setText("PocketVM Android prototype\n" + kernel +
      "\nkernel .so bytes=" + (so.exists() ? so.length() : -1) +
      "\nfilesDir=" + getFilesDir() +
      "\n\nTap Boot guest: runs BootSession in-process with a synthetic" +
      "\nminimal Alpine rootfs; expect POCKETVM_BOOT_OK in the log." +
      "\nNot yet: forked guest under seccomp/ptrace supervisor exec.");
    boot.setOnClickListener(v -> {
      log.setText("Booting...\n");
      new Thread(() -> {
        String out;
        try { out = nativeBoot(); }
        catch (Throwable e) { out = "BOOT FAILED (JNI): " + e; }
        final String text = (out == null ? "BOOT FAILED: nativeBoot returned null" : out);
        runOnUiThread(() -> log.setText(text));
      }).start();
    });
    ScrollView scroll = new ScrollView(this);
    scroll.addView(log);
    root.addView(boot);
    root.addView(scroll);
    setContentView(root); }
}
