package dev.kimi.pocketvm;
import android.app.Activity; import android.os.Bundle; import android.widget.TextView;
import java.io.File;
public class MainActivity extends Activity {
  protected void onCreate(Bundle b) { super.onCreate(b);
    String kernel;
    try { System.loadLibrary("pocketvm_kernel"); kernel = "libpocketvm_kernel.so loaded OK"; }
    catch (Throwable e) { kernel = "libpocketvm_kernel.so load FAILED: " + e; }
    File so = new File(getApplicationInfo().nativeLibraryDir, "libpocketvm_kernel.so");
    TextView t = new TextView(this);
    t.setText("PocketVM Android prototype\n" + kernel +
      "\nkernel .so bytes=" + (so.exists() ? so.length() : -1) +
      "\nnativeLibraryDir=" + getApplicationInfo().nativeLibraryDir +
      "\nfilesDir=" + getFilesDir() +
      "\n\nConsole stub: Rust userspace kernel core is bundled." +
      "\nGuest boot NOT wired yet: no Alpine rootfs / supervisor exec in this APK.");
    setContentView(t); }
}
